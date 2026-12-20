import Foundation

/// A session/follow snapshot is a sequence cut. Keep its paging anchor separate
/// from the newest durable event and never infer coverage from the cursor alone.
struct DSHTranscript {
    let sessionID: String
    private(set) var cut: Int64?
    private(set) var lastSequence: Int64?
    private(set) var recentChanges: [Int64] = []
    private(set) var latestRun: RunEvidence?
    private var earlier: Int64?
    private var attempt: (id: String, message: String)?
    private var parts = [TimelinePart]()
    private var indices = [String: Int]()
    private var bytes = 0

    init(sessionID: String) { self.sessionID = sessionID }

    var page: HistoryPage { HistoryPage(parts: parts, cursor: earlier.map(String.init)) }
    var throughSequence: Int64? { cut }

    static func sequence(_ json: JSON, min: Int64 = 0) throws -> Int64 {
        guard let number = json.int, number >= min, number <= 9_007_199_254_740_991 else { throw AdapterError.malformed }
        return number
    }

    mutating func snapshot(_ frame: JSON) throws {
        guard cut == nil, frame["type"] == "snapshot" else { throw AdapterError.malformed }
        if frame["header"]["id"] != .null, frame["header"]["id"].string != sessionID { throw ClientFailure.stale }
        cut = try Self.sequence(frame["cursor"], min: -1)
        try records(frame, before: nil)
        let live = frame["assistantStream"]["activeAttempt"]
        if live != .null {
            _ = try begin(live)
            for record in try live["stream"].objects(maximum: 50_000) {
                switch record["type"] {
                case "chunk": _ = try chunk(record["chunk"])
                case "text-chunks", "reasoning-chunks":
                    let values = record["texts"].values.compactMap(\.string)
                    let type: JSON = record["type"] == "text-chunks" ? "text-delta" : "reasoning-delta"
                    _ = try chunk(["type": type, "text": .string(values.joined())])
                default: break
                }
            }
        }
    }

    static func older(_ frame: JSON, session: String, cut: Int64, before: Int64) throws -> HistoryPage {
        var value = DSHTranscript(sessionID: session)
        value.cut = cut
        try value.records(frame, before: before)
        return value.page
    }

    private mutating func records(_ frame: JSON, before: Int64?) throws {
        guard let hasMore = frame["hasMore"].bool else { throw AdapterError.malformed }
        let rows = try frame["records"].objects(maximum: 50_000)
        var first: Int64?
        for row in rows where row["type"] == "event" {
            let event = row["event"]
            let seq = try Self.sequence(event["seq"])
            guard seq <= (cut ?? -1), seq > (lastSequence ?? -1), seq < (before ?? Int64.max)
            else { throw AdapterError.malformed }
            first = first ?? seq
            _ = try durable(event, sequence: seq)
        }
        if hasMore {
            guard let first, first > 0 else { throw AdapterError.malformed }
            earlier = first
        }
    }

    /// A gap invalidates this logical stream. Its owner opens a fresh session/follow,
    /// rebuilding from the server without merging a discontinuous tail.
    mutating func update(_ frame: JSON) throws -> [HarnessEvent] {
        guard cut != nil else { throw AdapterError.malformed }
        switch frame["type"] {
        case "event":
            let event = frame["event"]
            let seq = try Self.sequence(event["seq"])
            if let last = lastSequence {
                guard seq > last else { return [] }
                guard seq == last + 1 else { throw ClientFailure.stale }
            } else if let cut, cut > 0 || seq > 1 {
                throw ClientFailure.stale
            }
            return try durable(event, sequence: seq)
        case "assistant-stream":
            let stream = frame["frame"]
            if stream["type"] == "start" { return try begin(stream) }
            guard attempt?.id == stream["attemptId"].string else { return [] }
            if stream["type"] == "end" { attempt = nil }
            if stream["type"] == "chunk" { return try chunk(stream["chunk"]) }
            return []
        default: return []
        }
    }

    private mutating func put(_ part: TimelinePart, append: Bool = false) throws -> HarnessEvent {
        bytes += part.text.utf8.count + (part.input?.utf8.count ?? 0)
        guard bytes <= 8 * 1024 * 1024, parts.count < 50_000 else { throw AdapterError.overloaded }
        if let index = indices[part.id] {
            if append { parts[index].text += part.text } else { parts[index] = part }
        } else {
            indices[part.id] = parts.count
            parts.append(part)
        }
        return .part(sessionID: sessionID, part: part, append: append)
    }

    private func message(_ data: JSON) throws -> String {
        let turn = try Self.sequence(data["turn"])
        let step = try Self.sequence(data["step"])
        return "msg_\(turn):\(step)"
    }

