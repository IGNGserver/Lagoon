import Foundation

enum NativeProjection {
    private static func tool(_ item: JSON, message: String, at: Date?, status: String? = nil) -> TimelinePart {
        let state = item["state"].object == nil ? item : item["state"]
        let metadata = state["metadata"]
        let name = item["name"].nonempty
        let child = ["task", "subagent", "subagent_fork"].contains(name ?? "") ?
            (metadata["sessionID"].nonempty ?? state["input"]["sessionID"].nonempty) : nil
        var output = state["content"].values.filter { $0["type"] != "file" }.compactMap { $0["text"].string }
        if let error = state["error"].nonempty ?? state["error"]["message"].nonempty { output.append(error) }
        output += metadata["files"].values.compactMap { $0["patch"].nonempty }
        let failed = metadata["timeout"] == true || (metadata["exit"].int ?? 0) != 0
        let text = output.joined(separator: "\n")
        return TimelinePart(id: message + ":tool:" + item["id"].text, messageID: message, kind: .tool,
                            text: String(text.prefix(128_000)), title: name,
                            input: state["input"] == .null ? nil : state["input"].printable,
                            status: failed ? "error" : (status ?? state["status"].nonempty),
                            childID: child, time: at, truncated: text.count > 128_000)
    }

    static func message(_ item: JSON) throws -> [TimelinePart] {
        guard let id = item["id"].nonempty else { throw ClientFailure.invalidResponse }
        let time = item["time"]["created"].epoch
        func part(_ key: String, _ kind: TimelinePart.Kind, _ text: String) -> TimelinePart {
            TimelinePart(id: id + ":" + key, messageID: id, kind: kind, text: text, time: time)
        }
        switch item["type"].text {
        case "user":
            let text = item["metadata"]["displayText"].nonempty ?? item["text"].text
            let source = item["source"]["kind"].nonempty
            var parts = [part("text", source == nil || source == "user" ? .user : .notice, text)]
            for (index, file) in item["files"].values.enumerated() {
                parts.append(part("file:\(index)", .file, file["name"].nonempty ?? file["mime"].text))
            }
            return parts
        case "assistant":
            var ordinals: [String: Int] = [:]
            var parts: [TimelinePart] = []
            for content in item["content"].values {
                let type = content["type"].text
                let key = "\(type):\(ordinals[type, default: 0])"
                ordinals[type, default: 0] += 1
                switch type {
                case "tool": parts.append(tool(content, message: id, at: time))
                case "reasoning": parts.append(part(key, .reasoning, content["text"].text))
                case "text": parts.append(part(key, .assistant, content["text"].text))
                case "file": parts.append(part(key, .file, content["name"].text))
                default: continue
                }
            }
            if let error = item["error"]["message"].nonempty ?? item["error"].nonempty {
                parts.append(part("error", .error, error))
            }
            return parts
        case "shell":
            return [TimelinePart(id: id + ":shell", messageID: id, kind: .tool, text: item["output"]["output"].text,
                                 title: "Shell", input: item["command"].text, status: item["status"].text, time: time)]
        case "idle": return []
        default:
            // Never substitute arbitrary model-facing system input for the public description.
            guard let description = item["description"].nonempty else { return [] }
            return [part("notice", .notice, description)]
        }
    }

    static func events(_ frame: JSON, now: Date = Date()) throws -> [HarnessEvent] {
        guard let type = frame["type"].nonempty else { throw ClientFailure.invalidResponse }
        let p = frame["data"].object != nil ? frame["data"] : frame["properties"]
        let form = p["form"].object == nil ? p : p["form"]
        let session = p["sessionID"].nonempty ?? form["sessionID"].nonempty ?? p["info"]["id"].nonempty
        let time = frame["created"].epoch ?? now
        let directory = frame["location"]["directory"].text
        guard let session else {
            return type.hasPrefix("session.") || type.hasPrefix("form.") || type.hasPrefix("permission.") ? [.refresh(sessionID: nil)] : []
        }
        func run(_ phase: RunPhase, started: Bool = false) -> HarnessEvent {
            .run(RunEvidence(sessionID: session, phase: phase, turnID: p["turnID"].nonempty, time: time,
                             eventID: frame["id"].nonempty, started: started))
        }
        let messageID = p["assistantMessageID"].nonempty ?? p["messageID"].nonempty
        switch type {
        case "permission.asked", "form.created":
            let request = try NativeReview.request(form, directory: directory, form: type == "form.created")
            return [.review(request)]
        case "permission.replied", "form.replied", "form.rejected", "form.removed":
            guard let id = p["requestID"].nonempty ?? p["id"].nonempty ?? form["id"].nonempty else {
                return [.refresh(sessionID: session)]
            }
            return [.resolved(sessionID: session, requestID: id)]
        case "session.execution.started": return [run(.running, started: true)]
        case "session.execution.succeeded": return [run(.completed), .refresh(sessionID: session)]
        case "session.execution.failed": return [run(.failed), .refresh(sessionID: session)]
        case "session.execution.interrupted": return [run(.stopped), .refresh(sessionID: session)]
        case "session.step.started", "session.retry.scheduled": return [run(.running)]
        case "session.text.started", "session.text.delta", "session.text.ended",
             "session.reasoning.started", "session.reasoning.delta", "session.reasoning.ended":
            guard let messageID else { return [.refresh(sessionID: session)] }
            let kind = type.hasPrefix("session.text.") ? "text" : "reasoning"
            let delta = type.hasSuffix(".delta")
            let part = TimelinePart(id: "\(messageID):\(kind):\(p["ordinal"].int ?? 0)", messageID: messageID,
                                    kind: kind == "text" ? .assistant : .reasoning,
                                    text: delta ? p["delta"].text : p["text"].text, time: time)
            let event = HarnessEvent.part(sessionID: session, part: part, append: delta)
            return type.hasSuffix(".started") ? [run(.running), event] : [event]
        case "session.tool.called", "session.tool.progress", "session.tool.success", "session.tool.failed":
            guard let messageID, p["id"].nonempty != nil else { return [.refresh(sessionID: session)] }
            var events: [HarnessEvent] = []
            if type.hasSuffix(".called") {
                let command = p["input"]["command"].text.lowercased()
                let isTest = ["shell", "bash", "execute"].contains(p["name"].text) &&
                    ["test", "gradle", "jest"].contains(where: command.contains)
                let child = ["task", "subagent", "subagent_fork"].contains(p["name"].text)
                events.append(run(child ? .subagent : isTest ? .testing : .tool))
            }
            let status = type.hasSuffix(".success") ? "completed" : type.hasSuffix(".failed") ? "error" : "running"
            events.append(.part(sessionID: session, part: tool(p, message: messageID, at: time, status: status), append: false))
            return events
        case "session.created", "session.updated", "session.deleted", "session.input.delivered",
             "session.inbox.updated", "session.inbox.created", "session.step.failed":
            return [.refresh(sessionID: session)]
        default: return []
        }
    }
}
