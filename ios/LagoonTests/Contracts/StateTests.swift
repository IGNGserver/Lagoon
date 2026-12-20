import Foundation
import XCTest
@testable import Lagoon

private let route = SessionKey(harnessID: "native", sessionID: "s")
private let origin = Date(timeIntervalSince1970: 10_000)

final class StateTests: XCTestCase {
    func testAddressAndSlotIdentity() throws {
        let address = try SSHAddress.parse("ssh -p 2222 coder@[::1]", username: "", port: "")
        XCTAssertEqual(address, SSHAddress(host: "::1", port: 2222, username: "coder"))
        XCTAssertEqual(try SSHAddress.parse("coder@[::1]:2222", username: "", port: "22"), address)
        for bad in ["ssh -J bastion me@host", "me@host:0", "ssh -p 0 foo@bar", "ssh://host", "a@@b", "ssh -i x host"] {
            XCTAssertThrowsError(try SSHAddress.parse(bad, username: "me", port: "22"))
        }
        var graph = DeviceGraph()
        var device = SshDevice(name: "Office", address: address, pin: SSHHostKey(algorithm: "a", fingerprint: "b"))
        let first = device.insert(DeviceHarness(protocolKind: .native))
        XCTAssertTrue(device.id.hasPrefix("ssh-"))
        XCTAssertEqual(device.insert(DeviceHarness(protocolKind: .native)), first)
        XCTAssertNotEqual(device.insert(DeviceHarness(protocolKind: .native, registrationPath: "/service-local.json")), first)
        try graph.replace(device)
        device.enabled = false
        try graph.replace(device)
        XCTAssertNil(graph.route(first))
        XCTAssertTrue(graph.devices[0].harnesses[0].enabled)
        device.enabled = true
        device.address.port += 1
        try graph.replace(device)
        XCTAssertNil(graph.route(first)?.0.pin)
        XCTAssertEqual(graph.route(first)?.1.id, first)
        let unknown = Data("\"UNRECOGNIZED\"".utf8)
        XCTAssertThrowsError(try JSONDecoder().decode(HarnessProtocol.self, from: unknown))
    }

    func testRootOutcomesRequireEvidenceAndExactTurn() throws {
        var ledger = TaskLedger()
        let other = SessionKey(harnessID: "other", sessionID: "s")
        func event(_ phase: RunPhase, _ turn: String = "t", started: Bool = false, time: Double = 2) -> RunEvidence {
            RunEvidence(sessionID: "s", phase: phase, turnID: turn, time: origin.addingTimeInterval(time), started: started)
        }
        XCTAssertNil(ledger.observe(event(.completed), key: route, root: true))
        ledger.observe(event(.running, started: true, time: 1), key: route, root: true)
        ledger.observe(event(.running, started: true, time: 1), key: other, root: false)
        ledger.observe(event(.stopping), key: route, root: true)
        XCTAssertEqual(ledger.runs[route]?.display, .stopping)
        ledger.invalidate("native")
        XCTAssertEqual(ledger.runs[route]?.display, .unknown)
        XCTAssertEqual(ledger.runs[other]?.display, .running)
        XCTAssertNil(ledger.observe(event(.completed, "other"), key: route, root: true))
        XCTAssertNil(ledger.observe(event(.completed), key: other, root: false))
        XCTAssertNotNil(ledger.observe(event(.failed), key: route, root: true))
        XCTAssertNil(ledger.observe(event(.failed), key: route, root: true))
        XCTAssertEqual(ledger.notices.count, 1)
        XCTAssertEqual(ledger.notices[0].phase, .failed)
        let saved = try JSONEncoder().encode(ledger)
        var restored = try JSONDecoder().decode(TaskLedger.self, from: saved)
        restored.invalidate()
        XCTAssertNil(restored.observe(event(.failed), key: route, root: true))
        XCTAssertEqual(restored.notices.count, 1)
    }

    func testReviewWaitAndNewInputSurviveBusyAndTerminal() {
        var ledger = TaskLedger()
        let review = ReviewRequest(id: "p", sessionID: "s", kind: .permission, title: "", detail: "", directory: "/")
        ledger.observe(RunEvidence(sessionID: "s", phase: .running, started: true), key: route, root: true)
        XCTAssertNotNil(ledger.review(review, key: route))
        XCTAssertNil(ledger.review(review, key: route))
        ledger.observe(RunEvidence(sessionID: "s", phase: .tool), key: route, root: true)
        XCTAssertEqual(ledger.runs[route]?.display, .permission)
        ledger.resolve(ReviewKey(session: route, requestID: "p"))
        ledger.pending(true, for: route)
        ledger.observe(RunEvidence(sessionID: "s", phase: .stopped), key: route, root: true)
        XCTAssertEqual(ledger.runs[route]?.display, .queued)
        XCTAssertTrue(ledger.notices.isEmpty)
    }

