import Foundation

extension ReviewRequest {
    func validate(_ answer: ReviewAnswer, now: Date = Date()) throws {
        if let deadline, deadline <= now { throw ClientFailure.expired }
        switch answer {
        case .decision(let id):
            guard kind == .permission, choices.filter({ $0.id == id }).count == 1 else {
                throw ClientFailure.invalidInput
            }
        case .reject:
            guard kind == .question, canDismiss else { throw ClientFailure.unsupported }
        case .answers(let rows):
            guard kind == .question, rows.count == fields.count, !fields.isEmpty else { throw ClientFailure.invalidInput }
            for (field, row) in zip(fields, rows) {
                let nonempty = row.allSatisfy { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                guard (field.multiple || row.count <= 1), Set(row).count == row.count,
                      nonempty, !field.required || !row.isEmpty,
                      field.allowText || row.allSatisfy({ field.choices.map(\.id).contains($0) })
                else { throw ClientFailure.invalidInput }
            }
        }
    }
}

enum NativeReview {
    static func request(_ item: JSON, directory: String, form: Bool) throws -> ReviewRequest {
        guard let id = item["id"].nonempty, let session = item["sessionID"].nonempty else {
            throw ClientFailure.invalidResponse
        }
        var request = ReviewRequest(
            id: id, sessionID: session, kind: form ? .question : .permission,
            title: item["action"].nonempty ?? item["title"].text,
            detail: [item["message"].text, item["description"].text, item["resources"].values.map(\.printable).joined(separator: "\n"),
                     item["metadata"].printable, item["input"].printable].filter { !$0.isEmpty }.joined(separator: "\n"),
            directory: directory, turnID: item["turnID"].nonempty, deadline: item["deadline"].epoch,
            durable: true, canDismiss: form, revision: item.printable
        )
        if !form {
            guard !request.title.isEmpty else { throw ClientFailure.invalidResponse }
            request.choices = [ReviewChoice(id: "once", label: "Allow once")]
            let scope = item["save"].values.compactMap(\.nonempty)
            if !scope.isEmpty, scope.count == item["save"].values.count, scope.allSatisfy({ !$0.trimmingCharacters(in: .whitespaces).isEmpty }) {
                request.scope = scope
                request.choices.append(ReviewChoice(id: "always", label: "Save rule", persistent: true))
            }
            request.choices.append(ReviewChoice(id: "reject", label: "Reject", destructive: true))
            return request
        }
        let fields = item["fields"].values
        guard !fields.isEmpty, fields.count <= 64, Set(fields.map { $0["key"] }).count == fields.count,
              item["secret"] != true else {
            request.kind = .hostOnly
            return request
        }
        for field in fields {
            let type = field["type"].text
            guard let key = field["key"].nonempty,
                  ["string", "boolean", "integer", "number", "select", "multiselect"].contains(type),
                  field["hidden"] != true, field["secret"] != true, field["sensitive"] != true,
                  field["format"] != "password", field["pattern"] == .null, field["when"].values.isEmpty
            else { request.kind = .hostOnly; break }
            var choices = field["options"].values.compactMap { option -> ReviewChoice? in
                guard let label = option["label"].nonempty else { return nil }
                return ReviewChoice(id: option["value"].nonempty ?? label, label: label)
            }
            guard choices.count == field["options"].values.count, Set(choices.map(\.id)).count == choices.count else {
                request.kind = .hostOnly
                break
            }
            if type == "boolean" {
                choices = [ReviewChoice(id: "true", label: "Yes"), ReviewChoice(id: "false", label: "No")]
            }
            let prompt = [field["title"].nonempty ?? key, field["description"].text].filter { !$0.isEmpty }.joined(separator: "\n")
            let text = field["custom"] == true || (choices.isEmpty && ["string", "number", "integer"].contains(type))
            if !text && choices.isEmpty { request.kind = .hostOnly; break }
            request.fields.append(ReviewField(id: key, prompt: prompt, choices: choices, multiple: type == "multiselect",
                                              allowText: text, required: field["required"] == true))
        }
        return request
    }

    static func formBody(_ request: ReviewRequest, rows: [[String]]) throws -> JSON {
        try request.validate(.answers(rows))
        let fields = try JSON(data: Data((request.revision ?? "").utf8))["fields"].values
        guard fields.count == rows.count else { throw ClientFailure.stale }
        var result: [String: JSON] = [:]
        for (index, field) in fields.enumerated() {
            let key = request.fields[index].id
            guard key == field["key"].text else { throw ClientFailure.stale }
            let row = rows[index]
            guard let first = row.first else { continue }
            func within(_ n: Double, _ minKey: String, _ maxKey: String) -> Bool {
                n >= (Double(field[minKey].printable) ?? -.infinity) && n <= (Double(field[maxKey].printable) ?? .infinity)
            }
            switch field["type"].text {
            case "number", "integer":
                guard let value = Double(first), value.isFinite, within(value, "minimum", "maximum") else {
                    throw ClientFailure.invalidInput
                }
                if field["type"] == "integer" {
                    guard let i = Int64(first) else { throw ClientFailure.invalidInput }
                    result[key] = .int(i)
                } else { result[key] = .double(value) }
            case "boolean": result[key] = .bool(first == "true")
            case "multiselect":
                guard within(Double(row.count), "minItems", "maxItems") else { throw ClientFailure.invalidInput }
                result[key] = .array(row.map(JSON.string))
            case "string", "select":
                guard within(Double(first.count), "minLength", "maxLength") else { throw ClientFailure.invalidInput }
                result[key] = .string(first)
            default: throw ClientFailure.unsupported
            }
        }
        return ["answer": .object(result)]
    }
}
