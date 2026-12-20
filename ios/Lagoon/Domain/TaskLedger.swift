import Foundation

struct RunRecord: Codable, Equatable, Sendable {
    var id = UUID()
    var turnID: String?
    var phase: RunPhase = .idle
    var witnessed = false
    var stale = false
    var started: Date?
    var verified: Date
    var lastEvent: Date?
    var pendingInput = false
    var stopping = false
    var lastTerminal: Date?
    var requests: [String: RunPhase] = [:]

    var display: RunPhase {
        if stale { return .unknown }
        if requests.values.contains(.permission) { return .permission }
        if !requests.isEmpty { return .question }
        if stopping && phase.active { return .stopping }
        if pendingInput && !phase.active { return .queued }
        return phase
    }
}

struct Notice: Identifiable, Codable, Equatable, Sendable {
    var id = UUID()
    var session: SessionKey
    var runID: UUID
    var requestID: String?
    var phase: RunPhase
    var date: Date
    var unread = true
    var remindable = false
    var thread = UUID()
}

struct FollowedRun: Codable, Equatable, Identifiable, Sendable {
    var id = UUID()
    var session: SessionKey
    var runID: UUID
    var since: Date
}

struct ReviewKey: Hashable, Sendable {
    var session: SessionKey
    var requestID: String
}

struct TaskLedger: Codable, Sendable {
    var runs: [SessionKey: RunRecord] = [:]
    var notices: [Notice] = []
    var followed: FollowedRun?

    mutating func invalidate(_ harnessID: String? = nil) {
        for key in runs.keys where harnessID == nil || key.harnessID == harnessID {
            runs[key]?.stale = true
        }
    }

    mutating func remove(harnessID: String) {
        runs = runs.filter { $0.key.harnessID != harnessID }
        notices.removeAll { $0.session.harnessID == harnessID }
        if followed?.session.harnessID == harnessID { followed = nil }
    }

    mutating func pending(_ pending: Bool, for key: SessionKey, now: Date = Date()) {
        var run = runs[key] ?? RunRecord(verified: now)
        run.pendingInput = pending
        if !pending && run.phase == .queued { run.phase = .idle }
        runs[key] = run
    }

    /// Observations of active work are positive evidence. An incomplete read or
    /// an unmatched terminal turn is never evidence of a successful result.
    @discardableResult
    mutating func observe(_ e: RunEvidence, key: SessionKey, root: Bool, now: Date = Date()) -> Notice? {
        guard e.sessionID == key.sessionID else { return nil }
        var run = runs[key] ?? RunRecord(verified: now)
        if e.phase == .unknown {
            run.stale = true
            runs[key] = run
            return nil
        }
        if let turn = run.turnID, turn != e.turnID, !e.started, e.phase != .queued { return nil }
        if let last = run.lastEvent, e.time < last, e.eventID != nil { return nil }
        if e.phase == .queued {
            run.pendingInput = true
            if !run.phase.active { run.phase = .queued }
        } else if e.phase == .stopping {
            run.stopping = run.phase.active
        } else if e.phase.active {
            if let last = run.lastTerminal, e.time <= last { return nil }
            if run.phase.terminal && !e.started { return nil }
            if !run.witnessed || (e.started && e.turnID != nil && e.turnID != run.turnID) {
                run.id = UUID()
                run.turnID = e.turnID
                run.started = e.started ? e.time : nil
                run.stopping = false
            }
            run.witnessed = true
            run.turnID = e.turnID ?? run.turnID
            run.phase = e.phase
        } else if e.phase.terminal || e.phase == .idle {
            guard run.witnessed, run.started.map({ e.time >= $0 }) ?? true,
                  run.lastTerminal.map({ e.time > $0 }) ?? true else { return nil }
            run.phase = e.phase
            run.lastTerminal = e.time
            run.witnessed = false
            run.stopping = false
        }
        run.stale = false
        run.verified = now
        if e.eventID != nil { run.lastEvent = e.time }
        runs[key] = run
        guard root, (e.phase == .completed || e.phase == .failed) else { return nil }
        return reserve(key, run: run, phase: e.phase, now: now)
    }

    @discardableResult
    mutating func review(_ request: ReviewRequest, key: SessionKey, now: Date = Date()) -> Notice? {
        guard request.sessionID == key.sessionID else { return nil }
        var run = runs[key] ?? RunRecord(verified: now)
        let phase: RunPhase = request.kind == .permission ? .permission : .question
        let wasKnown = run.requests[request.id] != nil
        run.requests[request.id] = phase
        run.verified = now
        run.stale = false
        runs[key] = run
        guard !wasKnown else { return nil }
        return reserve(key, run: run, phase: phase, requestID: request.id,
                       remindable: request.durable && request.deadline == nil, now: now)
    }

    mutating func resolve(_ request: ReviewKey) {
        runs[request.session]?.requests.removeValue(forKey: request.requestID)
        notices.removeAll { $0.session == request.session && $0.requestID == request.requestID }
    }

    private mutating func reserve(_ key: SessionKey, run: RunRecord, phase: RunPhase, requestID: String? = nil,
                                  remindable: Bool = false, now: Date) -> Notice? {
        guard !notices.contains(where: {
            $0.session == key && $0.runID == run.id && $0.requestID == requestID && $0.phase == phase
        }) else { return nil }
        let notice = Notice(session: key, runID: run.id, requestID: requestID, phase: phase, date: now,
                            remindable: remindable, thread: notices.first { $0.session == key }?.thread ?? UUID())
        notices.insert(notice, at: 0)
        prune(now: now)
        return notice
    }

    mutating func prune(now: Date) {
        var counts: [String: Int] = [:]
        notices.removeAll { notice in
            guard notice.requestID == nil else { return false }
            counts[notice.session.harnessID, default: 0] += 1
            return now.timeIntervalSince(notice.date) > 30 * 86_400 || counts[notice.session.harnessID, default: 0] > 500
        }
    }

    static func reference(from url: URL) -> UUID? {
        let prefix = "lagoon://activity/"
        let raw = url.absoluteString
        guard raw.hasPrefix(prefix), raw.utf8.count == prefix.utf8.count + 36 else { return nil }
        return UUID(uuidString: String(raw.dropFirst(prefix.count)))
    }
}
