import Foundation

extension SessionStore {
    func connect(_ id: String, challenge: SSHChallenge? = nil, automatic: Bool = false) async throws {
        guard !locked, !suspended, let (device, h) = library.graph.route(id), device.pin != nil,
              !automatic || (h.protocolKind == .native && device.method != .interactive),
              links[id] == nil else { throw ClientFailure.stale }
        if !automatic { retry.removeValue(forKey: id)?.cancel() }
        let link = Connection(h)
        links[id] = link
        errors[id] = nil
        do {
            let auth = try io.secret(device.credentialID).authentication(device.method)
            let acquiring = Task { [lease] in try await lease(device, auth, challenge) }
            link.acquiring = acquiring
            let channel = try await withTaskCancellationHandler {
                try await acquiring.value
            } onCancel: { acquiring.cancel() }
            link.acquiring = nil
            guard current(link) else { await channel.close(); throw ClientFailure.stale }
            link.lease = channel
            let client = try await attach(h, channel)
            guard current(link) else { await client.close(); throw ClientFailure.stale }
            link.client = client
            // Subscribe before reading the baseline. Overflow aborts this generation.
            let stream = try await client.events()
            link.features = await client.capabilities()
            if let native = client as? OpenCodeClient { link.canEditQueue = await native.canUpdateQueue() }
            guard current(link) else { throw ClientFailure.stale }
            try await catalog(link)
            guard current(link) else { throw ClientFailure.stale }
            link.ready = true
            if h.protocolKind == .native && device.method != .interactive { library.reconnect.insert(id) }
            persist()
            link.reader = Task { [weak self, weak link] in
                do {
                    for try await event in stream {
                        guard let self, let link, self.current(link), !Task.isCancelled else { return }
                        self.receive(event, link)
                    }
                    throw ClientFailure.disconnected
                } catch {
                    guard let self, let link, self.current(link) else { return }
                    self.lost(link, error)
                }
            }
            link.syncTask = Task { [weak self, weak link] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(45)) } catch { return }
                    guard let self, let link, self.current(link) else { return }
                    await self.reconcile(link)
                }
            }
            let visible = Set(viewing.values).union(reviews.keys.map(\.session))
            for key in visible where key.harnessID == id { schedule(key) }
        } catch {
            if current(link) {
                errors[id] = Self.message(error)
                detach(id, keepRetry: automatic)
                if !Self.transient(error) { library.reconnect.remove(id) }
                persist()
            }
            throw error
        }
    }

    private func lost(_ link: Connection, _ error: Error) {
        let id = link.harness.id
        errors[id] = Self.message(error)
        detach(id)
        persist()
        guard library.reconnect.contains(id), !suspended, Self.transient(error) else { return }
        reconnect(id, immediately: false)
    }

    private func reconnect(_ id: String, immediately: Bool) {
        guard retry[id] == nil else { return }
        retry[id] = Task {
            defer { if !Task.isCancelled { retry[id] = nil } }
            let backoff = [1, 3, 8, 20, 45]
            for delay in immediately ? [0] + backoff : backoff {
                do {
                    if delay > 0 {
                        try await Task.sleep(for: .milliseconds(delay * 1000 + Int.random(in: 0..<500)))
                    }
                    guard !Task.isCancelled, library.reconnect.contains(id) else { return }
                    try await connect(id, automatic: true)
                    return
                } catch { if Task.isCancelled || !Self.transient(error) { return } }
            }
        }
    }

    private static func transient(_ error: Error) -> Bool {
        if let ssh = error as? SSHTransportError {
            return [.closed, .unavailable, .timedOut, .busy, .tooLarge].contains(ssh)
        }
        return (error as? ClientFailure) == .disconnected || (error as? ClientFailure) == .tooLarge
    }

    func disconnect(_ id: String) {
        library.reconnect.remove(id)
        detach(id)
        persist()
    }

    func detach(_ id: String, erase: Bool = false, keepRetry: Bool = false) {
        if !keepRetry { retry.removeValue(forKey: id)?.cancel() }
        links.removeValue(forKey: id)?.close()
        library.ledger.invalidate(id)
        reviews = reviews.filter { $0.key.session.harnessID != id }
        activeReviewers = activeReviewers.filter { $0.key.session.harnessID != id }
        queues = queues.filter { $0.key.harnessID != id }
        for key in refreshTasks.keys where key.harnessID == id { refreshTasks.removeValue(forKey: key)?.cancel() }
        if erase {
            for key in writeTasks.keys where key.harnessID == id { writeTasks.removeValue(forKey: key)?.cancel() }
            for key in drafts.keys where key.harnessID == id {
                drafts[key] = nil
                dirty.remove(key)
                editors[key] = nil
            }
            timelines = timelines.filter { $0.key.harnessID != id }
            errors[id] = nil
        }
    }

    func suspend() {
        suspended = true
        for key in dirty { flush(key) }
        for id in Set(links.keys).union(retry.keys) { detach(id) }
        persist()
    }

    func resume() {
        for (id, link) in links where link.backgroundOnly { detach(id) }
        suspended = false
        if locked { load() }
        guard !locked else { return }
        for id in library.reconnect where links[id] == nil {
            reconnect(id, immediately: true)
        }
    }

    func catalog(_ link: Connection, next: Bool = false) async throws {
        guard let client = link.client, current(link) else { throw ClientFailure.disconnected }
        let id = link.harness.id
        if next && link.cursor == nil { return }
        let page = try await client.sessions(cursor: next ? link.cursor : nil)
        guard current(link) else { throw ClientFailure.stale }
        for session in page.sessions { library.sessions[SessionKey(harnessID: id, sessionID: session.id)] = session }
        link.cursor = page.cursor
        if !next {
            do { link.workspaces = try await client.workspaces() }
            catch { link.partial = true }
            guard current(link) else { throw ClientFailure.stale }
            await reconcile(link)
        }
        if current(link) { persist() }
    }

    func reconcile(_ link: Connection) async {
        guard current(link), let client = link.client else { return }
        let id = link.harness.id
        let revision = link.revision
        let known = library.ledger.runs.filter {
            $0.key.harnessID == id && ($0.value.witnessed || $0.value.pendingInput || !$0.value.requests.isEmpty)
        }
        let tracked = known.filter { $0.value.witnessed }
        let turns = Dictionary(uniqueKeysWithValues: tracked.map { ($0.key.sessionID, $0.value.turnID ?? "") })
        do {
            let inventory = try await client.inventory(tracking: turns)
            guard current(link), !Task.isCancelled, revision == link.revision else { return }
            link.partial = inventory.coverage != .complete
            let observed = inventory.runs.filter {
                !link.backgroundOnly || known[SessionKey(harnessID: id, sessionID: $0.sessionID)] != nil
            }
            let found = Set(observed.map(\.sessionID))
            for var evidence in observed {
                let key = SessionKey(harnessID: id, sessionID: evidence.sessionID)
                if evidence.phase.active {
                    let old = library.ledger.runs[key]
                    evidence.started = old?.witnessed != true || (evidence.turnID != nil && old?.turnID != evidence.turnID)
                }
                apply(evidence, to: key)
            }
            if inventory.coverage == .complete {
                for (key, record) in tracked where !found.contains(key.sessionID) {
                    guard current(link), !Task.isCancelled, revision == link.revision else { return }
                    let snapshot = try await client.session(key.sessionID)
                    guard current(link), !Task.isCancelled, revision == link.revision else { return }
                    library.sessions[key] = snapshot
                    if let outcome = snapshot.lastOutcome, let time = snapshot.outcomeTime,
                       let started = record.started, time >= started, record.turnID == snapshot.turnID {
                        apply(RunEvidence(sessionID: key.sessionID, phase: outcome, turnID: record.turnID, time: time), to: key)
                    } else {
                        apply(RunEvidence(sessionID: key.sessionID, phase: .idle, turnID: record.turnID), to: key)
                    }
                }
            }
            if let native = client as? OpenCodeClient {
                let scoped = library.sessions.filter {
                    $0.key.harnessID == id && (!link.backgroundOnly || known[$0.key] != nil)
                }
                let dirs = Set(scoped.values.map(\.directory))
                for dir in dirs.sorted().prefix(20) {
                    guard current(link), !Task.isCancelled, revision == link.revision else { return }
                    let requests = try await native.pending(directory: dir)
                    guard current(link), !Task.isCancelled, revision == link.revision else { return }
                    if !link.backgroundOnly {
                        for request in requests {
                            let key = SessionKey(harnessID: id, sessionID: request.sessionID)
                            if scoped[key] == nil {
                                offer(request, link)
                                if link.ready { schedule(key) }
                            }
                        }
                    }
                    for (key, session) in scoped where session.directory == dir {
                        reconcileReviews(requests.filter { $0.sessionID == key.sessionID }, key, link)
                    }
                }
                if dirs.count > 20 { link.partial = true }
            }
            guard current(link) else { return }
            library.verified[id] = Date()
            errors[id] = nil
            persist()
        } catch {
            guard current(link) else { return }
            link.partial = true
            library.ledger.invalidate(id)
            errors[id] = Self.message(error)
            persist()
        }
    }

    private func apply(_ evidence: RunEvidence, to key: SessionKey) {
        let root = library.sessions[key].map { $0.parentID == nil } ?? false
        let notice = library.ledger.observe(evidence, key: key, root: root)
        if notice != nil || evidence.phase.terminal || evidence.started { persist(notice) }
        else if library.ledger.followed?.session == key { syncSurfaces() }
    }

    func receive(_ event: HarnessEvent, _ link: Connection) {
        guard current(link) else { return }
        link.revision += 1
        func key(_ id: String) -> SessionKey { SessionKey(harnessID: link.harness.id, sessionID: id) }
        switch event {
        case .run(let evidence):
            let k = key(evidence.sessionID)
            revisions[k, default: 0] += 1
            apply(evidence, to: k)
            if evidence.phase.terminal || library.sessions[k] == nil { schedule(k) }
        case .part(let id, let part, let append):
            let k = key(id)
            revisions[k, default: 0] += 1
            if timelines[k] != nil || viewing.values.contains(k) { timelines[k, default: Timeline()].apply(part, append: append) }
        case .review(let request):
            let k = key(request.sessionID)
            revisions[k, default: 0] += 1
            offer(request, link)
            if library.sessions[k] == nil || link.harness.protocolKind == .native { schedule(k) }
        case .resolved(let session, let request):
            let k = key(session)
            revisions[k, default: 0] += 1
            resolve(ReviewKey(session: k, requestID: request))
        case .refresh(let id):
            if let id { schedule(key(id)) }
            else {
                Task { if current(link) { try? await catalog(link) } }
            }
        }
    }

    private func offer(_ request: ReviewRequest, _ link: Connection) {
        let session = SessionKey(harnessID: link.harness.id, sessionID: request.sessionID)
        let key = ReviewKey(session: session, requestID: request.id)
        let value = ReviewSelection(key: key, generation: link.id, request: request)
        if reviews[key] != value { activeReviewers[key] = nil }
        reviews[key] = value
        if let notice = library.ledger.review(request, key: session) { persist(notice) }
    }

    private func reconcileReviews(_ requests: [ReviewRequest], _ key: SessionKey, _ link: Connection) {
        let present = Set(requests.map(\.id))
        for id in library.ledger.runs[key]?.requests.keys.map({ $0 }) ?? [] where !present.contains(id) {
            resolve(ReviewKey(session: key, requestID: id))
        }
        for request in requests { offer(request, link) }
    }

    func resolve(_ key: ReviewKey) {
        library.ledger.resolve(key)
        reviews[key] = nil
        activeReviewers[key] = nil
        persist()
    }

    func schedule(_ key: SessionKey) {
        guard let link = connection(key) else { return }
        refreshTasks[key]?.cancel()
        refreshTasks[key] = Task {
            do {
                try await Task.sleep(for: .milliseconds(160))
                guard current(link) else { return }
                try await refresh(key)
            } catch {
                if !Task.isCancelled, current(link) { errors[key.harnessID] = Self.message(error) }
            }
        }
    }

    func refresh(_ key: SessionKey, earlier: Bool = false) async throws {
        guard let link = connection(key), let client = link.client else { throw ClientFailure.disconnected }
        let revision = revisions[key, default: 0]
        let cursor = earlier ? timelines[key]?.cursor : nil
        if earlier && cursor == nil { return }
        let session = try await client.session(key.sessionID)
        guard current(link), session.id == key.sessionID else { throw ClientFailure.stale }
        if earlier && library.sessions[key]?.revertedAt != session.revertedAt {
            schedule(key)
            return
        }
        library.sessions[key] = session
        if link.features.contains(.history) {
            let history = try await client.history(session, cursor: cursor)
            guard current(link), !Task.isCancelled else { throw ClientFailure.stale }
            if earlier && timelines[key]?.cursor != cursor { throw ClientFailure.stale }
            if earlier && library.sessions[key]?.revertedAt != session.revertedAt { throw ClientFailure.stale }
            if earlier || revisions[key, default: 0] == revision {
                timelines[key, default: Timeline()].merge(history, earlier: earlier, revertedAt: session.revertedAt)
                if link.harness.protocolKind == .native, library.ledger.runs[key]?.display.active != true, let timeline = timelines[key] {
                    try io.cache(timeline, key: key)
                }
            }
        }
        if earlier { return }
        if link.features.contains(.queue) {
            do {
                let queue = try await client.inbox(session)
                guard current(link), !Task.isCancelled else { throw ClientFailure.stale }
                queues[key] = queue
                library.ledger.pending(!queue.isEmpty, for: key)
            } catch ClientFailure.unsupported {}
        }
        let before = revisions[key, default: 0]
        let requests = try await client.reviews(session)
        guard current(link), !Task.isCancelled else { throw ClientFailure.stale }
        if revisions[key, default: 0] == before { reconcileReviews(requests, key, link) }
        link.features = await client.capabilitiesIfNegotiated(link)
        if current(link) { persist() }
    }
}

private extension HarnessClient {
    @MainActor func capabilitiesIfNegotiated(_ link: Connection) async -> Set<HarnessFeature> {
        if link.harness.protocolKind == .native { return link.features }
        return await capabilities()
    }
}