    func testOpaqueRoutesHaveNoActionGrammar() throws {
        let id = UUID()
        let target = "lagoon://activity/" + id.uuidString
        XCTAssertEqual(TaskLedger.reference(from: try XCTUnwrap(URL(string: target))), id)
        for raw in [target + "?approve=true", target + "#open", target + "/allow", target + "/",
                    "lagoon://approve/" + id.uuidString, "lagoon://activity/../" + id.uuidString,
                    "lagoon://activity/%2F" + id.uuidString] {
            if let url = URL(string: raw) { XCTAssertNil(TaskLedger.reference(from: url)) }
        }
    }

    func testBoundedTimelineAndChangedWatermark() {
        var timeline = Timeline()
        let rows = (0..<10_000).map { TimelinePart(id: "\($0)", messageID: "m", kind: .assistant, text: "\($0)") }
        timeline.merge(HistoryPage(parts: rows, cursor: "older"), earlier: false, revertedAt: nil)
        for _ in 0..<6000 {
            timeline.apply(TimelinePart(id: "9999", messageID: "m", kind: .assistant, text: "x"), append: true)
        }
        XCTAssertEqual(timeline.parts.last?.text.count, 6004)
        timeline.merge(HistoryPage(parts: [rows[9999]], cursor: "new"), earlier: false, revertedAt: nil)
        XCTAssertEqual(timeline.parts.count, 1)
        timeline.merge(HistoryPage(parts: [rows[9998]], cursor: nil), earlier: true, revertedAt: nil)
        XCTAssertEqual(timeline.parts.map(\.id), ["9998", "9999"])
        timeline.merge(HistoryPage(parts: [rows[0]], cursor: nil), earlier: false, revertedAt: "m")
        XCTAssertEqual(timeline.parts, [rows[0]])
    }

    func testChangedOverlapInvalidatesCachedPrefix() {
        let a = TimelinePart(id: "a", messageID: "m", kind: .assistant, text: "earlier")
        let b = TimelinePart(id: "b", messageID: "m", kind: .assistant, text: "unchanged")
        var c = TimelinePart(id: "c", messageID: "m", kind: .assistant, text: "old")
        var timeline = Timeline()
        timeline.merge(HistoryPage(parts: [a, b, c], cursor: nil), earlier: false, revertedAt: nil)
        c.text = "new"
        timeline.merge(HistoryPage(parts: [b, c], cursor: "before-b"), earlier: false, revertedAt: nil)
        XCTAssertEqual(timeline.parts, [b, c])
        XCTAssertEqual(timeline.cursor, "before-b")
        c.text = "old"
        timeline.merge(HistoryPage(parts: [a, b, c], cursor: nil), earlier: true, revertedAt: nil)
        XCTAssertTrue(timeline.clipped)
        XCTAssertEqual(timeline.parts.last?.text, "new")
        XCTAssertNil(timeline.cursor)
    }

    func testFileAndAttachmentPolicy() throws {
        for raw in ["/etc/passwd", ".", "folder/../key", "a//b", "name\n", ""] {
            XCTAssertThrowsError(try InputPolicy.relativePath(raw))
        }
        XCTAssertEqual(try InputPolicy.relativePath("项目/main.swift"), "项目/main.swift")
        let item = PromptAttachment(name: "x", mime: "text/plain", data: Data(repeating: 65, count: 11 * 1024 * 1024))
        XCTAssertThrowsError(try InputPolicy.validate([item, item]))
    }
}

@MainActor private final class MemoryLibrary: LibraryIO {
    var saved = Library()
    var secrets = [String: LoginSecret]()
    var drafts = [SessionKey: Prompt]()
    var fail = false
    func load() -> Library { saved }
    func save(_ library: Library, retiring ids: Set<String>) throws {
        if fail { throw ClientFailure.unavailable }
        saved = library
        drafts = drafts.filter { !ids.contains($0.key.harnessID) }
    }
    func secret(_ id: String) throws -> LoginSecret { try XCTUnwrap(secrets[id]) }
    func setSecret(_ value: LoginSecret?, id: String) { secrets[id] = value }
    func draft(_ key: SessionKey) -> Prompt? { drafts[key] }
    func saveDraft(_ prompt: Prompt?, key: SessionKey) { drafts[key] = prompt }
    func cached(_ key: SessionKey) -> Timeline? { nil }
    func cache(_ value: Timeline, key: SessionKey) {}
    func cacheSize() -> Int { 0 }
    func clearCache() {}
    func lock() {}
}

