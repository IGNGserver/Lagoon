import Foundation

extension SessionStore {
    func create(_ route: DraftRoute, title: String) async throws -> SessionKey {
        guard let link = links[route.source], current(link), link.id == route.generation,
              let client = link.client, link.features.contains(.create), route.directory.hasPrefix("/"),
              !library.uncertainCreation.contains(route.source), creating.insert(route.source).inserted
        else { throw ClientFailure.stale }
        defer { creating.remove(route.source) }
        library.uncertainCreation.insert(route.source)
        guard persist() else { throw ClientFailure.unavailable }
        let session: RemoteSession
        do { session = try await client.create(directory: route.directory, workspaceID: route.workspace, title: title) }
        catch {
            if current(link), Self.rejected(error) {
                library.uncertainCreation.remove(route.source)
                persist()
                throw error
            }
            throw ClientFailure.deliveryUnknown
        }
        guard current(link) else { throw ClientFailure.deliveryUnknown }
        let key = SessionKey(harnessID: route.source, sessionID: session.id)
        library.sessions[key] = session
        library.uncertainCreation.remove(route.source)
        persist()
        return key
    }

    private static func rejected(_ error: Error) -> Bool {
        switch error as? ClientFailure {
        case .invalidInput, .unsupported, .unauthorized, .tooLarge, .rejected: true
        default: false
        }
    }

    private func begin(_ key: SessionKey, generation: UUID) throws -> (Connection, any HarnessClient, RemoteSession) {
        guard let link = connection(key), generation == link.id, let client = link.client,
              let session = library.sessions[key], writes.insert(key).inserted else { throw ClientFailure.stale }
        return (link, client, session)
    }

    /// Save the exact draft and reserve the target before suspending. A crash
    /// between admission and acknowledgment must never resubmit the input.
    func send(_ key: SessionKey, generation: UUID, scene: UUID) async throws {
        guard editors[key] == scene, viewing[scene] == key, var draft = drafts[key], !draft.isEmpty,
              !library.uncertain.contains(key) else { throw ClientFailure.stale }
        let (link, client, session) = try begin(key, generation: generation)
        defer { writes.remove(key) }
        if draft.delivery == .steer {
            guard link.features.contains(.steer), library.ledger.runs[key]?.display.active == true else { throw ClientFailure.stale }
            draft.expectedTurnID = library.ledger.runs[key]?.turnID
        }
        try InputPolicy.validate(draft.attachments)
        flush(key)
        guard !dirty.contains(key) else { throw ClientFailure.unavailable }
        let revision = revisions[key, default: 0]
        library.uncertain.insert(key)
        guard persist() else { throw ClientFailure.unavailable }
        do {
            let result = try await client.send(draft, to: session)
            guard current(link), result.phase != .unknown else { throw ClientFailure.deliveryUnknown }
            if revisions[key, default: 0] == revision {
                let evidence = RunEvidence(sessionID: key.sessionID, phase: result.phase, turnID: result.turnID,
                                           started: result.phase.active)
                receive(.run(evidence), link)
            }
            try io.saveDraft(nil, key: key)
            drafts[key] = Prompt.draft()
            library.uncertain.remove(key)
            persist()
            schedule(key)
        } catch {
            if current(link), Self.rejected(error) {
                library.uncertain.remove(key)
                persist()
                throw error
            }
            if current(link) { schedule(key) }
            throw ClientFailure.deliveryUnknown
        }
    }

    func acknowledgeUncertain(_ key: SessionKey) {
        guard !writes.contains(key), var draft = drafts[key] else { return }
        draft.id = Prompt.draft().id
        drafts[key] = draft
        dirty.insert(key)
        flush(key)
        library.uncertain.remove(key)
        persist()
    }

    func stop(_ key: SessionKey, generation: UUID, runID: UUID) async throws {
        guard let record = library.ledger.runs[key], record.id == runID, record.display.active,
              !record.stopping else { throw ClientFailure.stale }
        let (link, client, session) = try begin(key, generation: generation)
        defer { writes.remove(key) }
        try await client.interrupt(session, turnID: record.turnID)
        guard current(link), library.ledger.runs[key]?.id == runID else { return }
        receive(.run(RunEvidence(sessionID: session.id, phase: .stopping, turnID: record.turnID)), link)
        schedule(key)
    }

