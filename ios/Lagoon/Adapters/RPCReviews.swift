import Foundation

/// Shared form rules for the three channel-bound agents. Retain only in the owning
/// actor and consume before suspending for a write. A reused wire ID gets a fresh
/// local identity, even when the options and command are identical.
struct RPCReviews {
    enum Dialect { case codex, acp }
    private struct Pending {
        let wire: PeerID
        let method: String
        let params: JSON
        let review: ReviewRequest
    }
    private var pending: [String: Pending] = [:]

    func list(_ session: RemoteSession) -> [ReviewRequest] {
        pending.values.map(\.review).filter { $0.sessionID == session.id && $0.directory == session.directory }
    }

    mutating func remove(_ id: PeerID) -> ReviewRequest? {
        guard let key = pending.first(where: { $0.value.wire == id })?.key else { return nil }
        return pending.removeValue(forKey: key)?.review
    }

    mutating func expire(sessionID: String, turn: String? = nil) -> [(PeerID, ReviewRequest)] {
        let stale = pending.values.filter {
            $0.review.sessionID == sessionID && (turn == nil || $0.review.turnID == turn)
        }
        for item in stale { pending.removeValue(forKey: item.review.id) }
        return stale.map { ($0.wire, $0.review) }
    }

    mutating func insert(
        _ frame: JSON, session: RemoteSession, turnID: String?, dialect: Dialect
    ) throws -> ReviewRequest? {
        let peer = try PeerID(frame["id"])
        let params = frame["params"]
        let method = frame["method"].text
        if let current = pending.values.first(where: { $0.wire == peer }) {
            guard current.params == params, current.method == method else { throw AdapterError.malformed }
            return nil
        }
        guard pending.count < 256 else { throw AdapterError.overloaded }
        let local = UUID().uuidString
        var review = ReviewRequest(id: local, sessionID: session.id, kind: .permission, title: method,
            detail: params.display, directory: session.directory, turnID: turnID, revision: local)
        switch (dialect, method) {
        case (.acp, "session/request_permission"):
            let tool = params["toolCall"]
            review.title = tool["title"].string ?? method
            review.detail = tool.display
            review.choices = try params["options"].objects(maximum: 64).map { option in
                let kind = option["kind"].text
                guard ["allow_once", "allow_always", "reject_once", "reject_always"].contains(kind)
                else { throw AdapterError.unsupported }
                return ReviewChoice(id: try option["optionId"].requireID(), label: try option["name"].requireID(),
                    destructive: kind.hasPrefix("reject"), persistent: kind.hasSuffix("always"))
            }
        case (.codex, "item/commandExecution/requestApproval"), (.codex, "item/fileChange/requestApproval"),
             (.codex, "item/permissions/requestApproval"):
            let permissions = method == "item/permissions/requestApproval"
            if permissions, params["permissions"].object == nil { throw AdapterError.unsupported }
            let root = params["grantRoot"]
            if root != .null, root.string == nil { throw AdapterError.unsupported }
            review.title = params["command"].string ?? method
            var allowed: Set<String> = ["accept", "decline"]
            if params["availableDecisions"] != .null {
                guard let options = params["availableDecisions"].array else { throw AdapterError.unsupported }
                allowed.formIntersection(options.compactMap(\.string))
            }
            if allowed.contains("accept") {
                let label = !root.text.isEmpty ? "Allow changes and requested session directory access"
                    : (permissions ? "Grant for this turn" : "Allow once")
                review.choices.append(.init(id: "accept", label: label, persistent: !root.text.isEmpty))
            }
            if allowed.contains("decline") {
                review.choices.append(.init(id: "decline", label: "Decline", destructive: true))
            }
            if !root.text.isEmpty { review.scope = [root.text] }
        case (.codex, "item/tool/requestUserInput"):
            review.kind = .question
            review.detail = ""
            review.fields = try params["questions"].objects(maximum: 32).map { row in
                guard row["isSecret"] == .null || row["isSecret"] == false else { throw AdapterError.unsupported }
                let options = try row["options"] == .null ? [] : row["options"].objects(maximum: 64)
                let choices = try options.map { option in
                    let label = try option["label"].requireID()
                    return ReviewChoice(id: label, label: [label, option["description"].text].filter { !$0.isEmpty }.joined(separator: " · "))
                }
                return ReviewField(id: try row["id"].requireID(), prompt: try row["question"].requireID(),
                    choices: choices, allowText: row["isOther"] == true || choices.isEmpty)
            }
        case (.codex, "mcpServer/elicitation/request"), (.acp, "elicitation/create"):
            let modes: Set<String> = dialect == .codex ? ["form", "openai/form", "openaiForm"] : ["form"]
            guard modes.contains(params["mode"].text) else { throw AdapterError.unsupported }
            review.kind = .question
            review.detail = params["message"].text
            review.canDismiss = true
            review.fields = try Self.fields(params["requestedSchema"])
        default: throw AdapterError.unsupported
        }
        try Self.validate(review)
        pending[local] = Pending(wire: peer, method: method, params: params, review: review)
        return review
    }