    private mutating func begin(_ frame: JSON) throws -> [HarnessEvent] {
        let message = try message(frame)
        attempt = (try frame["attemptId"].requireID(), message)
        var events: [HarnessEvent] = []
        for name in ["text", "reasoning"] {
            if let index = indices["\(message):\(name)"] {
                var value = parts[index]
                value.text = ""
                events.append(try put(value))
            }
        }
        return events
    }

    private mutating func chunk(_ value: JSON) throws -> [HarnessEvent] {
        guard let attempt, let text = value["text"].string, !text.isEmpty,
              ["text-delta", "reasoning-delta"].contains(value["type"].text) else { return [] }
        let reasoning = value["type"] == "reasoning-delta"
        let id = attempt.message + (reasoning ? ":reasoning" : ":text")
        let part = TimelinePart(id: id, messageID: attempt.message, kind: reasoning ? .reasoning : .assistant, text: text)
        return [try put(part, append: true)]
    }

    private mutating func durable(_ event: JSON, sequence: Int64) throws -> [HarnessEvent] {
        let kind = try event["type"].requireID()
        let data = event["data"]
        let time = event["time"].remoteDate
        lastSequence = sequence
        var events = [HarnessEvent]()
        switch kind {
        case "turn/start", "turn/end":
            let turn = try Self.sequence(data["turn"], min: 1)
            let phase: RunPhase
            if kind == "turn/start" {
                phase = .running
            } else {
                attempt = nil
                phase = switch data["reason"]["kind"].text {
                case "completed", "forked": .completed
                case "aborted", "interrupted", "blocked": .stopped
                case "max-tokens", "error": .failed
                default: .unknown
                }
            }
            let run = RunEvidence(sessionID: sessionID, phase: phase, turnID: "turn:\(turn)",
                time: time ?? Date(), eventID: "seq:\(sequence)", started: phase == .running)
            latestRun = run
            events.append(.run(run))
        case "user/message":
            let source = data["source"]
            let id = data["id"].string ?? "user:\(sequence)"
            if source == .null || source["kind"] == "user" {
                for (i, block) in try data["content"].objects().enumerated() {
                    switch block["type"] {
                    case "text":
                        events.append(try put(TimelinePart(id: "\(id):\(i)", messageID: id, kind: .user,
                            text: block["text"].text, time: time)))
                    case "image", "file":
                        events.append(try put(TimelinePart(id: "\(id):\(i)", messageID: id, kind: .file,
                            text: block["attachment"]["name"].string ?? block["type"].text, time: time)))
                    default: break
                    }
                }
            } else if ["agent-message", "subagent-settled", "tool-jobs", "goal", "compact-checkpoint"].contains(source["kind"].text) {
                // Model-directed runtime instructions must never appear as a human message.
                events.append(try put(TimelinePart(id: id, messageID: id, kind: .notice, text: source["summary"].text,
                    title: source["kind"].text, childID: source["senderSessionId"].string, time: time)))
            }
        case "assistant/message":
            let message = try message(data)
            if attempt?.message == message { attempt = nil }
            let content = try data["message"]["content"].objects()
            var seen = Set<String>()
            for block in content {
                let type = block["type"].text
                guard ["text", "reasoning"].contains(type), seen.insert(type).inserted else { continue }
                let text = content.filter { $0["type"].text == type }.compactMap { $0["text"].string }.joined()
                events.append(try put(TimelinePart(id: "\(message):\(type)", messageID: message,
                    kind: type == "text" ? .assistant : .reasoning, text: text, time: time)))
            }
        case "tool/call":
            let id = try data["callId"].requireID()
            events.append(try put(TimelinePart(id: "tool:\(id)", messageID: try message(data), kind: .tool,
                text: "", title: data["name"].text, input: data["arguments"].display, status: "running", time: time)))
        case "tool/result":
            let result = data["message"]
            let id = try (result["toolCallId"] == .null ? data["callId"] : result["toolCallId"]).requireID()
            let key = "tool:\(id)"
            var tool = indices[key].map { parts[$0] } ?? TimelinePart(id: key, messageID: id, kind: .tool, text: "")
            tool.text = result["content"].values.compactMap { $0["text"].string }.joined(separator: "\n")
            tool.status = result["isError"] == true ? "error" : "completed"
            events.append(try put(tool))
        case "workspace/changes":
            recentChanges.append(sequence)
            if recentChanges.count > 8 { recentChanges.removeFirst() }
        case "session/title": events.append(.refresh(sessionID: sessionID))
        default: break
        }
        return events
    }
}
