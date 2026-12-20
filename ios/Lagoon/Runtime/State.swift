import Foundation
import Observation

/// Durable data has no transport handles, raw permissions, tool authentication,
/// or scene state. Review content must always come from a live connection.
struct Library: Codable, Sendable {
    var graph = DeviceGraph()
    var sessions: [SessionKey: RemoteSession] = [:]
    var ledger = TaskLedger()
    var reconnect = Set<String>()
    var uncertain = Set<SessionKey>()
    var uncertainCreation = Set<String>()
    var verified: [String: Date] = [:]

    mutating func retire(_ id: String) {
        sessions = sessions.filter { $0.key.harnessID != id }
        uncertain = uncertain.filter { $0.harnessID != id }
        uncertainCreation.remove(id)
        reconnect.remove(id)
        verified[id] = nil
        ledger.remove(harnessID: id)
    }
}

@MainActor protocol LibraryIO: AnyObject {
    func load() throws -> Library
    func save(_ library: Library, retiring ids: Set<String>) throws
    func secret(_ id: String) throws -> LoginSecret
    func setSecret(_ value: LoginSecret?, id: String) throws
    func draft(_ key: SessionKey) throws -> Prompt?
    func saveDraft(_ prompt: Prompt?, key: SessionKey) throws
    func cached(_ key: SessionKey) throws -> Timeline?
    func cache(_ value: Timeline, key: SessionKey) throws
    func cacheSize() throws -> Int
    func clearCache() throws
    func lock()
}

@MainActor protocol SystemSurfaces: AnyObject {
    func authorizeStart(_ id: UUID)
    func notify(_ notice: Notice)
    func remove(_ ids: [UUID])
    func update(_ follow: FollowedRun?, run: RunRecord?)
}

typealias LeaseProvider = @Sendable (SshDevice, SSHAuthentication, SSHChallenge?) async throws -> any SSHLease
typealias ClientProvider = @Sendable (DeviceHarness, any SSHLease) async throws -> any HarnessClient

@MainActor @Observable
final class Connection {
    let id = UUID()
    let harness: DeviceHarness
    var client: (any HarnessClient)?
    var lease: (any SSHLease)?
    var features = Set<HarnessFeature>()
    var workspaces: [Workspace] = []
    var cursor: String?
    var canEditQueue = false
    var ready = false
    var partial = false
    var acquiring: Task<any SSHLease, Error>?
    var backgroundOnly = false
    var reader: Task<Void, Never>?
    var syncTask: Task<Void, Never>?
    var pending = Set<String>()
    var revision = 0

    init(_ harness: DeviceHarness) { self.harness = harness }

    func close() {
        ready = false
        acquiring?.cancel()
        acquiring = nil
        reader?.cancel()
        syncTask?.cancel()
        let client = client, lease = lease
        self.client = nil
        self.lease = nil
        Task {
            await client?.close()
            await lease?.close()
        }
    }
}

struct ReviewSelection: Identifiable, Equatable {
    let key: ReviewKey
    let generation: UUID
    let request: ReviewRequest
    var id: ReviewKey { key }
}

struct DraftRoute: Equatable {
    let source: String
    let generation: UUID
    let directory: String
    let workspace: String?
}

@MainActor @Observable
final class SessionStore {
    let io: any LibraryIO
    let surfaces: any SystemSurfaces
    let lease: LeaseProvider
    let attach: ClientProvider
    var library = Library()
    var locked = true
    var links: [String: Connection] = [:]
    var errors: [String: String] = [:]
    var problem: String?
    var timelines: [SessionKey: Timeline] = [:]
    var queues: [SessionKey: [QueueItem]] = [:]
    var reviews: [ReviewKey: ReviewSelection] = [:]
    var activeReviewers: [ReviewKey: UUID] = [:]
    var drafts: [SessionKey: Prompt] = [:]
    var editors: [SessionKey: UUID] = [:]
    var viewing: [UUID: SessionKey] = [:]
    var writes = Set<SessionKey>()
    var creating = Set<String>()
    var suspended = false
    var retry: [String: Task<Void, Never>] = [:]
    var pendingRoute: UUID?
    var routeScene: UUID?
    var dirty = Set<SessionKey>()
    var writeTasks: [SessionKey: Task<Void, Never>] = [:]
    var refreshTasks: [SessionKey: Task<Void, Never>] = [:]
    var revisions: [SessionKey: Int] = [:]
    var storageProblem = false
    var alertIDs = Set<UUID>()
    var activeWindows = Set<UUID>()

