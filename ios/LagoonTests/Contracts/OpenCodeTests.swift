import Foundation
import XCTest
@testable import Lagoon

private actor MockHTTP: SSHHTTPClient {
    struct Call: Sendable {
        let method: String
        let path: String
        let body: JSON
    }
    enum Response: Sendable { case json(JSON), error(Int), lost, empty }
    var responses: [Response]
    var calls = [Call]()
    let frames: [JSON]
    init(_ responses: [Response], frames: [JSON] = []) { self.responses = responses; self.frames = frames }

    func request(_ method: String, _ path: String, body: Data?, headers: [String: String]) throws -> SSHHTTPResponse {
        calls.append(Call(method: method, path: path, body: try body.map { try JSON(data: $0) } ?? .null))
        guard !responses.isEmpty else { throw ClientFailure.unavailable }
        switch responses.removeFirst() {
        case .json(let json): return SSHHTTPResponse(status: 200, headers: [:], body: try json.encoded())
        case .error(let code): return SSHHTTPResponse(status: code, headers: [:], body: Data())
        case .lost: throw SSHTransportError.closed
        case .empty: return SSHHTTPResponse(status: 204, headers: [:], body: Data())
        }
    }

    func events(_ path: String) throws -> AsyncThrowingStream<Data, Error> {
        let data = try frames.map { try $0.encoded() }
        return AsyncThrowingStream { stream in
            for value in data { stream.yield(value) }
            stream.finish()
        }
    }
}

final class OpenCodeTests: XCTestCase, @unchecked Sendable {
    private let session = RemoteSession(id: "ses_a", title: "Test", directory: "/src/a b")
    private let empty: JSON = ["data": []]

