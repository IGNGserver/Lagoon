import Foundation

/// Antigravity and OpenCode negotiate independent ACP sessions on separate exec
/// channels. No task or permission can be continued after the channel closes.
actor ACPClient: HarnessClient {
    private let rpc: StdioRPC
    private let lease: any SSHLease
    private let provider: String
    private var feed = AdapterEvents()
    private var features: JSON = [:]
    private var known: [String: RemoteSession] = [:]
    private var roots: [String: [String]] = [:]
    private var config: [String: [JSON]] = [:]
    private var transcripts: [String: ACPTranscript] = [:]
    private var loading: [String: Task<Void, Error>] = [:]
    private var active: [String: RunEvidence] = [:]
    private var submitting = Set<String>()
    private var completed: [String: (String, RunPhase)] = [:]
    private var requests = RPCReviews()

    private var supportsList: Bool { features["sessionCapabilities"]["list"].object != nil }
    private var supportsRoots: Bool { features["sessionCapabilities"]["additionalDirectories"].object != nil }
    private var supportsLoad: Bool { features["loadSession"] == true }
    private var supportsImages: Bool { features["promptCapabilities"]["image"] == true }

    private init(_ stream: any SSHStream, lease: any SSHLease, antigravity: Bool) {
        rpc = StdioRPC(pipe: stream, acp: true)
        self.lease = lease
        provider = antigravity ? "antigravity" : "opencode-acp"
    }

    static func connect(_ stream: any SSHStream, lease: any SSHLease, antigravity: Bool) async throws -> ACPClient {
        let client = ACPClient(stream, lease: lease, antigravity: antigravity)
        do {
            try await client.initialize()
            return client
        } catch {
            await client.close()
            throw error
        }
    }

    private func initialize() async throws {
        try await rpc.start(events: { [weak self] value in
            try await self?.receive(value)
        }, disconnected: { [weak self] in await self?.disconnect() })
        let result = try await call("initialize", ["protocolVersion": 1,
            "clientInfo": ["name": "lagoon", "version": "1"], "clientCapabilities": ["elicitation": ["form": [:]]]])
        guard result["protocolVersion"] == 1, result["agentCapabilities"].object != nil else { throw ClientFailure.unsupported }
        features = result["agentCapabilities"]
    }

    private func call(_ method: String, _ params: JSON) async throws -> JSON {
        do { return try await rpc.call(method, params) }
        catch AdapterError.rpc(-32000) { throw ClientFailure.unauthorized }
    }

    private func disconnect() {
        feed.finish(ClientFailure.disconnected)
        active.removeAll()
        loading.values.forEach { $0.cancel() }
        loading.removeAll()
        transcripts.removeAll()
        requests = RPCReviews()
    }

    func close() async {
        feed.finish()
        await rpc.close()
    }

    func capabilities() -> Set<HarnessFeature> {
        var options: Set<HarnessFeature> = [.create, .send, .interrupt, .files, .references]
        if supportsList { options.insert(.list) }
        if supportsLoad { options.insert(.history) }
        if supportsImages { options.insert(.images) }
        if config.values.contains(where: { Self.modelOption($0) != nil }) { options.insert(.models) }
        return options
    }

    func events() throws -> AsyncThrowingStream<HarnessEvent, Error> { try feed.stream() }

    func inventory(tracking: [String: String]) throws -> RunInventory {
        guard !feed.closed else { throw ClientFailure.disconnected }
        // The peer exposes no global inventory. An empty connection proves nothing.
        return RunInventory(coverage: active.isEmpty ? .unavailable : .observed, runs: Array(active.values))
    }

    /// Only a file URI needs decoding. A raw POSIX path may contain literal % escapes.
    static func path(_ text: String) throws -> String {
        guard text.lowercased().hasPrefix("file:") else { return try AgentInput.directory(text) }
        guard let value = URLComponents(string: text), value.user == nil, value.password == nil,
              value.port == nil, value.query == nil, value.fragment == nil,
              ["", "localhost"].contains(value.host?.lowercased() ?? ""),
              let path = value.percentEncodedPath.removingPercentEncoding else { throw AdapterError.directory }
        return try AgentInput.directory(path)
    }

    func workspaces() async throws -> [Workspace] {
        if supportsList { _ = try await AgentInput.catalog(self) }
        return Set(roots.values.flatMap { $0 }).sorted().map(AgentInput.workspace)
    }

    func sessions(cursor: String?) async throws -> SessionPage {
        guard !feed.closed else { throw ClientFailure.disconnected }
        guard supportsList else {
            let rows = cursor == nil ? known.values.sorted { $0.updated > $1.updated } : []
            return SessionPage(sessions: rows)
        }
        let page = try await call("session/list", cursor.map { ["cursor": .string($0)] } ?? [:])
        let sessions = try page["sessions"].objects().map { row in
            let id = try (row["sessionId"].string == nil ? row["id"] : row["sessionId"]).requireID()
            let directory = try Self.path(row["cwd"].string ?? row["path"].text)
            var locations = [directory]
            if supportsRoots, row["additionalDirectories"] != .null {
                guard let values = row["additionalDirectories"].array, values.count <= 64 else { throw AdapterError.malformed }
                locations += try values.map { try Self.path($0.text) }
            }
            if let previous = roots[id], previous != locations, transcripts[id] != nil {
                // A peer changing roots cannot inherit a loaded session's grants.
                throw ClientFailure.stale
            }
            roots[id] = locations
            let session = RemoteSession(id: id, title: row["title"].string ?? known[id]?.title ?? id,
                directory: directory, workspaceID: directory, updated: row["updatedAt"].remoteDate ?? known[id]?.updated ?? .distantPast)
            known[id] = session
            return session
        }
        return try SessionPage(sessions: sessions, cursor: page["nextCursor"].nextCursor())
    }

    func session(_ id: String) async throws -> RemoteSession {
        guard !feed.closed else { throw ClientFailure.disconnected }
        if let session = known[id] { return session }
        guard supportsList else { throw ClientFailure.unsupported }
        var cursor: String?
        var seen = Set<String>()
        repeat {
            let page = try await sessions(cursor: cursor)
            if let session = known[id] { return session }
            cursor = page.cursor
            if let cursor, !seen.insert(cursor).inserted || seen.count > 100 { throw AdapterError.malformed }
        } while cursor != nil
        throw ClientFailure.unavailable
    }

    func create(directory: String, workspaceID: String?, title: String) async throws -> RemoteSession {
        let root = try AgentInput.directory(directory)
        _ = try await lease.listFiles(root: root, path: "")
        try Task.checkCancellation()
        let result = try await call("session/new", ["cwd": .string(root), "mcpServers": []])
        let id = try result["sessionId"].requireID()
        guard known[id] == nil else { throw ClientFailure.stale }
        let session = RemoteSession(id: id, title: title.isEmpty ? id : title, directory: root, workspaceID: root)
        known[id] = session
        roots[id] = [root]
        transcripts[id] = ACPTranscript()
        config[id] = result["configOptions"].values
        return session
    }

    private func check(_ session: RemoteSession) throws {
        guard !feed.closed, known[session.id]?.directory == session.directory else { throw ClientFailure.stale }
    }

    private func load(_ session: RemoteSession) async throws {
        try check(session)
        let id = session.id
        if let existing = loading[id] { return try await existing.value }
        guard transcripts[id] == nil else { return }
        guard supportsLoad else { throw ClientFailure.unsupported }
        let task = Task {
            defer { loading[id] = nil }
            let locations = roots[id] ?? [session.directory]
            var params: [String: JSON] = ["sessionId": .string(id), "cwd": .string(session.directory), "mcpServers": []]
            if supportsRoots, locations.count > 1 {
                params["additionalDirectories"] = .array(locations.dropFirst().map(JSON.string))
            }
            transcripts[id] = ACPTranscript()
            do {
                let result = try await call("session/load", .object(params))
                try check(session)
                config[id] = result["configOptions"].values
                transcripts[id]?.barrier()
            } catch {
                transcripts[id] = nil
                throw error
            }
        }
        loading[id] = task
        try await task.value
    }

    func history(_ session: RemoteSession, cursor: String?) async throws -> HistoryPage {
        try await load(session)
        guard let value = transcripts[session.id] else { throw ClientFailure.stale }
        return try value.page(cursor: cursor)
    }

    private static func modelOption(_ config: [JSON]) -> JSON? {
        config.first { $0["type"] == "select" && ($0["id"] == "model" || $0["category"] == "model") }
    }

    private func models(_ id: String) -> [ModelChoice] {
        guard let selector = Self.modelOption(config[id] ?? []) else { return [] }
        let rows = selector["options"].values.flatMap { $0["options"].array ?? [$0] }
        return rows.compactMap { option in
            guard let value = option["value"].string, !value.isEmpty else { return nil }
            return ModelChoice(id: value, name: option["name"].string ?? value, provider: provider)
        }
    }

    func options(_ session: RemoteSession) async throws -> ComposerOptions {
        try await load(session)
        return ComposerOptions(models: models(session.id))
    }

    func send(_ prompt: Prompt, to session: RemoteSession) async throws -> Admission {
        try AgentInput.validate(prompt)
        guard prompt.delivery == .queue, prompt.expectedTurnID == nil, prompt.command == nil, prompt.agent == nil,
              supportsImages || prompt.attachments.isEmpty else { throw ClientFailure.unsupported }
        let id = session.id
        guard active[id] == nil, submitting.insert(id).inserted else { throw ClientFailure.stale }
        defer { submitting.remove(id) }
        try await load(session)
        var content: [JSON] = []
        if !prompt.text.isEmpty { content.append(["type": "text", "text": .string(prompt.text)]) }
        for reference in prompt.references {
            let uri = try AgentInput.fileReference(reference, directory: session.directory)
            let name = reference.split(separator: "/").last.map(String.init) ?? reference
            content.append(["type": "resource_link", "name": .string(name), "uri": .string(uri)])
        }
        for image in prompt.attachments {
            content.append(["type": "image", "mimeType": .string(image.mime), "data": .string(image.data.base64EncodedString())])
        }
        if let choice = prompt.model {
            guard models(id).contains(choice), let option = Self.modelOption(config[id] ?? []) else {
                throw ClientFailure.stale
            }
            if option["currentValue"].string != choice.id {
                let result = try await call("session/set_config_option",
                    ["sessionId": .string(id), "configId": .string(try option["id"].requireID()), "value": .string(choice.id)])
                config[id] = try result["configOptions"].objects()
                guard Self.modelOption(config[id] ?? [])?["currentValue"].string == choice.id else { throw ClientFailure.stale }
            }
        }
        try Task.checkCancellation()
        try check(session)
        let token = UUID().uuidString
        completed[id] = nil
        let run = RunEvidence(sessionID: id, phase: .running, turnID: token, started: true)
        active[id] = run
        let echo = TimelinePart(id: prompt.id, messageID: prompt.id, kind: .user, text: prompt.text, time: Date())
        try transcripts[id]?.addEcho(echo)
        do {
            try await rpc.begin("session/prompt", ["sessionId": .string(id), "prompt": .array(content)],
                timeout: .seconds(1800)) { [weak self] result in
                await self?.end(id, token: token, result: result)
            }
        } catch {
            active.removeValue(forKey: id)
            throw ClientFailure.deliveryUnknown
        }
        if let (prior, phase) = completed[id], prior == token { return Admission(turnID: token, phase: phase) }
        guard active[id]?.turnID == token else { throw ClientFailure.deliveryUnknown }
        try feed.emit(.run(run))
        try feed.emit(.part(sessionID: id, part: echo, append: false))
        return Admission(turnID: token, phase: .running)
    }

    private func end(_ id: String, token: String, result: Result<JSON, Error>) async {
        guard active[id]?.turnID == token else { return }
        let phase: RunPhase
        switch result {
        case .success(let value):
            phase = switch value["stopReason"].text {
            case "end_turn": .completed
            case "cancelled": .stopped
            case "refusal", "max_tokens", "max_turn_requests": .failed
            default: .unknown
            }
        case .failure(AdapterError.rpc): phase = .failed
        case .failure: phase = .unknown
        }
        active[id] = nil
        completed[id] = (token, phase)
        transcripts[id]?.barrier()
        do {
            for (_, review) in requests.expire(sessionID: id) {
                try feed.emit(.resolved(sessionID: id, requestID: review.id))
            }
            try feed.emit(.run(RunEvidence(sessionID: id, phase: phase, turnID: token)))
            try feed.emit(.refresh(sessionID: id))
        } catch { await rpc.close() }
    }

    func interrupt(_ session: RemoteSession, turnID: String?) async throws {
        try check(session)
        let id = session.id
        guard let turnID, active[id]?.turnID == turnID else { throw ClientFailure.stale }
        try await rpc.notify("session/cancel", ["sessionId": .string(id)])
        for (wire, review) in requests.expire(sessionID: id, turn: turnID) {
            try feed.emit(.resolved(sessionID: id, requestID: review.id))
            try await rpc.respond(wire, review.kind == .question ? ["action": "cancel"] : ["outcome": ["outcome": "cancelled"]])
        }
    }

    func reviews(_ session: RemoteSession) throws -> [ReviewRequest] {
        try check(session)
        return requests.list(session)
    }

    func reply(_ request: ReviewRequest, answer: ReviewAnswer) async throws {
        guard !feed.closed, known[request.sessionID]?.directory == request.directory,
              active[request.sessionID]?.turnID == request.turnID else { throw ClientFailure.stale }
        let (id, value) = try requests.consume(request, answer: answer)
        try await rpc.respond(id, value)
        try feed.emit(.resolved(sessionID: request.sessionID, requestID: request.id))
    }

    private func receive(_ frame: JSON) async throws {
        let method = frame["method"]
        let params = frame["params"]
        let id = params["sessionId"].text
        if method == "$/cancel_request" {
            let wire = try PeerID(params["requestId"])
            if let review = requests.remove(wire) {
                try feed.emit(.resolved(sessionID: review.sessionID, requestID: review.id))
                try await rpc.respond(wire, review.kind == .question ? ["action": "cancel"] : ["outcome": ["outcome": "cancelled"]])
            }
            return
        }
        if frame["id"] != .null {
            let wire = try PeerID(frame["id"])
            guard let session = known[id], let turnID = active[id]?.turnID else { return try await rpc.unsupported(wire) }
            do {
                if let review = try requests.insert(frame, session: session, turnID: turnID, dialect: .acp) {
                    transcripts[id]?.barrier()
                    try feed.emit(.review(review))
                }
            } catch AdapterError.unsupported {
                if method == "elicitation/create" { try await rpc.respond(wire, ["action": "decline"]) }
                else { try await rpc.unsupported(wire) }
            }
            return
        }
        guard method == "session/update", known[id] != nil else { return }
        let update = params["update"]
        switch update["sessionUpdate"].text {
        case "config_option_update": config[id] = try update["configOptions"].objects()
        case "session_info_update":
            if let title = update["title"].string { known[id]?.title = title }
            try feed.emit(.refresh(sessionID: id))
        default:
            if let (part, append) = try transcripts[id]?.apply(update), loading[id] == nil {
                try feed.emit(.part(sessionID: id, part: part, append: append))
            }
        }
    }
}
