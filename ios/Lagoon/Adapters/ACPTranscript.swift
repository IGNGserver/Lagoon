import Foundation

/// ACP history is replayed as session/update notifications before session/load
/// returns. Keep local order and only append adjacent chunks from the same block.
struct ACPTranscript {
    private var parts: [TimelinePart] = []
    private var last: (kind: String, message: String)?
    private var echo: String?
    private var toolIndex = [String: Int]()
    private var bytes = 0

    mutating func barrier() {
        last = nil
        echo = nil
    }

    mutating func addEcho(_ value: TimelinePart) throws {
        barrier()
        try reserve(value.text.utf8.count)
        parts.append(value)
        echo = value.text
    }

    private mutating func reserve(_ count: Int) throws {
        guard parts.count < 50_000, count <= 16 * 1024 * 1024 - bytes else { throw AdapterError.overloaded }
        bytes += count
    }

    mutating func apply(_ update: JSON) throws -> (TimelinePart, Bool)? {
        let kind = update["sessionUpdate"].text
        let message = update["messageId"].text
        switch kind {
        case "user_message_chunk", "agent_message_chunk", "agent_thought_chunk":
            let content = update["content"]
            if content["type"] == "image" || content["type"] == "resource_link" {
                let id = UUID().uuidString
                let value = TimelinePart(id: id, messageID: message.isEmpty ? id : message, kind: .file,
                    text: content["name"].string ?? content["mimeType"].text)
                try reserve(value.text.utf8.count)
                parts.append(value)
                last = nil
                return (value, false)
            }
            guard content["type"] == "text", let text = content["text"].string, !text.isEmpty else { return nil }
            if kind == "user_message_chunk", text == echo { echo = nil; return nil }
            try reserve(text.utf8.count)
            let append = last?.kind == kind && last?.message == message && !parts.isEmpty
            let id = append ? parts[parts.count - 1].id : UUID().uuidString
            var value = TimelinePart(id: id, messageID: message.isEmpty ? id : message, kind: .assistant, text: text)
            if kind == "user_message_chunk" { value.kind = .user }
            if kind == "agent_thought_chunk" { value.kind = .reasoning }
            if append { parts[parts.count - 1].text += text } else { parts.append(value) }
            last = (kind, message)
            return (value, append)
        case "tool_call", "tool_call_update":
            let key = try update["toolCallId"].requireID()
            let index = toolIndex[key]
            var tool = index.map { parts[$0] } ?? TimelinePart(id: "tool:\(key)", messageID: key, kind: .tool, text: "")
            tool.title = update["title"].string ?? tool.title ?? update["kind"].string
            tool.status = update["status"].string ?? tool.status
            if update["rawInput"] != .null { tool.input = update["rawInput"].display }
            if let content = update["content"].array {
                tool.text = content.compactMap { item -> String? in
                    switch item["type"].text {
                    case "content": return item["content"]["text"].string
                    case "text": return item["text"].string
                    case "diff": return [item["path"].text, "Before", item["oldText"].text,
                                         "After", item["newText"].text].joined(separator: "\n")
                    default: return nil
                    }
                }.joined(separator: "\n")
            }
            try reserve(tool.text.utf8.count + (tool.input?.utf8.count ?? 0))
            if let index { parts[index] = tool }
            else { toolIndex[key] = parts.count; parts.append(tool) }
            last = nil
            return (tool, false)
        default: return nil
        }
    }

    func page(cursor: String?) throws -> HistoryPage {
        let end = cursor.flatMap(Int.init) ?? parts.count
        guard end >= 0, end <= parts.count, cursor == nil || String(end) == cursor else { throw ClientFailure.invalidInput }
        let start = max(0, end - 200)
        return HistoryPage(parts: Array(parts[start..<end]), cursor: start > 0 ? String(start) : nil)
    }
}