    private static func fields(_ schema: JSON) throws -> [ReviewField] {
        guard schema["type"] == "object", let shape = schema.object,
              Set(shape.keys).isSubset(of: ["$schema", "type", "properties", "required", "additionalProperties"]),
              schema["additionalProperties"] == .null || schema["additionalProperties"] == false,
              let properties = schema["properties"].object, (1...32).contains(properties.count),
              schema["required"] == .null || schema["required"].array != nil
        else { throw AdapterError.unsupported }
        let required = try Set(schema["required"].values.map { try $0.requireID() })
        guard required.count == schema["required"].values.count, required.isSubset(of: Set(properties.keys))
        else { throw AdapterError.unsupported }
        return try properties.keys.sorted().map { key in
            let field = schema["properties"][key]
            guard !["__proto__", "prototype", "constructor"].contains(key),
                  !key.isEmpty, key.utf8.count <= 256, field["type"] == "string",
                  let raw = field.object,
                  Set(raw.keys).isSubset(of: ["type", "title", "description", "enum", "minLength", "maxLength"])
            else { throw AdapterError.unsupported }
            for bound in ["minLength", "maxLength"] where raw[bound] != nil {
                guard let value = field[bound].int, (0...32_768).contains(value) else { throw AdapterError.unsupported }
            }
            guard (field["minLength"].int ?? 0) <= (field["maxLength"].int ?? 32_768) else { throw AdapterError.malformed }
            var choices: [ReviewChoice] = []
            if raw["enum"] != nil {
                guard let values = field["enum"].array, (1...64).contains(values.count) else { throw AdapterError.unsupported }
                choices = try values.map { value in
                    let id = try value.requireID()
                    return ReviewChoice(id: id, label: id)
                }
            }
            let prompt = [field["title"].string ?? key, field["description"].text].filter { !$0.isEmpty }.joined(separator: "\n")
            return ReviewField(id: key, prompt: prompt, choices: choices, allowText: choices.isEmpty, required: required.contains(key))
        }
    }

    static func validate(_ review: ReviewRequest) throws {
        let fieldIDs = review.fields.map(\.id)
        guard Set(fieldIDs).count == fieldIDs.count, review.kind != .question || !fieldIDs.isEmpty,
              review.kind != .permission || !review.choices.isEmpty else { throw AdapterError.malformed }
        for choices in [review.choices] + review.fields.map(\.choices) {
            let ids = choices.map(\.id)
            guard Set(ids).count == ids.count else { throw AdapterError.malformed }
        }
    }

    static func validate(_ answers: [[String]], fields: [ReviewField]) throws {
        guard answers.count == fields.count else { throw ClientFailure.invalidInput }
        for (field, values) in zip(fields, answers) {
            guard values.count <= 64, field.multiple || values.count <= 1, !field.required || !values.isEmpty,
                  Set(values).count == values.count, values.allSatisfy({
                      !$0.isEmpty && $0.unicodeScalars.count <= 32_768 &&
                      (field.allowText || field.choices.map(\.id).contains($0))
                  })
            else { throw ClientFailure.invalidInput }
        }
    }

    mutating func consume(_ request: ReviewRequest, answer: ReviewAnswer) throws -> (PeerID, JSON) {
        guard let item = pending[request.id], item.review == request else { throw ClientFailure.stale }
        let result: JSON
        switch answer {
        case .decision(let choice):
            guard request.choices.contains(where: { $0.id.utf8.elementsEqual(choice.utf8) }) else {
                throw ClientFailure.invalidInput
            }
            if item.method == "session/request_permission" {
                result = ["outcome": ["outcome": "selected", "optionId": .string(choice)]]
            } else if item.method == "item/permissions/requestApproval" {
                result = ["permissions": choice == "accept" ? item.params["permissions"] : [:]]
            } else {
                result = ["decision": .string(choice)]
            }
        case .answers(let answers):
            guard request.kind == .question else { throw ClientFailure.invalidInput }
            try Self.validate(answers, fields: request.fields)
            var values = [String: JSON]()
            let tool = item.method == "item/tool/requestUserInput"
            for (field, entries) in zip(request.fields, answers) {
                guard let entry = entries.first else { continue }
                if tool {
                    values[field.id] = ["answers": [.string(entry)]]
                } else {
                    let spec = item.params["requestedSchema"]["properties"][field.id]
                    guard ((spec["minLength"].int ?? 0)...(spec["maxLength"].int ?? 32_768)).contains(Int64(entry.unicodeScalars.count))
                    else { throw ClientFailure.invalidInput }
                    values[field.id] = .string(entry)
                }
            }
            result = tool ? ["answers": .object(values)] : ["action": "accept", "content": .object(values)]
        case .reject:
            guard request.canDismiss else { throw ClientFailure.unsupported }
            result = item.method == "elicitation/create" ? ["action": "decline"] : ["action": "cancel", "content": .null]
        }
        pending.removeValue(forKey: request.id)
        return (item.wire, result)
    }
}
