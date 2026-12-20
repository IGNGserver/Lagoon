import Foundation

/// Session/follow is the authoritative log. A complete session/list can report
/// inactivity, but never establishes a successful outcome.
actor DSHClient: HarnessClient {
    private let gateway: DSHGateway
    private let mux: DSHMux
    private var feed = AdapterEvents()
    private var known = [String: RemoteSession]()
    private var blank = Set<String>()
    private var archived = Set<String>()
    private var spaces = [String: Workspace]()
    private var childModes = [String: String]()
    private var active = [String: RunEvidence]()
    private var revision = 0
    private var catalogRequest = 0
    private var submitting = Set<String>()
    private var transcripts = [String: DSHTranscript]()
    private var follows = [String: String]()
    private var recent = [String]()
    private var eventClientID: String?
    private var reviewsByID = [String: DSHReview]()
    private var claims = [String: String]()
    private var deadlines = [String: ContinuousClock.Instant]()
    private var timers = [String: Task<Void, Never>]()
    private var answering = Set<String>()

    private init(gateway: DSHGateway, mux: DSHMux) {
        self.gateway = gateway
        self.mux = mux
    }

    static func connect(_ harness: DeviceHarness, lease: any SSHLease) async throws -> DSHClient {
        let gateway = try await DSHGateway.attach(harness, lease: lease)
        let mux = DSHMux(try await gateway.socket())
        let client = DSHClient(gateway: gateway, mux: mux)
        do {
            try await mux.start()
            try await client.openEvents()
            try await client.openControl()
            return client
        } catch {
            await client.close()
            throw error
        }
    }

    private func openEvents() async throws {
        let first = try await mux.open("$events", [:], id: UUID().uuidString, observer: { [weak self] frame in
            try await self?.receive(frame)
        }, ended: { [weak self] in await self?.disconnected() })
        guard first["type"] == "ready", eventClientID != nil else { throw AdapterError.malformed }
    }

    // A control delta may only contain one of inbox and userQuestions.
    // Treat it as an invalidation and re-read both projections before offering
    // a durable answer. Never combine fields from two different cuts.
    private func openControl() async throws {
        do {
            let initial = try await mux.open("session/control", [:], id: UUID().uuidString, observer: { [weak self] frame in
                try await self?.control(frame)
            }, ended: {})
            guard initial["type"] == "baseline" else { throw AdapterError.malformed }
        } catch DSHGateway.Failure.unavailable {
            // Older hosts rely on the catalog and per-session read.
        }
    }

    private func control(_ frame: JSON) throws {
        if frame["type"] == "baseline" {
            guard let entries = frame["value"]["projections"].object else { throw AdapterError.malformed }
            for (id, entry) in entries where !entry["values"]["userQuestions"]["active"].values.isEmpty {
                try feed.emit(.refresh(sessionID: id))
            }
        } else if frame["type"] == "projection" {
            let id = try frame["sessionId"].requireID()
            let changes = frame["changes"].array ?? [frame]
            if changes.contains(where: { $0["key"] == "userQuestions" || $0["key"] == "inbox" }) {
                try feed.emit(.refresh(sessionID: id))
            }
        }
    }

    private func disconnected() {
        feed.finish(ClientFailure.disconnected)
        eventClientID = nil
        timers.values.forEach { $0.cancel() }
        timers.removeAll()
        deadlines.removeAll()
        claims.removeAll()
        reviewsByID.removeAll()
        follows.removeAll()
        transcripts.removeAll()
    }

    func close() async {
        feed.finish()
        disconnected()
        await mux.close()
    }

    func capabilities() -> Set<HarnessFeature> {
        [.list, .create, .history, .send, .interrupt, .queue, .steer, .changes, .files, .references,
         .images, .textFiles, .models, .agents, .commands, .rename, .archive, .restore, .fork]
    }

    func events() throws -> AsyncThrowingStream<HarnessEvent, Error> { try feed.stream() }

    private func check(_ session: RemoteSession) throws {
        guard !feed.closed, known[session.id]?.directory == session.directory,
              known[session.id]?.parentID == session.parentID else { throw ClientFailure.stale }
    }

    private func updateArchives(_ value: JSON) throws {
        guard let ids = value.array else { throw AdapterError.malformed }
        archived = try Set(ids.map { try $0.requireID() })
        for id in known.keys { known[id]?.archived = archived.contains(id) }
    }

    func workspaces() async throws -> [Workspace] {
        let frame: JSON
        do { frame = try await mux.first("workspace/follow", [:]) }
        catch DSHGateway.Failure.arguments { frame = try await mux.first("workspace/follow", ["request": [:]]) }
        catch DSHGateway.Failure.unavailable { return try await AgentInput.catalog(self) }
        guard frame["type"] == "baseline" else { throw AdapterError.malformed }
        let value = frame["value"]
        var byPath = [String: Workspace]()
        for row in try value["items"].objects() {
            let path = try AgentInput.directory(row["path"].text)
            let id = try row["workspaceId"].requireID()
            byPath[path] = Workspace(id: id, directory: path, name: row["title"].string ?? AgentInput.workspace(path).name)
        }
        if value["archivedSessionIds"] != .null { try updateArchives(value["archivedSessionIds"]) }
        spaces = byPath
        return byPath.values.sorted { $0.directory < $1.directory }
    }

    private func parse(_ row: JSON) throws -> (RemoteSession, Bool, Bool) {
        let id = try row["sessionId"].requireID()
        guard let running = row["running"].bool else { throw AdapterError.malformed }
        let values = row["projections"]["values"]
        let directory = try AgentInput.directory(row["cwd"].text.isEmpty ? values["workingDirectory"].text : row["cwd"].text)
        let metadata = values["sessionListMetadata"]
        let untouched = (row["blank"].bool ?? metadata["blank"].bool ?? false)
            && !running && (metadata["lastPromptAt"].int ?? 0) == 0 && (known[id] == nil || blank.contains(id))
        let title = [values["title"].text, row["title"].text, known[id]?.title ?? "", id].first { !$0.isEmpty }
        let item = RemoteSession(id: id, title: title ?? id, directory: directory, workspaceID: spaces[directory]?.id,
            parentID: row["parentSessionId"].string.flatMap { $0.isEmpty ? nil : $0 },
            updated: row["updatedAt"].remoteDate ?? .distantPast, archived: archived.contains(id),
            turnID: running ? active[id]?.turnID : nil)
        return (item, running, untouched)
    }

    func sessions(cursor: String?) async throws -> SessionPage {
        guard cursor == nil else { throw ClientFailure.invalidInput }
        let before = revision
        catalogRequest += 1
        let request = catalogRequest
        let value = try await gateway.call("session/list", ["_request": [:]])
        guard before == revision, request == catalogRequest, !feed.closed else { throw ClientFailure.stale }
        let rows = try value["items"].objects()
        let items = try rows.map(parse)
        let ids = Set(items.map { $0.0.id })
        guard ids.count == items.count else { throw AdapterError.malformed }
        var visible = [RemoteSession]()
        var projected = [String: [DSHReview]]()
        for (row, (item, _, _)) in zip(rows, items) where row["projections"]["values"]["userQuestions"] != .null {
            projected[item.id] = try DSHReview.continued(row["projections"]["values"], session: item)
        }
        for (row, (item, running, untouched)) in zip(rows, items) {
            let id = item.id
            known[id] = item
            childModes[id] = row["projections"]["values"]["subagent"]["mode"].string
            if untouched { blank.insert(id) }
            else {
                blank.remove(id)
                visible.append(item)
            }
            if running {
                active[id] = active[id] ?? RunEvidence(sessionID: id, phase: .running)
            } else {
                active.removeValue(forKey: id)
            }
        }
        for id in known.keys.filter({ !ids.contains($0) }) { try removeSession(id) }
        for (key, frame) in early {
            if let session = known[frame["agentId"].text] {
                try waterfall(frame, session: session)
                early[key] = nil
            }
        }
        for (id, items) in projected { try reconcile(items, sessionID: id) }
        return SessionPage(sessions: visible.sorted { $0.updated > $1.updated })
    }

    private func removeSession(_ id: String) throws {
        revision += 1
        known[id] = nil
        blank.remove(id)
        active[id] = nil
        childModes[id] = nil
        transcripts[id] = nil
        recent.removeAll { $0 == id }
        if let stream = follows.removeValue(forKey: id) { Task { await mux.cancel(stream) } }
        for review in reviewsByID.values.filter({ $0.request.sessionID == id }) { try resolve(review) }
    }

    func session(_ id: String) async throws -> RemoteSession {
        if let value = known[id] { return value }
        _ = try await sessions(cursor: nil)
        guard let value = known[id] else { throw ClientFailure.unavailable }
        return value
    }

    func inventory(tracking: [String: String]) async throws -> RunInventory {
        _ = try await sessions(cursor: nil)
        let epoch = revision
        var settled = [RunEvidence]()
        for (id, turn) in tracking where active[id] == nil {
            guard let session = known[id] else { continue }
            if !turn.isEmpty {
                let result = try await outcome(session, turn: turn)
                guard epoch == revision else { throw ClientFailure.stale }
                if let result {
                    settled.append(result)
                    continue
                }
            }
            settled.append(RunEvidence(sessionID: id, phase: .idle, turnID: turn.isEmpty ? nil : turn))
        }
        return RunInventory(coverage: .complete, runs: Array(active.values) + settled)
    }

    private func address(_ session: RemoteSession) -> JSON {
        if let parent = session.parentID, parent != session.id {
            let mode = childModes[session.id] ?? "unknown"
            return ["kind": "subagent", "parentSessionId": .string(parent),
                    "childSessionId": .string(session.id), "mode": .string(mode)]
        }
        return ["kind": "session", "sessionId": .string(session.id)]
    }

    private func outcome(_ session: RemoteSession, turn: String) async throws -> RunEvidence? {
        // Recover the tracked turn through the same follow that any open
        // conversation uses. Never create a competing stream for a snapshot.
        _ = try await history(session, cursor: nil)
        guard let run = transcripts[session.id]?.latestRun, run.turnID == turn, run.phase.terminal else { return nil }
        return run
    }

    func history(_ session: RemoteSession, cursor: String?) async throws -> HistoryPage {
        try check(session)
        let id = session.id
        let window: JSON = ["minMessages": 50, "minTurns": 2]
        if let cursor {
            guard let before = Int64(cursor), before > 0, let through = transcripts[id]?.throughSequence,
                  let stream = follows[id] else { throw ClientFailure.stale }
            let request: JSON = ["address": address(session), "throughSeq": .int(through), "beforeSeq": .int(before),
                                 "maxMessages": 200, "turnWindow": window]
            let frame = try await gateway.call("session/page", ["request": request])
            guard follows[id] == stream else { throw ClientFailure.stale }
            return try DSHTranscript.older(frame, session: id, cut: through, before: before)
        }
        recent.removeAll { $0 == id }
        recent.append(id)
        if let log = transcripts[id] { return log.page }
        guard follows[id] == nil else { throw ClientFailure.stale }
        let stream = UUID().uuidString
        follows[id] = stream
        if recent.count > 8 {
            let old = recent.removeFirst()
            transcripts[old] = nil
            if let retired = follows.removeValue(forKey: old) { await mux.cancel(retired) }
        }
        let request: JSON = ["address": address(session), "assistantStream": true, "maxMessages": 500, "turnWindow": window]
        do {
            try await mux.open("session/follow", ["request": request], id: stream, observer: { [weak self] frame in
                try await self?.follow(frame, session: id, stream: stream)
            }, ended: { [weak self] in await self?.endFollow(id, stream: stream) })
            guard follows[id] == stream, let log = transcripts[id] else { throw ClientFailure.stale }
            return log.page
        } catch {
            endFollow(id, stream: stream)
            throw error
        }
    }

    private func endFollow(_ id: String, stream: String) {
        guard follows[id] == stream else { return }
        follows[id] = nil
        recent.removeAll { $0 == id }
        if transcripts.removeValue(forKey: id) != nil {
            try? feed.emit(.refresh(sessionID: id))
        }
    }

    private func follow(_ frame: JSON, session id: String, stream: String) throws {
        guard follows[id] == stream else { throw ClientFailure.stale }
        if transcripts[id] == nil {
            var log = DSHTranscript(sessionID: id)
            try log.snapshot(frame)
            transcripts[id] = log
            if let run = log.latestRun, run.phase.active, active[id] != nil {
                active[id] = run
                known[id]?.turnID = run.turnID
                try feed.emit(.run(run))
                try feed.emit(.refresh(sessionID: id))
            }
            return
        }
        for event in try transcripts[id]?.update(frame) ?? [] {
            if case .run(let run) = event {
                revision += 1
                active[id] = run.phase.active ? run : nil
                known[id]?.turnID = run.turnID
                if run.phase.terminal { try feed.emit(.refresh(sessionID: id)) }
            }
            try feed.emit(event)
        }
    }

    private func projections(_ session: RemoteSession) async throws -> JSON {
        try check(session)
        let result = try await gateway.call("session/projections", ["request": ["sessionId": .string(session.id)]])
        try check(session)
        return result["values"]
    }

    func inbox(_ session: RemoteSession) async throws -> [QueueItem] {
        let inbox = try await projections(session)["inbox"]
        guard inbox.object != nil else { throw ClientFailure.unsupported }
        var rows = [QueueItem]()
        for name in ["next-step", "next-turn"] where inbox[name] != .null {
            for item in try inbox[name].objects() where item["source"]["kind"] == "user" {
                let blocks = item["content"].values
                rows.append(QueueItem(id: try item["id"].requireID(), text: blocks.compactMap { $0["text"].string }.joined(),
                    delivery: name == "next-step" ? .steer : .queue, hasAttachments: blocks.contains { $0["type"] != "text" }))
            }
        }
        return rows
    }

    func reviews(_ session: RemoteSession) async throws -> [ReviewRequest] {
        try check(session)
        let epoch = revision
        do {
            let values = try await projections(session)
            guard epoch == revision else { throw ClientFailure.stale }
            if let projected = try DSHReview.continued(values, session: session) {
                try reconcile(projected, sessionID: session.id)
            }
        } catch DSHGateway.Failure.unavailable {
            // Older servers only support live events.
            try reconcile([], sessionID: session.id)
        }
        return reviewsByID.values.filter { $0.request.sessionID == session.id }.map(\.request)
    }

    private func reconcile(_ items: [DSHReview], sessionID: String) throws {
        let ids = Set(items.map { $0.request.id })
        for review in reviewsByID.values.filter({ $0.request.sessionID == sessionID && $0.eventID == nil }) {
            if !ids.contains(review.request.id) { try resolve(review) }
        }
        for item in items {
            if let old = reviewsByID[item.request.id] {
                if old.eventID != nil { continue }
                var current = item.request
                current.revision = old.request.revision
                if current == old.request { continue }
            }
            reviewsByID[item.request.id] = item
            try feed.emit(.review(item.request))
        }
    }

    private func resolve(_ review: DSHReview) throws {
        let id = review.request.id
        guard reviewsByID[id]?.request.revision == review.request.revision else { return }
        revision += 1
        reviewsByID[id] = nil
        deadlines[id] = nil
        timers.removeValue(forKey: id)?.cancel()
        if let stream = claims.removeValue(forKey: id) { Task { await mux.cancel(stream) } }
        try feed.emit(.resolved(sessionID: review.request.sessionID, requestID: id))
    }

    private func settle(_ review: DSHReview, outcome: JSON) async throws {
        let id = review.request.id
        guard !feed.closed, reviewsByID[id]?.request == review.request,
              review.eventID == nil || review.clientID == eventClientID,
              answering.insert(id).inserted else { throw ClientFailure.stale }
        defer { answering.remove(id) }
        do {
            try await review.deliver(outcome, through: gateway)
        } catch {
            // Losing a response cannot establish whether a grant was consumed.
            // Require a fresh $events owner before accepting another attempt.
            disconnected()
            throw ClientFailure.deliveryUnknown
        }
        try resolve(review)
    }

    func reply(_ request: ReviewRequest, answer: ReviewAnswer) async throws {
        guard let review = reviewsByID[request.id], !review.timed || deadlines[request.id].map({ $0 > .now }) == true else {
            throw ClientFailure.stale
        }
        try review.check(request)
        try await settle(review, outcome: review.result(for: answer))
    }

    func reviewPresentation(_ request: ReviewRequest, visible: Bool) async throws -> Date? {
        let id = request.id
        guard let review = reviewsByID[id], review.request == request else { throw ClientFailure.stale }
        guard review.eventID != nil else { return request.deadline }
        if !visible {
            try await settle(review, outcome: ["kind": "next"])
            return nil
        }
        guard review.timed, let call = review.callID else { return request.deadline }
        guard claims[id] == nil else { throw ClientFailure.stale }
        let stream = UUID().uuidString
        claims[id] = stream
        do {
            let frame = try await mux.open("userQuestions/attachWait", [
                "agentId": .string(request.sessionID), "callId": .string(call)
            ], id: stream, observer: { _ in }, ended: { [weak self] in
                await self?.release(review, stream: stream, expired: false)
            })
            guard claims[id] == stream, let ms = frame["remainingMs"].int, ms >= 0,
                  ms <= 9_007_199_254_740_991 else { throw ClientFailure.stale }
            deadlines[id] = ContinuousClock.now.advanced(by: .milliseconds(ms))
            timers[id] = Task { [weak self] in
                do { try await Task.sleep(for: .milliseconds(ms)) } catch { return }
                await self?.release(review, stream: stream, expired: true)
            }
            // Only this view needs wall time. Decisions use the monotonic deadline above.
            return Date().addingTimeInterval(Double(ms) / 1000)
        } catch {
            await release(review, stream: stream, expired: false)
            throw error
        }
    }

    private func release(_ review: DSHReview, stream: String, expired: Bool) async {
        guard claims[review.request.id] == stream else { return }
        let outcome: JSON = expired ? DSHReview.rejection("ASK_TIMED_OUT") : ["kind": "next"]
        try? await settle(review, outcome: outcome)
    }

    func create(directory: String, workspaceID: String?, title: String) async throws -> RemoteSession {
        let cwd = try AgentInput.directory(directory)
        if let workspaceID, workspaceID != cwd, spaces[cwd]?.id != workspaceID { throw ClientFailure.stale }
        let request: JSON = spaces[cwd].map { ["workspaceId": .string($0.id)] } ?? ["cwd": .string(cwd)]
        let value = try await gateway.call("session/create", ["request": request])
        let id = try value["sessionId"].requireID()
        revision += 1
        let row = RemoteSession(id: id, title: title.isEmpty ? "New session" : title,
                                directory: cwd, workspaceID: spaces[cwd]?.id)
        known[id] = row
        blank.insert(id)
        if !title.isEmpty { _ = try? await mutate(.rename(title), session: row) }
        return row
    }

    func options(_ session: RemoteSession) async throws -> ComposerOptions {
        try check(session)
        let model = try? await gateway.call("session/modelCatalog")
        let models = model?["groups"].values.flatMap { group in
            group["models"].values.compactMap { row -> ModelChoice? in
                guard let id = row["id"].string, let provider = group["id"].string else { return nil }
                return ModelChoice(id: id, name: row["name"].string ?? id, provider: provider)
            }
        } ?? []
        let roster = try? await gateway.call("agentPresets/list")
        let agents = roster?["presets"].values.filter { $0["broken"].text.isEmpty }.compactMap { $0["id"].string }
        let commands = try? await gateway.call("commands/list", ["agentId": .string(session.id)])
        return ComposerOptions(models: models, agents: agents ?? [], commands: commands?.values.compactMap { $0["name"].string } ?? [])
    }

    func send(_ prompt: Prompt, to session: RemoteSession) async throws -> Admission {
        try check(session)
        try AgentInput.validate(prompt, acceptsTextFiles: true)
        let id = session.id
        guard submitting.insert(id).inserted else { throw ClientFailure.stale }
        defer { submitting.remove(id) }
        if let command = prompt.command {
            guard prompt.attachments.isEmpty, prompt.references.isEmpty, prompt.agent == nil, prompt.model == nil,
                  prompt.delivery == .queue, active[id] == nil, !command.isEmpty, !command.contains(where: \.isWhitespace),
                  try await options(session).commands.contains(command) else { throw ClientFailure.unsupported }
            let line = "/" + command + (prompt.text.isEmpty ? "" : " " + prompt.text)
            let response = try await gateway.call("commands/execute", [
                "agentId": .string(id), "line": .string(line), "submittedAttachments": []
            ])
            guard response.object != nil, response["result"]["kind"] != "error" else { throw ClientFailure.unsupported }
            return Admission(turnID: nil, phase: .idle)
        }
        var content = [JSON]()
        var body = [prompt.text]
        for ref in prompt.references {
            _ = try AgentInput.fileReference(ref, directory: session.directory)
            body.append("@" + ref)
        }
        if !body.joined().isEmpty { content.append(["type": "text", "text": .string(body.joined(separator: "\n"))]) }
        for file in prompt.attachments {
            let data = JSON.string(file.data.base64EncodedString())
            if file.mime.hasPrefix("image/") {
                content.append(["type": "image", "mediaType": .string(file.mime), "data": data, "name": .string(file.name)])
            } else {
                let result = try await gateway.call("fileUploads/upload", [
                    "agentId": .string(id), "request": ["data": data, "name": .string(file.name)]
                ])
                content.append(["type": "file", "receiptId": .string(try result["receiptId"].requireID())])
            }
        }
        if let model = prompt.model {
            guard let provider = model.provider else { throw ClientFailure.invalidInput }
            let result = try await gateway.call("session/selectModel", [
                "request": ["sessionId": .string(id), "model": .string(model.id), "provider": .string(provider)]
            ])
            guard result["selected"]["model"].string == model.id, result["selected"]["provider"].string == provider
            else { throw ClientFailure.stale }
        }
        if let agent = prompt.agent {
            let value = try await gateway.call("agentPresets/select", ["agentId": .string(id), "agentPreset": .string(agent)])
            guard value.string == agent else { throw ClientFailure.stale }
        }
        try check(session)
        if prompt.delivery == .steer {
            guard let expected = prompt.expectedTurnID, active[id]?.turnID == expected else { throw ClientFailure.stale }
        }
        let request: JSON = ["requestId": .string(prompt.id), "sessionId": .string(id),
                             "mode": .string(prompt.delivery.rawValue), "content": .array(content)]
        do { _ = try await gateway.call("session/prompt", ["request": request]) }
        catch { throw ClientFailure.deliveryUnknown }
        blank.remove(id)
        revision += 1
        return Admission(turnID: active[id]?.turnID, phase: .queued)
    }

    func interrupt(_ session: RemoteSession, turnID: String?) async throws {
        try check(session)
        guard let run = active[session.id], run.turnID == turnID else { throw ClientFailure.stale }
        if let parent = session.parentID, parent != session.id {
            _ = try await gateway.call("subagents/interruptByParent", [
                "childSessionId": .string(session.id), "parentSessionId": .string(parent),
                "mode": .string(childModes[session.id] ?? "continuable")
            ])
        } else {
            _ = try await gateway.call("session/cancel", ["request": ["sessionId": .string(session.id)]])
        }
    }

    func changes(_ session: RemoteSession) async throws -> [FileChange] {
        guard let transcript = transcripts[session.id] else { throw ClientFailure.stale }
        return try await gateway.changes(sessionID: session.id, sequences: transcript.recentChanges)
    }

    func mutate(_ action: SessionMutation, session: RemoteSession) async throws -> RemoteSession? {
        try check(session)
        let id = JSON.string(session.id)
        switch action {
        case .rename(let title):
            _ = try await gateway.call("session/rename", ["request": ["sessionId": id, "title": .string(title)]])
            known[session.id]?.title = title
        case .archive(let archiving):
            let endpoint = archiving ? "workspace/archiveSession" : "workspace/unarchiveSession"
            let request: JSON = archiving ? ["sessionId": id, "stopActivity": true] : ["sessionId": id]
            let result = try await gateway.call(endpoint, ["request": request])
            try updateArchives(result["archivedSessionIds"])
        case .fork:
            let value = try await gateway.call("session/fork", ["request": ["sessionId": id]])
            let child = try value["sessionId"].requireID()
            guard child != session.id else { throw ClientFailure.deliveryUnknown }
            let result = RemoteSession(id: child, title: "\(session.title) copy", directory: session.directory)
            known[child] = result
            revision += 1
            return result
        default: throw ClientFailure.unsupported
        }
        revision += 1
        return known[session.id]
    }

    private var early = [String: JSON]()

    private func waterfall(_ frame: JSON, session: RemoteSession) throws {
        guard let owner = eventClientID, reviewsByID.count < 1024 else { throw AdapterError.overloaded }
        let review = try DSHReview.live(frame, owner: owner, session: session)
        if let old = reviewsByID[review.request.id] {
            if old.eventID == review.eventID { return }
            try resolve(old)
        }
        reviewsByID[review.request.id] = review
        try feed.emit(.review(review.request))
    }

    private func receive(_ frame: JSON) throws {
        switch frame["type"].text {
        case "ready":
            guard eventClientID == nil else { throw AdapterError.malformed }
            eventClientID = try frame["clientId"].requireID()
        case "emit":
            let args = frame["args"]
            guard let id = args[0].string, !id.isEmpty else { return }
            switch frame["event"] {
            case "api-session/status":
                guard let running = args[1].bool else { throw AdapterError.malformed }
                revision += 1
                if running {
                    blank.remove(id)
                    if active[id] == nil {
                        let run = RunEvidence(sessionID: id, phase: .running, started: true)
                        active[id] = run
                        try feed.emit(.run(run))
                    }
                } else if let last = active.removeValue(forKey: id) {
                    // Follow supplies the authoritative turn/end. Allow it to arrive
                    // even when the status channel wins the race to report idle.
                    if follows[id] == nil {
                        try feed.emit(.run(RunEvidence(sessionID: id, phase: .idle, turnID: last.turnID)))
                    }
                    try feed.emit(.refresh(sessionID: id))
                }
            case "api-session/removed":
                try removeSession(id)
                try feed.emit(.refresh(sessionID: nil))
            case "api-session/activity":
                if let value = args[1].remoteDate { known[id]?.updated = value }
            default: break
            }
        case "waterfall":
            guard frame["event"] == "approval/request" || frame["event"] == "user-questions/request" else { return }
            let id = try frame["agentId"].requireID()
            if let session = known[id] { try waterfall(frame, session: session) }
            else {
                guard early.count < 128 else { throw AdapterError.overloaded }
                early[try frame["eventId"].requireID()] = frame
                try feed.emit(.refresh(sessionID: nil))
            }
        case "cancel":
            let id = try frame["eventId"].requireID()
            early[id] = nil
            if let review = reviewsByID.values.first(where: { $0.eventID == id }) { try resolve(review) }
        default: break
        }
    }
}
