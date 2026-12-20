import Foundation

/// All routes are absolute paths on the already verified SSH channel. No URL
/// from a registration or schema can change the transport or receive a redirect.
actor OpenCodeClient: HarnessClient {
    private let http: any SSHHTTPClient
    private var schema = NativeSchema(.null)
    private var reader: Task<Void, Never>?
    private var closed = false

    init(_ http: any SSHHTTPClient) { self.http = http }

    func close() {
        closed = true
        reader?.cancel()
        reader = nil
    }

    func capabilities() async -> Set<HarnessFeature> {
        do { schema = try await NativeSchema(read("/openapi.json")) }
        catch { schema = NativeSchema(.null) }
        return Set<HarnessFeature>([.list, .create, .history, .send, .queue, .steer, .interrupt, .images, .textFiles,
                                   .references, .files, .agents, .models, .commands]).union(schema.routes.keys)
    }

    private static func encode(_ string: String) -> String {
        string.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-._~"))) ?? ""
    }

    private func segment(_ id: String) throws -> String {
        guard !id.isEmpty, id.utf8.count <= 1024, id != ".", id != "..",
              !id.contains("/"), !id.contains("\\"), !id.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        else { throw ClientFailure.invalidInput }
        return Self.encode(id)
    }

    private func path(_ id: String, _ suffix: String = "") throws -> String { "/api/session/" + (try segment(id)) + suffix }

    private func request(_ method: String, _ endpoint: String, _ body: JSON? = nil) async throws -> JSON {
        try Task.checkCancellation()
        guard !closed else { throw ClientFailure.disconnected }
        let response: SSHHTTPResponse
        do {
            response = try await http.request(method, endpoint, body: body?.encoded(),
                headers: body == nil ? [:] : ["Content-Type": "application/json"])
        } catch {
            // An interrupted write could have reached the host. Never replay a mutation here.
            if method != "GET" { throw ClientFailure.deliveryUnknown }
            throw error
        }
        guard (200..<300).contains(response.status) else {
            if response.status == 401 || response.status == 403 { throw ClientFailure.unauthorized }
            throw ClientFailure.rejected(response.status)
        }
        guard !closed else { throw ClientFailure.stale }
        if response.body.isEmpty { return .null }
        do { return try JSON(data: response.body) }
        catch { throw method == "GET" ? ClientFailure.invalidResponse : ClientFailure.deliveryUnknown }
    }

    private func read(_ endpoint: String, _ query: [String: String] = [:]) async throws -> JSON {
        let suffix = query.sorted(by: { $0.key < $1.key }).map { Self.encode($0.key) + "=" + Self.encode($0.value) }.joined(separator: "&")
        return try await request("GET", suffix.isEmpty ? endpoint : endpoint + "?" + suffix)
    }

    private func all(_ endpoint: String, _ query: [String: String] = [:]) async throws -> [JSON] {
        var seen = Set<String>()
        var rows: [JSON] = []
        var parameters = query
        while true {
            let page = try await read(endpoint, parameters)
            rows += try page.pageRows()
            guard let cursor = page["cursor"]["next"].nonempty else { return rows }
            guard seen.count < 100, rows.count < 10_000, seen.insert(cursor).inserted else { throw ClientFailure.tooLarge }
            parameters["cursor"] = cursor
        }
    }

    func events() async throws -> AsyncThrowingStream<HarnessEvent, Error> {
        guard reader == nil, !closed else { throw ClientFailure.stale }
        let source = try await http.events()
        guard reader == nil, !closed else { throw ClientFailure.stale }
        let pair = AsyncThrowingStream<HarnessEvent, Error>.makeStream(bufferingPolicy: .bufferingOldest(512))
        let task = Task.detached {
            do {
                var recent = Set<String>()
                var ordered = [String]()
                for try await data in source {
                    try Task.checkCancellation()
                    let frame = try JSON(data: data)
                    if let id = frame["id"].nonempty {
                        if !recent.insert(id).inserted { continue }
                        ordered.append(id)
                        if ordered.count > 1024 { recent.remove(ordered.removeFirst()) }
                    }
                    for event in try NativeProjection.events(frame) {
                        guard case .enqueued = pair.continuation.yield(event) else { throw ClientFailure.tooLarge }
                    }
                }
                pair.continuation.finish(throwing: ClientFailure.disconnected)
            } catch { pair.continuation.finish(throwing: error) }
        }
        reader = task
        pair.continuation.onTermination = { _ in task.cancel() }
        return pair.stream
    }

    func workspaces() async throws -> [Workspace] {
        let projects: [JSON]
        do { projects = try await all("/api/project") }
        catch ClientFailure.rejected(404) { projects = [try await read("/api/location").dataOrSelf] }
        return projects.compactMap { p in
            guard let dir = p["canonical"].nonempty ?? p["worktree"].nonempty ?? p["directory"].nonempty else { return nil }
            return Workspace(id: p["id"].nonempty ?? dir, directory: dir, name: p["name"].nonempty ?? dir)
        }
    }

    private func page(_ cursor: String?) -> [String: String] {
        if let cursor { return ["cursor": cursor, "limit": "50"] }
        return ["order": "desc", "limit": "50"]
    }

    func sessions(cursor: String?) async throws -> SessionPage {
        var params = page(cursor)
        params["parentID"] = "null"
        let value = try await read("/api/session", params)
        return SessionPage(sessions: try value.pageRows().map { try $0.sessionInfo() }, cursor: value["cursor"]["next"].nonempty)
    }

    func session(_ id: String) async throws -> RemoteSession {
        let result = try await read(path(id)).dataOrSelf.sessionInfo()
        guard result.id == id else { throw ClientFailure.invalidResponse }
        return result
    }

    func inventory(tracking: [String: String]) async throws -> RunInventory {
        let root = try await read("/api/session/active")
        guard let data = root["data"].object else { throw ClientFailure.invalidResponse }
        let runs = try data.map { id, state -> RunEvidence in
            guard !id.isEmpty, state["type"] == "running" else { throw ClientFailure.invalidResponse }
            return RunEvidence(sessionID: id, phase: .running, turnID: state["turnID"].nonempty)
        }
        return RunInventory(coverage: .complete, runs: runs)
    }

    func history(_ session: RemoteSession, cursor: String?) async throws -> HistoryPage {
        let value = try await read(path(session.id, "/message"), page(cursor))
        let rows = try value.pageRows().reversed().filter { item in
            if let boundary = session.revertedAt { return item["id"].text < boundary }
            return true
        }
        return HistoryPage(parts: try rows.flatMap(NativeProjection.message), cursor: value["cursor"]["next"].nonempty)
    }

    func inbox(_ session: RemoteSession) async throws -> [QueueItem] {
        try await all(path(session.id, "/inbox")).compactMap { item in
            let payload = item["payload"]
            guard item["type"] == "user", let id = item["id"].nonempty,
                  payload["source"] == .null || payload["source"]["kind"] == "user",
                  let delivery = Delivery(rawValue: item["delivery"].text) else { return nil }
            return QueueItem(id: id, text: payload["metadata"]["displayText"].string ?? payload["text"].text,
                             delivery: delivery, hasAttachments: !payload["files"].values.isEmpty)
        }
    }

    func updateQueue(_ item: QueueItem, session: RemoteSession, steer: Bool) async throws {
        guard schema.queueEditing else { throw ClientFailure.unsupported }
        guard try await inbox(session).contains(item) else { throw ClientFailure.stale }
        let endpoint = try path(session.id, "/inbox/" + segment(item.id))
        _ = try await request(steer ? "PATCH" : "DELETE", endpoint, steer ? ["delivery": "steer"] : nil)
    }

    func canUpdateQueue() -> Bool { schema.queueEditing }

    func pending(directory: String) async throws -> [ReviewRequest] {
        let q = ["location[directory]": directory]
        let permissions = try await all("/api/permission/request", q)
        let forms = try await all("/api/form", q)
        return try permissions.map { try NativeReview.request($0, directory: directory, form: false) } +
            forms.map { try NativeReview.request($0, directory: directory, form: true) }
    }

    func reviews(_ session: RemoteSession) async throws -> [ReviewRequest] {
        let permissions = try await all(path(session.id, "/permission"))
        let forms = try await all("/api/form", ["location[directory]": session.directory])
        let result = try permissions.map { try NativeReview.request($0, directory: session.directory, form: false) } +
            forms.map { try NativeReview.request($0, directory: session.directory, form: true) }
        return result.filter { $0.sessionID == session.id }
    }

    func reply(_ request: ReviewRequest, answer: ReviewAnswer) async throws {
        let current = try await session(request.sessionID)
        guard current.directory == request.directory, try await reviews(current).contains(request) else {
            throw ClientFailure.stale
        }
        try request.validate(answer)
        let id = try segment(request.id)
        switch answer {
        case .decision(let choice):
            guard choice == "once" || choice == "reject" || (choice == "always" && !request.scope.isEmpty) else {
                throw ClientFailure.invalidInput
            }
            _ = try await self.request("POST", path(current.id, "/permission/\(id)/reply"), ["decision": .string(choice)])
        case .reject:
            _ = try await self.request("DELETE", path(current.id, "/form/\(id)"))
        case .answers(let rows):
            _ = try await self.request("POST", path(current.id, "/form/\(id)/reply"), NativeReview.formBody(request, rows: rows))
        }
    }

    func create(directory: String, workspaceID: String?, title: String) async throws -> RemoteSession {
        var body: [String: JSON] = ["location": ["directory": .string(directory)]]
        if !title.isEmpty { body["title"] = .string(title) }
        let value = try await request("POST", "/api/session", .object(body))
        guard let created = try? value.dataOrSelf.sessionInfo() else { throw ClientFailure.deliveryUnknown }
        return created
    }

    func options(_ session: RemoteSession) async throws -> ComposerOptions {
        let q = ["location[directory]": session.directory]
        let agents = (try? await all("/api/agent", q)) ?? []
        let commands = (try? await all("/api/command", q)) ?? []
        let models = (try? await all("/api/model", q)) ?? []
        var choices: [ModelChoice] = []
        for model in models where model["enabled"] != false {
            guard let id = model["id"].nonempty, let provider = model["providerID"].nonempty else { continue }
            let name = provider + " · " + (model["name"].nonempty ?? id)
            choices.append(ModelChoice(id: id, name: name, provider: provider))
            let variants = model["variants"]
            let keys = variants.object?.keys.sorted() ?? variants.values.compactMap { $0.nonempty ?? $0["id"].nonempty }
            for key in keys { choices.append(ModelChoice(id: id, name: name + " · " + key, provider: provider, variant: key)) }
        }
        return ComposerOptions(models: choices, agents: agents.filter { $0["hidden"] != true }.compactMap { $0["id"].nonempty ?? $0["name"].nonempty },
                               commands: commands.compactMap { $0["name"].nonempty })
    }

    func send(_ prompt: Prompt, to session: RemoteSession) async throws -> Admission {
        guard !prompt.isEmpty else { throw ClientFailure.invalidInput }
        try InputPolicy.validate(prompt.attachments)
        var files = try prompt.references.map { name -> JSON in
            let relative = try InputPolicy.relativePath(name)
            let url = URL(fileURLWithPath: session.directory, isDirectory: true).appendingPathComponent(relative)
            return ["uri": .string(url.absoluteString), "name": .string(url.lastPathComponent)]
        }
        files += prompt.attachments.map { ["uri": .string("data:\($0.mime);base64," + $0.data.base64EncodedString()), "name": .string($0.name)] }
        var metadata: [String: JSON] = [:]
        if let agent = prompt.agent {
            if prompt.delivery == .steer { _ = try await request("POST", path(session.id, "/agent"), ["agent": .string(agent)]) }
            metadata["agent"] = .string(agent)
        }
        if let model = prompt.model, let provider = model.provider {
            var ref: [String: JSON] = ["providerID": .string(provider)]
            if let variant = model.variant { ref["variant"] = .string(variant) }
            ref["id"] = .string(model.id)
            if prompt.delivery == .steer { _ = try await request("POST", path(session.id, "/model"), ["model": .object(ref)]) }
            ref["modelID"] = ref.removeValue(forKey: "id")
            metadata["model"] = .object(ref)
        }
        var body: [String: JSON] = ["text": .string(prompt.text), "delivery": .string(prompt.delivery.rawValue)]
        if !files.isEmpty { body["files"] = .array(files) }
        if let command = prompt.command {
            body["name"] = .string(command)
            _ = try await request("POST", path(session.id, "/command"), .object(body))
        } else {
            body["id"] = .string(prompt.id)
            if !metadata.isEmpty { body["metadata"] = .object(metadata) }
            let receipt = try await request("POST", path(session.id, "/prompt"), .object(body))["data"]
            guard receipt["sessionID"].string == session.id, receipt["id"].string == prompt.id, receipt["type"] == "user",
                  Delivery(rawValue: receipt["delivery"].text) != nil,
                  receipt["time"]["created"].int != nil || receipt["timeCreated"].int != nil,
                  receipt["payload"]["text"].string != nil else { throw ClientFailure.deliveryUnknown }
        }
        return Admission()
    }

    func interrupt(_ session: RemoteSession, turnID: String?) async throws {
        let response = try await request("POST", path(session.id, "/interrupt"))
        guard response == .null || response["interrupted"] == true else { throw ClientFailure.stale }
    }

    func changes(_ session: RemoteSession) async throws -> [FileChange] {
        guard let route = schema.routes[.changes] else { throw ClientFailure.unsupported }
        return try await all(path(session.id, route.suffix)).map { item in
            guard let path = item["file"].nonempty ?? item["path"].nonempty else { throw ClientFailure.invalidResponse }
            return FileChange(path: path, patch: item["patch"].text, additions: Int(item["additions"].int ?? 0),
                              deletions: Int(item["deletions"].int ?? 0), binary: item["binary"] == true,
                              truncated: item["more"] == true)
        }
    }

    func mutate(_ action: SessionMutation, session: RemoteSession) async throws -> RemoteSession? {
        let feature: HarnessFeature
        let body: JSON?
        switch action {
        case .rename(let title): feature = .rename; body = ["title": .string(title)]
        case .archive(let archive): feature = archive ? .archive : .restore; body = ["archived": .bool(archive)]
        case .fork: feature = .fork; body = [:]
        case .revert(let message): feature = .revert; body = ["messageID": .string(message)]
        case .unrevert: feature = .unrevert; body = nil
        }
        guard let route = schema.routes[feature] else { throw ClientFailure.unsupported }
        let result = try await request(route.method, path(session.id, route.suffix), body)
        if feature == .fork {
            guard let fork = try? result.dataOrSelf.sessionInfo(), fork.id != session.id else { throw ClientFailure.deliveryUnknown }
            return fork
        }
        return nil
    }
}
