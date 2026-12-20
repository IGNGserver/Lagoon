import Foundation
import XCTest
@testable import Lagoon

final class AdapterContractTests: XCTestCase, @unchecked Sendable {
    private let session = RemoteSession(id: "s_demo", title: "Demo", directory: "/work/demo")

    func testDSHTranscriptRequiresContiguousDurableSequence() throws {
        let records: [JSON] = [
            ["type": "event", "event": ["seq": 1, "type": "turn/start", "data": ["turn": 7]]],
            ["type": "event", "event": ["seq": 2, "type": "user/message", "time": 1,
                "data": ["id": "u1", "source": ["kind": "user"],
                         "content": [["type": "text", "text": "hello"]]]]],
            ["type": "event", "event": ["seq": 3, "type": "assistant/message", "time": 2,
                "data": ["turn": 7, "step": 1, "message": ["content": [["type": "text", "text": "world"]]]]]]
        ]
        var transcript = DSHTranscript(sessionID: session.id)
        let snapshot: JSON = ["type": "snapshot", "header": ["id": .string(session.id)], "cursor": .int(3),
                               "hasMore": .bool(false), "records": .array(records)]
        try transcript.snapshot(snapshot)
        XCTAssertEqual(transcript.page.parts.map(\.text), ["hello", "world"])
        XCTAssertEqual(transcript.page.parts.map(\.kind), [.user, .assistant])
        XCTAssertEqual(transcript.lastSequence, 3)

        let terminal: JSON = ["type": "event", "event": ["seq": 4, "type": "turn/end",
            "time": 3, "data": ["turn": 7, "reason": ["kind": "completed"]]]]
        let events = try transcript.update(terminal)
        XCTAssertEqual(events.compactMap { event -> RunPhase? in
            guard case .run(let evidence) = event else { return nil }
            return evidence.phase
        }, [.completed])
        XCTAssertEqual(transcript.latestRun?.turnID, "turn:7")

        let gap: JSON = ["type": "event", "event": ["seq": 6, "type": "session/title", "data": [:]]]
        XCTAssertThrowsError(try transcript.update(gap)) { error in
            XCTAssertEqual(error as? ClientFailure, .stale)
        }
    }

    func testDSHReviewUsesStableCallIdentityAndTypedAnswers() throws {
        let frame: JSON = ["event": "user-questions/request", "eventId": "evt_1",
            "request": ["wait": ["callId": "call_1", "timed": true], "questions": [[
                "id": "choice", "header": "Choice", "question": "Continue?",
                "options": [["label": "yes", "description": "Continue"]]
            ]]]]
        let review = try DSHReview.live(frame, owner: "client_1", session: session)
        XCTAssertEqual(review.request.id, "dsh:question:6:s_demo:6:call_1")
        XCTAssertTrue(review.request.canDismiss)
        let result = try review.result(for: .answers([["yes"]]))
        XCTAssertEqual(result["kind"], "result")
        XCTAssertEqual(result["value"]["answers"][0]["selected"][0], "yes")
        try review.check(review.request)
        var changed = review.request
        changed.fields[0].id = "other"
        XCTAssertThrowsError(try review.check(changed)) { error in
            XCTAssertEqual(error as? ClientFailure, .stale)
        }
    }

    func testInputGuardsRejectPathTraversalAndUnsupportedPromptData() throws {
        XCTAssertEqual(try AgentInput.directory("/work/demo"), "/work/demo")
        for path in ["relative", "/work/../secret", "/work/\u{0}"] {
            XCTAssertThrowsError(try AgentInput.directory(path))
        }
        let attachment = PromptAttachment(name: "x.pdf", mime: "application/pdf", data: Data([1]))
        XCTAssertThrowsError(try AgentInput.validate(Prompt(id: "p", text: "x", attachments: [attachment])))
    }
}