    func present(_ selection: ReviewSelection, scene: UUID) async throws -> Date? {
        let key = selection.key
        guard let link = connection(key.session), link.id == selection.generation, let client = link.client,
              reviews[key] == selection, activeReviewers[key] == nil || activeReviewers[key] == scene else {
            throw ClientFailure.stale
        }
        activeReviewers[key] = scene
        do {
            let deadline = try await client.reviewPresentation(selection.request, visible: true)
            guard current(link), reviews[key] == selection, activeReviewers[key] == scene else { throw ClientFailure.stale }
            return deadline
        } catch {
            if activeReviewers[key] == scene { activeReviewers[key] = nil }
            throw error
        }
    }

    func dismiss(_ selection: ReviewSelection, scene: UUID) {
        let key = selection.key
        guard activeReviewers[key] == scene, let link = connection(key.session),
              link.id == selection.generation, let client = link.client else { return }
        activeReviewers[key] = nil
        Task { _ = try? await client.reviewPresentation(selection.request, visible: false) }
    }

    func reply(_ selection: ReviewSelection, answer: ReviewAnswer, scene: UUID) async throws {
        let key = selection.key
        let (link, client, session) = try begin(key.session, generation: selection.generation)
        defer { writes.remove(key.session) }
        guard activeReviewers[key] == scene, reviews[key] == selection else { throw ClientFailure.stale }
        try selection.request.validate(answer)
        let requests = try await client.reviews(session)
        guard current(link), activeReviewers[key] == scene, reviews[key] == selection,
              requests.contains(selection.request) else {
            schedule(key.session)
            throw ClientFailure.stale
        }
        do { try await client.reply(selection.request, answer: answer) }
        catch {
            if current(link) {
                activeReviewers[key] = nil
                reviews.removeValue(forKey: key)
                schedule(key.session)
            }
            throw error
        }
        guard current(link) else { return }
        if reviews[key] == selection { resolve(key) }
        schedule(key.session)
    }

    func mutate(_ action: SessionMutation, key: SessionKey, generation: UUID) async throws -> SessionKey? {
        let (link, client, session) = try begin(key, generation: generation)
        defer { writes.remove(key) }
        let result = try await client.mutate(action, session: session)
        guard current(link) else { throw ClientFailure.stale }
        if let result {
            let target = SessionKey(harnessID: key.harnessID, sessionID: result.id)
            library.sessions[target] = result
            persist()
            return target
        }
        schedule(key)
        return nil
    }

    func updateQueue(_ item: QueueItem, key: SessionKey, generation: UUID, steer: Bool) async throws {
        let (link, client, session) = try begin(key, generation: generation)
        defer { writes.remove(key) }
        guard let native = client as? OpenCodeClient else { throw ClientFailure.unsupported }
        defer { if current(link) { schedule(key) } }
        try await native.updateQueue(item, session: session, steer: steer)
    }

    /// Only pre-authorized, already running Native services are eligible.
    /// This path never prompts, starts a service, subscribes or acquires a review.
    func backgroundRefresh() async -> Bool {
        guard !locked, library.graph.refreshEnabled, activeWindows.isEmpty else { return false }
        let candidates = library.ledger.runs.filter { $0.value.witnessed || !$0.value.requests.isEmpty || $0.value.pendingInput }
        var checked = false
        for id in Set(candidates.keys.map(\.harnessID)) where library.reconnect.contains(id) {
            guard !Task.isCancelled, activeWindows.isEmpty, !locked else { return false }
            guard let (device, h) = library.graph.route(id), device.pin != nil, h.protocolKind == .native,
                  device.method != .interactive, links[id] == nil else { continue }
            let link = Connection(h)
            do {
                let auth = try io.secret(device.credentialID).authentication(device.method)
                let channel = try await lease(device, auth, nil)
                link.lease = channel
                try Task.checkCancellation()
                let client = try await attach(h, channel)
                link.client = client
                guard !Task.isCancelled, !locked, activeWindows.isEmpty, library.graph.route(id)?.0 == device, links[id] == nil
                else { link.close(); return false }
                link.backgroundOnly = true
                links[id] = link
                await reconcile(link)
                checked = checked || (current(link) && errors[id] == nil)
                if current(link) { detach(id) }
            } catch { link.close() }
        }
        return checked && !Task.isCancelled
    }
}