    private func fixture(_ name: String) throws -> JSON {
        #if SWIFT_PACKAGE
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<4 { root.deleteLastPathComponent() }
        let directory = name == "task-event-contract" ? "docs" : "app/src/test/resources"
        let url = root.appendingPathComponent(directory).appendingPathComponent(name + ".json")
        #else
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: name, withExtension: "json"))
        #endif
        return try JSON(data: Data(contentsOf: url))
    }

    func testSchemaGateUsesActualContract() throws {
        let real = NativeSchema(try fixture("opencode-2.2.6-contract"))
        XCTAssertEqual(real.routes[.rename]?.method, "PATCH")
        XCTAssertEqual(real.routes[.unrevert]?.method, "DELETE")
        XCTAssertEqual(real.routes[.changes]?.suffix, "/diff")
        XCTAssertNotNil(real.routes[.restore])
        XCTAssertTrue(real.queueEditing)
        XCTAssertNil(real.routes[.fork])
        var incompatible = try fixture("opencode-2.2.6-contract")
        let shape: JSON = ["required": ["other"], "properties": ["archived": ["type": "boolean"]]]
        let body: JSON = ["content": ["application/json": ["schema": shape]]]
        incompatible = ["paths": ["/api/session/{id}": ["patch": ["requestBody": body]]]]
        XCTAssertTrue(NativeSchema(incompatible).routes.isEmpty)
        XCTAssertTrue(NativeSchema(.null).routes.isEmpty)
        XCTAssertNotNil(try fixture("opencode-2.2.6-native-services-contract").object)
    }

    func testMalformedOrMissingReceiptsNeverResubmit() async throws {
        let prompt = Prompt(id: "msg_1", text: "hello")
        for response in [MockHTTP.Response.lost, .empty, .json(["data": ["id": "msg_2"]]), .error(409)] {
            let http = MockHTTP([response])
            let client = OpenCodeClient(http)
            do { _ = try await client.send(prompt, to: session); XCTFail("unverified admission") }
            catch let e as ClientFailure { XCTAssertTrue([.deliveryUnknown, .rejected(409)].contains(e)) }
            let calls = await http.calls
            XCTAssertEqual(calls.count, 1)
            XCTAssertEqual(calls.first?.body["id"], "msg_1")
            XCTAssertEqual(calls.first?.path, "/api/session/ses_a/prompt")
        }
    }

    func testHookedTextReceiptAndOrderedModelSelection() async throws {
        let receipt: JSON = ["data": ["id": "msg_1", "sessionID": "ses_a", "type": "user",
                                      "delivery": "steer", "time": ["created": 1], "payload": ["text": "expanded"]]]
        let http = MockHTTP([.empty, .empty, .json(receipt)])
        let client = OpenCodeClient(http)
        let prompt = Prompt(id: "msg_1", text: "hello", delivery: .steer, agent: "agent",
                            model: ModelChoice(id: "m", name: "M", provider: "p"), references: ["a b.swift"])
        let admission = try await client.send(prompt, to: session)
        XCTAssertEqual(admission.phase, .queued)
        let calls = await http.calls
        XCTAssertEqual(calls.map(\.path), ["agent", "model", "prompt"].map { "/api/session/ses_a/" + $0 })
        XCTAssertEqual(calls[1].body["model"]["id"], "m")
        XCTAssertEqual(calls[2].body["metadata"]["model"]["modelID"], "m")
        XCTAssertEqual(calls[2].body["files"][0]["uri"], "file:///src/a%20b/a%20b.swift")
    }

    func testInventoryShapeAndSessionCursor() async throws {
        let http = MockHTTP([.json(["data": ["ses": ["type": "running"]]]), .json(["data": []]),
                             .json(["data": ["ses": ["type": "new"]]]), .json(["data": [], "cursor": ["next": "two"]])])
        let client = OpenCodeClient(http)
        let active = try await client.inventory(tracking: [:])
        XCTAssertEqual(active.runs.first?.sessionID, "ses")
        for _ in 0..<2 {
            do { _ = try await client.inventory(tracking: [:]); XCTFail("incorrect negative evidence") }
            catch { XCTAssertEqual(error as? ClientFailure, .invalidResponse) }
        }
        let page = try await client.sessions(cursor: "one & more")
        XCTAssertEqual(page.cursor, "two")
        let last = await http.calls.last
        XCTAssertEqual(last?.path, "/api/session?cursor=one%20%26%20more&limit=50&parentID=null")
    }

    func testExactApprovalRecheckAndEmptyScope() async throws {
        let old: JSON = ["id": "p", "sessionID": "ses_a", "action": "shell", "resources": ["one"], "save": []]
        let new: JSON = ["id": "p", "sessionID": "ses_a", "action": "shell", "resources": ["two"], "save": []]
        let request = try NativeReview.request(old, directory: session.directory, form: false)
        XCTAssertThrowsError(try request.validate(.decision("always")))
        let http = MockHTTP([.json(["data": ["id": "ses_a", "directory": .string(session.directory)]]),
                             .json(["data": .array([new])]), .json(empty)])
        let client = OpenCodeClient(http)
        do { try await client.reply(request, answer: .decision("once")); XCTFail("scope changed") }
        catch { XCTAssertEqual(error as? ClientFailure, .stale) }
        let calls = await http.calls
        XCTAssertTrue(calls.allSatisfy { $0.method == "GET" })
    }

    func testTypedAnswersAndHostOnlyFields() throws {
        let field: JSON = ["key": "count", "type": "integer", "required": true, "minimum": 1, "maximum": 4]
        let item: JSON = ["id": "f", "sessionID": "s", "fields": [field, ["key": "confirm", "type": "boolean"]]]
        let req = try NativeReview.request(item, directory: "/", form: true)
        XCTAssertEqual(try NativeReview.formBody(req, rows: [["3"], ["false"]]), ["answer": ["count": 3, "confirm": false]])
        for invalid in ["", "0", "5", "2.5"] {
            XCTAssertThrowsError(try NativeReview.formBody(req, rows: [[invalid], []]))
        }
        let secret: JSON = ["id": "f", "sessionID": "s", "fields": [["key": "x", "type": "string", "secret": true]]]
        XCTAssertEqual(try NativeReview.request(secret, directory: "/", form: true).kind, .hostOnly)
    }

    func testEventContract() throws {
        let phases: [String: RunPhase] = ["THINKING": .running, "TOOL": .tool, "TESTING": .testing, "SUBAGENT": .subagent,
            "COMPLETED": .completed, "FAILED": .failed, "ABORTED": .stopped, "WAITING_PERMISSION": .permission,
            "WAITING_QUESTION": .question]
        let cases = try fixture("task-event-contract")["cases"].values
        XCTAssertGreaterThan(cases.count, 10)
        for entry in cases {
            let key = SessionKey(harnessID: "a", sessionID: "s")
            var ledger = TaskLedger()
            if let phase = phases[entry["previous"].text] {
                ledger.runs[key] = RunRecord(phase: phase, witnessed: phase.active, verified: Date())
            }
            for event in try NativeProjection.events(entry) {
                switch event {
                case .run(let e): ledger.observe(e, key: key, root: true)
                case .review(let req): ledger.review(req, key: key)
                case .resolved:
                    ledger.runs[key]?.phase = .running
                default: break
                }
            }
            XCTAssertEqual(ledger.runs[key]?.display, phases[entry["expectedPhase"].text], entry["name"].text)
        }
    }

    func testSSESingleOwnerAndDeltaOrdering() async throws {
        let a: JSON = ["id": "e1", "type": "session.text.delta", "data": ["sessionID": "s", "assistantMessageID": "m", "delta": "A"]]
        let b: JSON = ["id": "e2", "type": "session.text.delta", "data": ["sessionID": "s", "assistantMessageID": "m", "delta": "B"]]
        let client = OpenCodeClient(MockHTTP([], frames: [a, a, b]))
        let stream = try await client.events()
        do { _ = try await client.events(); XCTFail("second reader") } catch {}
        var timeline = Timeline()
        do {
            for try await event in stream {
                if case .part(_, let part, let append) = event { timeline.apply(part, append: append) }
            }
        } catch { XCTAssertEqual(error as? ClientFailure, .disconnected) }
        XCTAssertEqual(timeline.parts.first?.text, "AB")
    }
}
