import Foundation

/// A service may be upgraded independently of Lagoon. Only use optional writes
/// whose method, path and request shape match a client operation.
struct NativeSchema: Sendable {
    struct Route: Sendable {
        let method: String
        let suffix: String
    }
    var routes: [HarnessFeature: Route] = [:]
    var queueEditing = false

    init(_ document: JSON) {
        func schema(_ value: JSON, depth: Int = 0) -> JSON {
            guard depth < 16 else { return .null }
            if let ref = value["$ref"].string, ref.hasPrefix("#/") {
                let node = ref.dropFirst(2).split(separator: "/").reduce(document) { node, key in
                    node[String(key).replacingOccurrences(of: "~1", with: "/").replacingOccurrences(of: "~0", with: "~")]
                }
                return schema(node, depth: depth + 1)
            }
            if let first = (value["anyOf"].values + value["oneOf"].values).first(where: { $0["type"] != "null" }) {
                return schema(first, depth: depth + 1)
            }
            return value
        }
        for (path, ops) in document["paths"].object ?? [:] {
            let pieces = path.split(separator: "/")
            guard path.hasPrefix("/api/session/"), pieces.count >= 3,
                  pieces[2].first == "{", pieces[2].last == "}" else { continue }
            let suffix = String(path.dropFirst("/api/session/".count + pieces[2].count))
            func accepts(_ method: String, _ field: String? = nil, _ type: String? = nil) -> Bool {
                let op = ops[method]
                guard op.object != nil else { return false }
                let body = schema(op["requestBody"])
                let shape = schema(body["content"]["application/json"]["schema"])
                guard shape["required"].values.allSatisfy({ $0.string == field && field != nil }) else { return false }
                guard let field else {
                    return body["required"] != true || (shape["type"] == "object" && (shape["minProperties"].int ?? 0) == 0)
                }
                let property = schema(shape["properties"][field])
                return property.object != nil && (type == nil || property["type"].string == type)
            }
            func add(_ feature: HarnessFeature, _ method: String) {
                if routes[feature] == nil || suffix == "" || method == "DELETE" {
                    routes[feature] = Route(method: method, suffix: suffix)
                }
            }
            switch suffix {
            case "":
                if accepts("patch", "title", "string") { add(.rename, "PATCH") }
                if accepts("patch", "archived", "boolean") {
                    add(.archive, "PATCH")
                    let prop = schema(schema(ops["patch"]["requestBody"])["content"]["application/json"]["schema"])
                    let allowed = schema(prop["properties"]["archived"])
                    if allowed["const"] != true && (allowed["enum"].array == nil || allowed["enum"].values.contains(false)) {
                        add(.restore, "PATCH")
                    }
                }
            case "/diff" where accepts("get"): add(.changes, "GET")
            case "/fork" where accepts("post"): add(.fork, "POST")
            case "/rename" where accepts("post", "title", "string"): add(.rename, "POST")
            case "/revert/stage" where accepts("post", "messageID", "string"): add(.revert, "POST")
            case "/revert" where accepts("delete"): add(.unrevert, "DELETE")
            case "/revert/clear" where accepts("post"): add(.unrevert, "POST")
            case "/inbox/{inboxID}": queueEditing = accepts("patch", "delivery") && accepts("delete")
            default: break
            }
        }
    }
}

extension JSON {
    var nonempty: String? { text.isEmpty ? nil : string }
    var epoch: Date? {
        guard let int, int > 0 else { return nil }
        return Date(timeIntervalSince1970: Double(int) / 1000)
    }
    var dataOrSelf: JSON { self["data"] == .null ? self : self["data"] }
    var printable: String {
        if self == .null { return "" }
        if let string { return string }
        return (try? String(decoding: encoded(), as: UTF8.self)) ?? ""
    }

    func sessionInfo() throws -> RemoteSession {
        let info = self["info"].object == nil ? self : self["info"]
        let t = info["time"]
        guard let id = info["id"].nonempty, let directory = info["location"]["directory"].nonempty ?? info["directory"].nonempty else {
            throw ClientFailure.invalidResponse
        }
        let outcome: RunPhase? = switch info["outcome"].text {
        case "succeeded": .completed
        case "failed": .failed
        case "interrupted": .stopped
        default: nil
        }
        return RemoteSession(
            id: id, title: info["title"].nonempty ?? id, directory: directory,
            workspaceID: info["projectID"].nonempty ?? info["location"]["project"]["id"].nonempty,
            parentID: info["parentID"].nonempty, updated: t["updated"].epoch ?? t["created"].epoch ?? .distantPast,
            archived: t["archived"].int != nil, revertedAt: info["revert"]["messageID"].nonempty,
            lastOutcome: outcome, outcomeTime: t["idle"].epoch, turnID: info["turnID"].nonempty
        )
    }

    func pageRows() throws -> [JSON] {
        guard let rows = dataOrSelf.array else { throw ClientFailure.invalidResponse }
        return rows
    }
}
