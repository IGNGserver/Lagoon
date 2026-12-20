import Foundation

/// A dedicated app-server. Listing and reading threads must never resume them.
actor CodexClient: HarnessClient {
    private struct Turn: Hashable {
        let session: String
        let id: String
    }

    private let rpc: StdioRPC
    private var feed = AdapterEvents()
    private var known: [String: RemoteSession] = [:]
    private var loaded: Set<String> = []
    private var sending: Set<String> = []
    private var active: [String: RunEvidence] = [:]
    private var finished: [Turn: RunPhase] = [:]
    private var seenOrder: [Turn] = []
    private var revisions: [String: Int] = [:]
    private var requests = RPCReviews()

    private init(_ stream: any SSHStream) {
        rpc = StdioRPC(pipe: stream, acp: false)
    }

    static func connect(_ stream: any SSHStream) async throws -> CodexClient {
        let client = CodexClient(stream)
        do {
            try await client.initialize()
            return client
        } catch {
            await client.close()
            throw error
        }
    }

    private func initialize() async throws {
        try await rpc.start(events: { [weak self] frame in
            try await self?.receive(frame)
        }, disconnected: { [weak self] in await self?.disconnect() })
        _ = try await rpc.call("initialize", ["clientInfo": ["name": "lagoon", "title": "Lagoon", "version": "1"]])
        try await rpc.notify("initialized", [:])
        let account = try await rpc.call("account/read", ["refreshToken": false])
        guard let required = account["requiresOpenaiAuth"].bool else { throw AdapterError.malformed }
        guard !required || account["account"].object != nil else { throw ClientFailure.unauthorized }
    }

    private func disconnect() {
        feed.finish(ClientFailure.disconnected)
        loaded.removeAll()
        active.removeAll()
        requests = RPCReviews()
    }

    func close() async {
        feed.finish()
        await rpc.close()
    }

    func capabilities() -> Set<HarnessFeature> {
        [.list, .create, .history, .send, .interrupt, .steer, .files, .images, .models, .rename, .archive, .restore, .fork]
    }

    func events() throws -> AsyncThrowingStream<HarnessEvent, Error> { try feed.stream() }
    func workspaces() async throws -> [Workspace] { try await AgentInput.catalog(self) }

    private func remember(_ thread: JSON, archived: Bool? = nil, since revision: Int? = nil) throws -> RemoteSession {
        let id = try thread["id"].requireID()
        let path = try AgentInput.directory(thread["cwd"].text)
        let status = thread["status"]
        if status["type"] == "active", active[id] == nil, revisions[id] == revision {
            let turn = status["turnId"].string
            if turn == nil || finished[Turn(session: id, id: turn ?? "")] == nil {
                active[id] = RunEvidence(sessionID: id, phase: .running, turnID: turn)
                revisions[id, default: 0] += 1
            }
        }
        let title = [thread["name"].text, thread["preview"].text, id].first { !$0.isEmpty } ?? id
        let session = RemoteSession(id: id, title: title, directory: path, workspaceID: path,
            updated: thread["updatedAt"].remoteDate ?? known[id]?.updated ?? .distantPast,
            archived: archived ?? thread["archived"].bool ?? known[id]?.archived ?? false,
            turnID: active[id]?.turnID)
        known[id] = session
        return session
    }

    func sessions(cursor: String?) async throws -> SessionPage {
        guard cursor == nil || cursor?.hasPrefix("active:") == true || cursor?.hasPrefix("archived:") == true
        else { throw ClientFailure.invalidInput }
        let archived = cursor?.hasPrefix("archived:") == true
        let prefix = archived ? "archived:" : "active:"
        var params: [String: JSON] = ["limit": 100, "archived": .bool(archived),
            "sourceKinds": ["cli", "vscode", "exec", "appServer"]]
        if let value = cursor?.dropFirst(prefix.count), !value.isEmpty { params["cursor"] = .string(String(value)) }
        let before = revisions
        let response = try await rpc.call("thread/list", .object(params))
        let sessions = try response["data"].objects().map {
            try remember($0, archived: archived, since: before[$0["id"].text])
        }
        let next = try response["nextCursor"].nextCursor().map { prefix + $0 } ?? (archived ? nil : "archived:")
        return SessionPage(sessions: sessions, cursor: next)
    }

    func session(_ id: String) async throws -> RemoteSession {
        let revision = revisions[id]
        let response = try await rpc.call("thread/read", ["threadId": .string(id), "includeTurns": false])
        guard response["thread"]["id"].string == id else { throw AdapterError.malformed }
        return try remember(response["thread"], since: revision)
    }

    func create(directory: String, workspaceID: String?, title: String) async throws -> RemoteSession {
        let path = try AgentInput.directory(directory)
        let result = try await rpc.call("thread/start", ["cwd": .string(path)])
        var session = try remember(result["thread"])
        loaded.insert(session.id)
        // The thread has already been created. A failed optional rename must
        // never cause the caller to retry creation.
        if !title.isEmpty, let renamed = try? await mutate(.rename(title), session: session) { session = renamed }
        return session
    }

    private func check(_ session: RemoteSession) throws {
        guard !feed.closed, known[session.id]?.directory == session.directory else { throw ClientFailure.stale }
    }

    func mutate(_ action: SessionMutation, session: RemoteSession) async throws -> RemoteSession? {
        try check(session)
        var result = session
        let id = JSON.string(session.id)
        switch action {
        case .rename(let name):
            guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw ClientFailure.invalidInput }
            _ = try await rpc.call("thread/name/set", ["threadId": id, "name": .string(name)])
            result.title = name
        case .archive(let archived):
            _ = try await rpc.call(archived ? "thread/archive" : "thread/unarchive", ["threadId": id])
            result.archived = archived
        case .fork:
            let response = try await rpc.call("thread/fork", ["threadId": id])
            result = try remember(response["thread"])
            loaded.insert(result.id)
        default: throw ClientFailure.unsupported
        }
        known[result.id] = result
        return result
    }

    private static func phase(_ status: JSON) -> RunPhase {
        switch status.text {
        case "completed": .completed
        case "interrupted": .stopped
        case "failed": .failed
        case "inProgress": .running
        default: .unknown
        }
    }

    private func turns(_ id: String, cursor: String?, metadata: Bool) async throws -> ([JSON], String?) {
        var args: [String: JSON] = ["threadId": .string(id), "limit": metadata ? 20 : 50,
            "sortDirection": "desc", "itemsView": metadata ? "notLoaded" : "full"]
        if let cursor { args["cursor"] = .string(cursor) }
        do {
            let page = try await rpc.call("thread/turns/list", .object(args))
            return try (page["data"].objects(), page["nextCursor"].nextCursor())
        } catch AdapterError.rpc(-32601) where cursor == nil {
            let response = try await rpc.call("thread/read", ["threadId": .string(id), "includeTurns": true])
            let thread = response["thread"]
            guard thread["id"].text == id else { throw AdapterError.malformed }
            return (try thread["turns"].objects().reversed(), nil)
        }
    }

    func inventory(tracking: [String: String]) async throws -> RunInventory {
        var settled: [RunEvidence] = []
        // Never settle a tracked turn from another completed turn or from an idle listing.
        for (id, turn) in tracking where !turn.isEmpty {
            let before = revisions[id]
            let recent: [JSON]
            do { recent = try await turns(id, cursor: nil, metadata: true).0 }
            catch AdapterError.rpc(404) { continue }
            guard revisions[id] == before, active[id]?.turnID == nil || active[id]?.turnID == turn else { continue }
            if let head = recent.first, head["status"] == "inProgress" {
                let current = try head["id"].requireID()
                if finished[Turn(session: id, id: current)] == nil {
                    active[id] = RunEvidence(sessionID: id, phase: .running, turnID: current)
                    revisions[id, default: 0] += 1
                }
                continue
            }
            guard let match = recent.first(where: { $0["id"].string == turn }) else { continue }
            let phase = Self.phase(match["status"])
            guard phase.terminal else { continue }
            if let result = try finish(id: id, turn: turn, phase: phase) { settled.append(result) }
        }
        guard !feed.closed else { throw ClientFailure.disconnected }
        return RunInventory(coverage: .observed, runs: Array(active.values) + settled)
    }

    func history(_ session: RemoteSession, cursor: String?) async throws -> HistoryPage {
        try check(session)
        let id = session.id
        let before = revisions[id]
        let (rows, next) = try await turns(id, cursor: cursor, metadata: false)
        if cursor == nil, before == revisions[id], let head = rows.first, head["status"] == "inProgress" {
            let turn = try head["id"].requireID()
            if finished[Turn(session: id, id: turn)] == nil, active[id]?.turnID == nil {
                active[id] = RunEvidence(sessionID: id, phase: .running, turnID: turn)
                revisions[id, default: 0] += 1
            }
        }
        var parts = [TimelinePart]()
        for turn in rows.reversed() {
            let tid = try turn["id"].requireID()
            for item in try turn["items"].objects() {
                parts += try Self.parts(item, turn: tid, time: turn["createdAt"].remoteDate)
            }
        }
        return HistoryPage(parts: parts, cursor: next)
    }

    private static func partID(_ turn: String, _ item: String) -> String { "\(turn.utf8.count):\(turn):\(item)" }

    private static func parts(_ item: JSON, turn: String, time: Date?) throws -> [TimelinePart] {
        let message = try item["id"].requireID()
        let id = partID(turn, message)
        func part(_ kind: TimelinePart.Kind, _ text: String) -> TimelinePart {
            TimelinePart(id: id, messageID: message, kind: kind, text: text, time: time)
        }
        switch item["type"].text {
        case "userMessage":
            return try item["content"].objects().enumerated().map { index, content in
                let text = content["type"] == "text"
                return TimelinePart(id: "\(id):\(index)", messageID: message, kind: text ? .user : .file,
                    text: text ? content["text"].text : content["type"].text, time: time)
            }
        case "agentMessage": return [part(.assistant, item["text"].text)]
        case "reasoning":
            return [part(.reasoning, item["summary"].values.compactMap(\.string).joined(separator: "\n"))]
        case "subAgentActivity":
            var child = part(.notice, item["kind"].text)
            child.childID = item["agentThreadId"].string
            return [child]
        case "commandExecution", "fileChange", "mcpToolCall", "collabAgentToolCall", "webSearch":
            let output = item["aggregatedOutput"].string ?? (item["result"] != .null ? item["result"].display : item["changes"].display)
            var tool = part(.tool, output)
            tool.title = item["command"].string ?? item["type"].text
            tool.input = item["arguments"].display
            tool.status = item["status"].text
            return [tool]
        default: return []
        }
    }

    func options(_ session: RemoteSession) async throws -> ComposerOptions {
        try check(session)
        var models = [ModelChoice]()
        var seen = Set<String>()
        var cursor: String?
        repeat {
            var params: [String: JSON] = ["limit": 100]
            if let cursor { params["cursor"] = .string(cursor) }
            let result = try await rpc.call("model/list", .object(params))
            for row in try result["data"].objects() {
                let id = try (row["model"].string != nil ? row["model"] : row["id"]).requireID()
                models.append(ModelChoice(id: id, name: row["displayName"].string ?? id, provider: "codex"))
            }
            cursor = try result["nextCursor"].nextCursor()
            if let cursor, !seen.insert(cursor).inserted || seen.count > 100 { throw AdapterError.malformed }
        } while cursor != nil
        return ComposerOptions(models: models)
    }

    func send(_ prompt: Prompt, to session: RemoteSession) async throws -> Admission {
        try check(session)
        try AgentInput.validate(prompt)
        guard prompt.references.isEmpty, prompt.command == nil, prompt.agent == nil else { throw ClientFailure.unsupported }
        let id = session.id
        guard sending.insert(id).inserted else { throw ClientFailure.stale }
        defer { sending.remove(id) }
        var input = [JSON]()
        if !prompt.text.isEmpty { input.append(["type": "text", "text": .string(prompt.text)]) }
        for file in prompt.attachments {
            input.append(["type": "image", "url": .string("data:\(file.mime);base64,\(file.data.base64EncodedString())")])
        }
        var params: [String: JSON] = ["threadId": .string(id), "input": .array(input)]
        if prompt.delivery == .steer {
            guard let turn = active[id]?.turnID, prompt.expectedTurnID == turn, prompt.model == nil else { throw ClientFailure.stale }
            params["expectedTurnId"] = .string(turn)
            _ = try await admit("turn/steer", params)
            return Admission(turnID: turn, phase: finished[Turn(session: id, id: turn)] ?? .running)
        }
        guard active[id] == nil, prompt.expectedTurnID == nil else { throw ClientFailure.stale }
        if !loaded.contains(id) {
            let response = try await rpc.call("thread/resume", ["threadId": .string(id)])
            guard response["thread"]["id"].text == id, response["thread"]["cwd"].text == session.directory else {
                throw ClientFailure.stale
            }
            loaded.insert(id)
            guard response["thread"]["status"]["type"] != "active" else { throw ClientFailure.stale }
        }
        try Task.checkCancellation()
        try check(session)
        guard active[id] == nil else { throw ClientFailure.stale }
        params["clientUserMessageId"] = .string(prompt.id)
        if let model = prompt.model {
            guard model.provider == "codex" else { throw ClientFailure.invalidInput }
            params["model"] = .string(model.id)
            if let effort = model.variant { params["effort"] = .string(effort) }
        }
        let response = try await admit("turn/start", params)
        guard let turn = try? response["turn"]["id"].requireID() else { throw ClientFailure.deliveryUnknown }
        let key = Turn(session: id, id: turn)
        if let phase = finished[key] { return Admission(turnID: turn, phase: phase) }
        guard active[id]?.turnID == nil || active[id]?.turnID == turn else { throw ClientFailure.deliveryUnknown }
        if active[id]?.turnID == nil { try start(id: id, turn: turn) }
        return Admission(turnID: turn, phase: .running)
    }

    private func admit(_ method: String, _ params: [String: JSON]) async throws -> JSON {
        do { return try await rpc.call(method, .object(params)) }
        catch AdapterError.rpc(let code) where [-32601, -32602].contains(code) { throw ClientFailure.rejected(Int(code)) }
        catch { throw ClientFailure.deliveryUnknown }
    }

    func interrupt(_ session: RemoteSession, turnID: String?) async throws {
        try check(session)
        guard let turnID, active[session.id]?.turnID == turnID else { throw ClientFailure.stale }
        _ = try await rpc.call("turn/interrupt", ["threadId": .string(session.id), "turnId": .string(turnID)])
    }

    func reviews(_ session: RemoteSession) throws -> [ReviewRequest] {
        try check(session)
        return requests.list(session)
    }

    func reply(_ request: ReviewRequest, answer: ReviewAnswer) async throws {
        guard !feed.closed, known[request.sessionID]?.directory == request.directory,
              active[request.sessionID]?.turnID == request.turnID else { throw ClientFailure.stale }
        let (id, result) = try requests.consume(request, answer: answer)
        try await rpc.respond(id, result)
        try feed.emit(.resolved(sessionID: request.sessionID, requestID: request.id))
    }

    private func start(id: String, turn: String) throws {
        guard finished[Turn(session: id, id: turn)] == nil, active[id]?.turnID != turn else { return }
        let run = RunEvidence(sessionID: id, phase: .running, turnID: turn, eventID: "\(turn):start", started: true)
        active[id] = run
        revisions[id, default: 0] += 1
        try feed.emit(.run(run))
    }

    private func finish(id: String, turn: String, phase: RunPhase) throws -> RunEvidence? {
        let key = Turn(session: id, id: turn)
        guard finished[key] == nil else { return nil }
        finished[key] = phase
        seenOrder.append(key)
        if seenOrder.count > 512 { finished.removeValue(forKey: seenOrder.removeFirst()) }
        for (_, request) in requests.expire(sessionID: id, turn: turn) {
            try feed.emit(.resolved(sessionID: id, requestID: request.id))
        }
        guard active[id]?.turnID == nil || active[id]?.turnID == turn else { return nil }
        revisions[id, default: 0] += 1
        active.removeValue(forKey: id)
        return RunEvidence(sessionID: id, phase: phase, turnID: turn, eventID: "\(turn):end")
    }

    private func receive(_ frame: JSON) async throws {
        let params = frame["params"]
        let id = params["threadId"].string ?? params["thread"]["id"].text
        let turn = params["turnId"].string ?? params["turn"]["id"].text
        let method = frame["method"].text
        if frame["id"] != .null {
            let wire = try PeerID(frame["id"])
            guard let session = known[id], let live = active[id]?.turnID, turn == live || turn.isEmpty else {
                return try await rpc.unsupported(wire)
            }
            do {
                if let review = try requests.insert(frame, session: session, turnID: live, dialect: .codex) {
                    try feed.emit(.review(review))
                }
            } catch AdapterError.unsupported {
                try await rpc.unsupported(wire)
                try feed.emit(.part(sessionID: id, part: TimelinePart(id: UUID().uuidString, messageID: live,
                    kind: .notice, text: "This request requires the host."), append: false))
            }
            return
        }
        if method == "serverRequest/resolved", let request = requests.remove(try PeerID(params["requestId"])) {
            try feed.emit(.resolved(sessionID: request.sessionID, requestID: request.id))
            return
        }
        guard !id.isEmpty else { return }
        switch method {
        case "turn/started" where !turn.isEmpty:
            try start(id: id, turn: turn)
        case "turn/completed" where !turn.isEmpty:
            let phase = Self.phase(params["turn"]["status"])
            if let result = try finish(id: id, turn: turn, phase: phase.terminal ? phase : .unknown) {
                try feed.emit(.run(result))
            }
            try feed.emit(.refresh(sessionID: id))
        case "thread/status/changed":
            if params["status"]["type"] == "active", active[id] == nil {
                active[id] = RunEvidence(sessionID: id, phase: .running, turnID: nil)
                revisions[id, default: 0] += 1
            }
            if params["status"]["type"] == "idle", active[id]?.turnID == nil {
                active.removeValue(forKey: id)
                revisions[id, default: 0] += 1
                try feed.emit(.run(RunEvidence(sessionID: id, phase: .idle)))
            }
        case "thread/closed", "thread/deleted", "thread/archived", "thread/unarchived":
            loaded.remove(id)
            if method == "thread/deleted" { known.removeValue(forKey: id) }
            try feed.emit(.refresh(sessionID: nil))
        case "item/started", "item/completed":
            guard !turn.isEmpty, finished[Turn(session: id, id: turn)] == nil else { break }
            for part in try Self.parts(params["item"], turn: turn, time: Date()) {
                try feed.emit(.part(sessionID: id, part: part, append: false))
            }
        case "item/agentMessage/delta", "item/reasoning/summaryTextDelta":
            guard active[id]?.turnID == turn else { break }
            let item = try params["itemId"].requireID()
            let part = TimelinePart(id: Self.partID(turn, item), messageID: item,
                kind: method == "item/agentMessage/delta" ? .assistant : .reasoning, text: params["delta"].text)
            try feed.emit(.part(sessionID: id, part: part, append: true))
        default: break
        }
    }
}