@MainActor private final class MemorySurfaces: SystemSurfaces {
    var notices: [Notice] = []
    func notify(_ notice: Notice) { notices.append(notice) }
    func authorizeStart(_ id: UUID) {}
    func remove(_ ids: [UUID]) { notices.removeAll { ids.contains($0.id) } }
    func update(_ follow: FollowedRun?, run: RunRecord?) {}
}

final class SessionStoreTests: XCTestCase {
    @MainActor func testResumeRetriesTimeoutButStopsAtAuthenticationFailure() async throws {
        actor Attempts {
            var count = 0
            func next() throws -> any SSHLease {
                count += 1
                throw count == 1 ? SSHTransportError.timedOut : SSHTransportError.authentication
            }
        }
        let attempts = Attempts()
        let io = MemoryLibrary()
        let device = SshDevice(name: "A", address: SSHAddress(host: "host", username: "me"),
                               pin: SSHHostKey(algorithm: "a", fingerprint: "b"),
                               harnesses: [DeviceHarness(id: "native", protocolKind: .native)])
        io.saved.graph.devices = [device]
        io.saved.reconnect = ["native"]
        io.secrets[device.credentialID] = LoginSecret(password: UUID().uuidString)
        let store = SessionStore(io: io, surfaces: MemorySurfaces(), lease: { _, _, _ in try await attempts.next() },
                                 attach: { _, _ in throw ClientFailure.unsupported })
        store.resume()
        store.resume()
        let retry = try XCTUnwrap(store.retry["native"])
        await retry.value
        let total = await attempts.count
        XCTAssertEqual(total, 2)
        XCTAssertNil(store.retry["native"])
        XCTAssertFalse(io.saved.reconnect.contains("native"))
        XCTAssertNil(store.links["native"])
    }

    @MainActor func testDraftOwnershipSwitchesAndKeychainRollback() async throws {
        let io = MemoryLibrary()
        let surfaces = MemorySurfaces()
        let store = SessionStore(io: io, surfaces: surfaces, lease: { _, _, _ in throw ClientFailure.unsupported },
                                 attach: { _, _ in throw ClientFailure.unsupported })
        store.load()
        let harness = DeviceHarness(id: "native", protocolKind: .native, notifications: true)
        let sibling = DeviceHarness(protocolKind: .codex)
        let address = SSHAddress(host: "host", username: "me")
        let device = SshDevice(name: "A", address: address, harnesses: [harness, sibling])
        try store.saveDevice(device, secret: LoginSecret())
        var saved = try XCTUnwrap(store.library.graph.devices.first)
        let originalID = saved.credentialID
        let scene = UUID(), second = UUID()
        store.draft(route, scene: scene)
        store.draft(route, scene: second)
        store.edit(Prompt(id: "m", text: "draft"), key: route, scene: scene)
        store.edit(Prompt(id: "n", text: "other"), key: route, scene: second)
        store.flush(route)
        XCTAssertEqual(io.drafts[route]?.text, "draft")
        io.fail = true
        XCTAssertThrowsError(try store.saveDevice(saved, secret: LoginSecret()))
        XCTAssertEqual(Array(io.secrets.keys), [originalID])
        io.fail = false
        let generation = Connection(harness)
        store.links[harness.id] = generation
        let other = Connection(sibling)
        store.links[sibling.id] = other
        store.library.sessions[route] = RemoteSession(id: "s", title: "S", directory: "/")
        let start = RunEvidence(sessionID: "s", phase: .running, started: true)
        store.receive(.run(start), generation)
        let finish = RunEvidence(sessionID: "s", phase: .completed)
        store.receive(.run(finish), generation)
        store.receive(.run(finish), generation)
        XCTAssertEqual(surfaces.notices.count, 1)
        saved.harnesses[0].enabled = false
        try store.saveDevice(saved)
        XCTAssertNil(store.links[harness.id])
        XCTAssertTrue(store.links[sibling.id] === other)
        XCTAssertEqual(io.drafts[route]?.text, "draft")
        XCTAssertTrue(surfaces.notices.isEmpty)
        store.receive(.run(start), generation)
        XCTAssertEqual(store.library.ledger.runs[route]?.display, .unknown)
        try store.forget(saved)
        XCTAssertTrue(io.drafts.isEmpty)
        XCTAssertTrue(io.secrets.isEmpty)
    }
}
