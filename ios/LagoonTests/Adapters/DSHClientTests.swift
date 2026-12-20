import Foundation
import XCTest
@testable import Lagoon

/// Drive the production Typert envelopes, mux, and client without starting a
/// remote DSH process. Frames can arrive before the first catalog read.
private actor DSHFixture: SSHLease, SSHHTTPClient, SSHStream {
    private let channel = AsyncStream<Data>.makeStream()
    private var streams = [String: JSON]()
    private(set) var opens = [String: Int]()
    private(set) var outcomes = [JSON]()
    private var invalidListing = false

    func invalidateListing() { invalidListing = true }
    func read() async -> Data? {
        for await packet in channel.stream { return packet }
        return nil
    }
    func close() { channel.continuation.finish() }
    func item(_ endpoint: String, _ value: JSON) throws {
        let id = try XCTUnwrap(streams[endpoint])
        let frame: JSON = ["type": "item", "streamId": id, "value": value]
        channel.continuation.yield(try frame.encoded())
    }

    func write(_ data: Data) throws {
        let frame = try JSON(data: data)
        if frame["type"] == "cancel" {
            streams = streams.filter { $0.value != frame["streamId"] }
            return
        }
        XCTAssertEqual(frame["type"], "open")
        let method = frame["endpoint"].text
        let args = frame["payload"]["args"]
        opens[method, default: 0] += 1
        streams[method] = frame["streamId"]
        switch method {
        case "$events":
            try item(method, ["type": "ready", "clientId": "owner"])
            try item(method, ["type": "waterfall", "event": "approval/request", "agentId": "s",
                              "eventId": "approval", "request": ["toolName": "Read"]])
        case "session/control":
            try item(method, ["type": "baseline", "value": ["projections": [:]]])
        case "session/follow":
            XCTAssertEqual(args["request"]["address"], ["kind": "session", "sessionId": "s"])
            try item(method, ["type": "snapshot", "cursor": 0, "records": [], "hasMore": false])
        case "userQuestions/attachWait":
            XCTAssertEqual(args, ["agentId": "s", "callId": "call"])
            try item(method, ["remainingMs": 60_000])
        default: throw ClientFailure.invalidInput
        }
    }

    func request(_ method: String, _ path: String, body: Data?, headers: [String: String]) throws -> SSHHTTPResponse {
        if method == "GET" {
            return SSHHTTPResponse(status: 200, headers: ["set-cookie": "dsh-auth-test=" + UUID().uuidString], body: Data())
        }
        let frame = try JSON(data: XCTUnwrap(body))
        let args = frame["payload"]["args"]
        let value: JSON
        switch path {
        case "/api/session/list":
            XCTAssertEqual(args, ["_request": [:]])
            value = ["items": [["sessionId": "s", "cwd": "/work", "running": invalidListing ? .null : false],
                               ["sessionId": "other", "cwd": "/else", "running": true]]]
        case "/api/$events/result":
            outcomes.append(args)
            value = true
        case "/api/session/projections":
            value = ["values": ["inbox": [:], "userQuestions": ["active": []]]]
        default: throw ClientFailure.invalidInput
        }
        let result: JSON = ["type": "server-response", "rpcId": frame["rpcId"], "result": ["ok": true, "value": value]]
        return SSHHTTPResponse(status: 200, headers: [:], body: try result.encoded())
    }

    nonisolated func http(port: Int, pid: Int, host: String, stateDirectory: String) throws -> any SSHHTTPClient { self }
    func webSocket(_ path: String, headers: [String: String]) -> any SSHStream { self }
    func exec(_ command: String) throws -> Data {
        let launch: JSON = ["pid": 42, "port": 3030, "directory": ".lagoon-ssh-dsh", "token": .string(UUID().uuidString)]
        return try launch.encoded()
    }
    func events(_ path: String) async throws -> AsyncThrowingStream<Data, Error> { throw ClientFailure.unsupported }
    func stdio(_ command: String) throws -> any SSHStream { throw ClientFailure.unsupported }
    func readFile(root: String, path: String, limit: Int) throws -> Data { throw ClientFailure.unsupported }
    func listFiles(root: String, path: String) throws -> [SSHFile] { throw ClientFailure.unsupported }
    func discover(registrationPath: String?) throws -> SSHDiscovery { throw ClientFailure.unsupported }
    func startOpenCode(restart: Bool) throws { throw ClientFailure.unsupported }
    func openCode(registrationPath: String?) throws -> any SSHHTTPClient { throw ClientFailure.unsupported }
}

final class DSHClientTests: XCTestCase, @unchecked Sendable {
    func testListingFollowOwnershipAndLiveQuestion() async throws {
        let peer = DSHFixture()
        let client = try await DSHClient.connect(DeviceHarness(protocolKind: .dsh), lease: peer)
        let timeout = Task {
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            await peer.close()
        }
        defer { timeout.cancel() }
        let events = try await client.events()
        let inventory = try await client.inventory(tracking: ["s": "turn:1"])
        XCTAssertEqual(inventory.runs.first { $0.sessionID == "s" }?.phase, .idle)
        XCTAssertEqual(inventory.runs.first { $0.sessionID == "other" }?.phase, .running)
        let session = try await client.session("s")
        let reviews = try await client.reviews(session)
        let approval = try XCTUnwrap(reviews.first)
        XCTAssertEqual(approval.kind, .permission)
        try await client.reply(approval, answer: .decision("allowed-once"))
        _ = try await client.history(session, cursor: nil)
        _ = try await client.history(session, cursor: nil)
        try await peer.item("session/follow", ["type": "event", "event": ["seq": 1, "type": "turn/start", "data": ["turn": 2]]])
        try await peer.item("$events", ["type": "waterfall", "event": "user-questions/request", "agentId": "s",
            "eventId": "ask", "request": ["wait": ["callId": "call", "timed": true],
                                        "questions": [["id": "q", "question": "Continue?"]]]])
        var sawTurn = false
        for try await event in events {
            if case .run(let run) = event { sawTurn = run.turnID == "turn:2" }
            if case .review(let question) = event, question.kind == .question {
                let deadline = try await client.reviewPresentation(question, visible: true)
                XCTAssertEqual(try XCTUnwrap(deadline).timeIntervalSinceNow, 60, accuracy: 2)
                _ = try await client.reviewPresentation(question, visible: false)
                break
            }
        }
        XCTAssertTrue(sawTurn)
        let opens = await peer.opens
        XCTAssertEqual(opens["session/follow"], 1)
        XCTAssertEqual(opens["userQuestions/attachWait"], 1)
        let results = await peer.outcomes
        XCTAssertEqual(results.map { $0["clientId"] }, ["owner", "owner"])
        XCTAssertEqual(results.map { $0["outcome"]["kind"] }, ["result", "next"])
        await peer.invalidateListing()
        do {
            _ = try await client.sessions(cursor: nil)
            XCTFail("Incomplete running state was accepted")
        } catch AdapterError.malformed {}
        await client.close()
    }
}