    init(io: any LibraryIO, surfaces: any SystemSurfaces, lease: @escaping LeaseProvider, attach: @escaping ClientProvider) {
        self.io = io
        self.surfaces = surfaces
        self.lease = lease
        self.attach = attach
    }

    func load() {
        guard locked else { return }
        do {
            library = try io.load()
            library.ledger.invalidate()
            library.ledger.prune(now: Date())
            locked = false
            storageProblem = false
            alertIDs = Set(library.ledger.notices.map(\.id))
            syncSurfaces()
        } catch { storageProblem = true }
    }

    func lock() {
        guard !locked else { return }
        suspend()
        locked = true
        library = Library()
        timelines.removeAll()
        drafts.removeAll()
        dirty.removeAll()
        editors.removeAll()
        viewing.removeAll()
        queues.removeAll()
        reviews.removeAll()
        errors.removeAll()
        problem = nil
        io.lock()
    }

    nonisolated static func message(_ error: Error) -> String {
        if let ssh = error as? SSHTransportError { return ssh.errorDescription ?? "Connection failed." }
        if let adapter = error as? AdapterError { return adapter.errorDescription ?? "Connection failed." }
        switch error as? ClientFailure {
        case .stale, .expired: return "This item changed. Refresh and review it again."
        case .invalidResponse: return "Unexpected server response. Refresh to reconcile."
        case .deliveryUnknown: return "Delivery is uncertain. Check history and queued input before trying again."
        case .unauthorized: return "Sign in on the host and reconnect."
        case .unsupported: return "This feature is unavailable on this connection."
        case .invalidInput: return "Check the values and supported options."
        case .tooLarge: return "The selection exceeds the size limit."
        case .rejected(let status): return String(format: NSLocalizedString("Request rejected (HTTP %lld).", comment: ""), Int64(status))
        default: return "Connection unavailable. Check the host and retry."
        }
    }

    func report(_ error: Error) {
        if !(error is CancellationError) { problem = Self.message(error) }
    }

    func connection(_ key: SessionKey) -> Connection? {
        guard let link = links[key.harnessID], link.ready, library.graph.route(key.harnessID) != nil else { return nil }
        return link
    }

    func current(_ link: Connection) -> Bool {
        links[link.harness.id] === link && !locked && library.graph.route(link.harness.id) != nil
    }

    func enabledAlerts(_ key: SessionKey) -> Bool {
        library.graph.route(key.harnessID)?.1.notifications == true
    }

    @discardableResult
    func persist(_ notice: Notice? = nil) -> Bool {
        guard !locked else { return false }
        do { try io.save(library, retiring: []) }
        catch {
            storageProblem = true
            return false
        }
        if let notice, enabledAlerts(notice.session) { surfaces.notify(notice) }
        syncSurfaces()
        return true
    }

    func syncSurfaces() {
        let eligible = Set(library.ledger.notices.filter { enabledAlerts($0.session) && $0.unread }.map(\.id))
        surfaces.remove(Array(alertIDs.subtracting(eligible)))
        alertIDs = eligible
        let follow = library.ledger.followed
        let run = follow.flatMap { library.ledger.runs[$0.session] }
        if let follow, enabledAlerts(follow.session), run?.id == follow.runID {
            surfaces.update(follow, run: run)
        } else { surfaces.update(nil, run: nil) }
    }

    func markRead(_ id: UUID) {
        guard let i = library.ledger.notices.firstIndex(where: { $0.id == id && $0.requestID == nil }) else { return }
        library.ledger.notices[i].unread = false
        persist()
    }

    func target(_ id: UUID) -> SessionKey? {
        let key = library.ledger.notices.first(where: { $0.id == id })?.session ??
            (library.ledger.followed?.id == id ? library.ledger.followed?.session : nil)
        guard let key, library.graph.route(key.harnessID) != nil, library.sessions[key] != nil else { return nil }
        return key
    }

