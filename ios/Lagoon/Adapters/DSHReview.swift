import Foundation

/// Keep delivery handles separate from display data. A projected question can
/// use userQuestions/answer only when continued and no reply is already queued.
struct DSHReview: Sendable {
    let clientID: String?
    let eventID: String?
    let callID: String?
    let timed: Bool
    var request: ReviewRequest

    static func live(_ frame: JSON, owner: String, session: RemoteSession) throws -> DSHReview {
        let event = try frame["eventId"].requireID()
        let data = frame["request"]
        let revision = UUID().uuidString
        if frame["event"] == "approval/request" {
            let choices = [ReviewChoice(id: "allowed-once", label: "Allow once"),
                           ReviewChoice(id: "rejected", label: "Decline", destructive: true)]
            let request = ReviewRequest(id: "dsh:approval:\(event)", sessionID: session.id, kind: .permission,
                title: data["toolName"].string ?? "Permission", detail: data.display, directory: session.directory,
                choices: choices, turnID: session.turnID, revision: revision)
            return DSHReview(clientID: owner, eventID: event, callID: nil, timed: false, request: request)
        }
        guard frame["event"] == "user-questions/request" else { throw AdapterError.unsupported }
        let wait = data["wait"]
        let call = try wait == .null ? nil : wait["callId"].requireID()
        guard wait["timed"] == .null || wait["timed"].bool != nil else { throw AdapterError.malformed }
        let request = try question(data, call: call, event: event, session: session)
        return DSHReview(clientID: owner, eventID: event, callID: call, timed: wait["timed"] == true, request: request)
    }

    private static func question(_ data: JSON, call: String?, event: String?, session: RemoteSession) throws -> ReviewRequest {
        let id = call.map { "dsh:question:\(session.id.utf8.count):\(session.id):\($0.utf8.count):\($0)" }
            ?? event.map { "dsh:question-event:\(session.id.utf8.count):\(session.id):\($0.utf8.count):\($0)" }
            ?? "dsh:question-event:\(session.id.utf8.count):\(session.id):0:"
        let fields = try data["questions"].objects(maximum: 32).map { row in
            let options = try row["options"] == .null ? [] : row["options"].objects(maximum: 64)
            let choices = try options.map { option in
                let label = try option["label"].requireID()
                return ReviewChoice(id: label,
                    label: [label, option["description"].text].filter { !$0.isEmpty }.joined(separator: " · "))
            }
            let prompt = [row["header"].text, try row["question"].requireID(), row["detail"].text]
                .filter { !$0.isEmpty }.joined(separator: "\n")
            return ReviewField(id: try row["id"].requireID(), prompt: prompt, choices: choices,
                multiple: row["multiSelect"] == true, allowText: true)
        }
        let request = ReviewRequest(id: id, sessionID: session.id, kind: .question, title: "Question",
            detail: "", directory: session.directory, fields: fields, turnID: event == nil ? nil : session.turnID,
            durable: event == nil, canDismiss: event != nil, revision: UUID().uuidString)
        try RPCReviews.validate(request)
        return request
    }

    static func continued(_ values: JSON, session: RemoteSession) throws -> [DSHReview]? {
        guard values["userQuestions"].object != nil, values["inbox"].object != nil else { return nil }
        var queued = Set<String>()
        for key in ["next-step", "next-turn"] where values["inbox"][key] != .null {
            for item in try values["inbox"][key].objects() where item["source"]["kind"] == "user-question-reply" {
                queued.insert(try item["source"]["callId"].requireID())
            }
        }
        var result = [DSHReview]()
        var seen = Set<String>()
        for row in try values["userQuestions"]["active"].objects(maximum: 512) {
            let callID = try row["callId"].requireID()
            guard seen.insert(callID).inserted else { throw AdapterError.malformed }
            guard row["state"] == "continued", !queued.contains(callID) else { continue }
            let request = try question(row, call: callID, event: nil, session: session)
            result.append(DSHReview(clientID: nil, eventID: nil, callID: callID, timed: false, request: request))
        }
        return result
    }

    func check(_ candidate: ReviewRequest) throws {
        var actual = request
        // The countdown is populated by attachWait after the review becomes visible.
        actual.deadline = candidate.deadline
        guard candidate == actual else { throw ClientFailure.stale }
        if let deadline = request.deadline, deadline <= Date() { throw ClientFailure.expired }
    }

    func result(for answer: ReviewAnswer) throws -> JSON {
        switch answer {
        case .decision(let id):
            guard request.kind == .permission, request.choices.contains(where: { $0.id == id }) else {
                throw ClientFailure.invalidInput
            }
            return ["kind": "result", "value": .string(id)]
        case .reject:
            guard request.canDismiss else { throw ClientFailure.unsupported }
            return Self.rejection("ASK_CANCELLED")
        case .answers(let answers):
            guard request.kind == .question else { throw ClientFailure.invalidInput }
            try RPCReviews.validate(answers, fields: request.fields)
            let rows: [JSON] = try zip(request.fields, answers).map { field, values in
                let options = Set(field.choices.map(\.id))
                let selected = values.filter(options.contains)
                let custom = values.filter { !options.contains($0) }
                guard custom.count <= 1 else { throw ClientFailure.invalidInput }
                var row: [String: JSON] = ["id": .string(field.id), "selected": .array(selected.map(JSON.string))]
                if let text = custom.first { row["custom"] = .string(text) }
                return .object(row)
            }
            let value: JSON = ["answers": .array(rows)]
            return eventID == nil ? value : ["kind": "result", "value": value]
        }
    }

    static func rejection(_ code: String) -> JSON {
        ["kind": "rejected", "error": ["code": .string(code), "message": .string(code)]]
    }

    func deliver(_ value: JSON, through gateway: DSHGateway) async throws {
        if let eventID, let clientID {
            _ = try await gateway.call("$events/result",
                ["clientId": .string(clientID), "eventId": .string(eventID), "outcome": value])
        } else if let callID {
            let result = try await gateway.call("userQuestions/answer",
                ["agentId": .string(request.sessionID), "callId": .string(callID), "answer": value])
            guard result == true else { throw ClientFailure.stale }
        } else { throw ClientFailure.stale }
    }
}