    func open(_ id: UUID) {
        let destination = target(id)
        routeScene = viewing.first { activeWindows.contains($0.key) && $0.value == destination }?.key ?? activeWindows.first
        pendingRoute = id
    }

    func follow(_ key: SessionKey?) {
        if let key {
            guard enabledAlerts(key), library.sessions[key]?.parentID == nil, connection(key) != nil,
                  let run = library.ledger.runs[key], run.display.active else { return }
            let follow = FollowedRun(session: key, runID: run.id, since: run.started ?? Date())
            library.ledger.followed = follow
            surfaces.authorizeStart(follow.id)
        } else { library.ledger.followed = nil }
        persist()
    }

    func saveDevice(_ device: SshDevice, secret: LoginSecret? = nil) throws {
        guard !locked else { throw ClientFailure.unavailable }
        let old = library.graph.devices.first { $0.id == device.id }
        var next = library
        var value = device
        if secret != nil { value.credentialID = UUID().uuidString }
        try next.graph.replace(value)
        let identityChanged = old.map { $0.address != value.address || ($0.pin != nil && $0.pin != value.pin) } ?? false
        var retired = Set<String>()
        var disconnect = Set<String>()
        for h in old?.harnesses ?? [] {
            let child = value.harnesses.first { $0.id == h.id }
            if child == nil || identityChanged || child?.protocolKind != h.protocolKind ||
                child?.registrationPath != h.registrationPath || child?.launchCommand != h.launchCommand ||
                child?.workingDirectory != h.workingDirectory {
                retired.insert(h.id)
                next.retire(h.id)
            }
            if retired.contains(h.id) || !value.enabled || child?.enabled != true || old?.credentialID != value.credentialID {
                disconnect.insert(h.id)
                next.ledger.invalidate(h.id)
                next.reconnect.remove(h.id)
            }
            if next.ledger.followed?.session.harnessID == h.id, next.graph.route(h.id)?.1.notifications != true {
                next.ledger.followed = nil
            }
        }
        if let secret { try io.setSecret(secret, id: value.credentialID) }
        do { try io.save(next, retiring: retired) }
        catch {
            if secret != nil { try? io.setSecret(nil, id: value.credentialID) }
            throw error
        }
        library = next
        for id in disconnect { detach(id, erase: retired.contains(id)) }
        if let old, old.credentialID != value.credentialID { try io.setSecret(nil, id: old.credentialID) }
        syncSurfaces()
    }

    func forget(_ device: SshDevice) throws {
        guard !locked, let current = library.graph.devices.first(where: { $0.id == device.id }), current == device else {
            throw ClientFailure.stale
        }
        var next = library
        next.graph.remove(device.id)
        let ids = Set(device.harnesses.map(\.id))
        ids.forEach { next.retire($0) }
        try io.save(next, retiring: ids)
        library = next
        ids.forEach { detach($0, erase: true) }
        syncSurfaces()
        try io.setSecret(nil, id: device.credentialID)
    }

    func draft(_ key: SessionKey, scene: UUID) {
        if viewing[scene] != key { leave(scene) }
        viewing[scene] = key
        if timelines[key] == nil { timelines[key] = try? io.cached(key) }
        if drafts[key] == nil {
            do { drafts[key] = try io.draft(key) ?? Prompt.draft() }
            catch { storageProblem = true; return }
        }
        if editors[key] == nil { editors[key] = scene }
    }

    func edit(_ value: Prompt, key: SessionKey, scene: UUID) {
        guard editors[key] == scene, !writes.contains(key), !library.uncertain.contains(key), !locked else { return }
        drafts[key] = value
        dirty.insert(key)
        writeTasks[key]?.cancel()
        writeTasks[key] = Task {
            do { try await Task.sleep(for: .milliseconds(300)); self.flush(key) }
            catch {}
        }
    }

    func flush(_ key: SessionKey) {
        guard dirty.contains(key), let value = drafts[key], !locked else { return }
        do {
            try io.saveDraft(value.isEmpty ? nil : value, key: key)
            dirty.remove(key)
        } catch { storageProblem = true }
    }

    func leave(_ scene: UUID) {
        if let key = viewing.removeValue(forKey: scene), editors[key] == scene {
            flush(key)
            editors[key] = nil
        }
    }
}
