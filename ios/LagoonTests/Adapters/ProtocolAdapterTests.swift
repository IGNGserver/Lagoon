import Foundation
import XCTest
@testable import Lagoon

final class ProtocolAdapterTests: XCTestCase, @unchecked Sendable {
    private let session = RemoteSession(id: "s_rpc", title: "RPC", directory: "/work/rpc")

    func testCodexApprovalDuplicateAndStaleReceipt() throws {
        var reviews = RPCReviews()
        let frame: JSON = ["id": .int(41), "method": "item/commandExecution/requestApproval",
            "params": ["command": "git status", "grantRoot": .string("/work/rpc"),
                        "availableDecisions": ["accept", "decline"]]]
        let request = try XCTUnwrap(reviews.insert(frame, session: session, turnID: "turn-1", dialect: .codex))
        XCTAssertEqual(request.kind, .permission)
        XCTAssertEqual(request.scope, ["/work/rpc"])
        XCTAssertNil(try reviews.insert(frame, session: session, turnID: "turn-1", dialect: .codex))
        let changed: JSON = ["id": .int(41), "method": "item/commandExecution/requestApproval",
            "params": ["command": "rm -rf", "grantRoot": .string("/work/rpc"),
                        "availableDecisions": ["accept", "decline"]]]
        XCTAssertThrowsError(try reviews.insert(changed, session: session, turnID: "turn-1", dialect: .codex))
        var candidate = request
        candidate.title = "changed"
        XCTAssertThrowsError(try reviews.consume(candidate, answer: .decision("accept"))) { error in
            XCTAssertEqual(error as? ClientFailure, .stale)
        }
        let (peer, result) = try reviews.consume(request, answer: .decision("accept"))
        XCTAssertEqual(peer, .number(41))
        XCTAssertEqual(result["decision"], "accept")
    }

    func testACPPermissionAndSchemaAnswersAreValidated() throws {
        var reviews = RPCReviews()
        let permission: JSON = ["jsonrpc": "2.0", "id": "req-1", "method": "session/request_permission",
            "params": ["toolCall": ["title": "Shell"], "options": [
                ["kind": "allow_once", "optionId": "once", "name": "Allow once"],
                ["kind": "reject_once", "optionId": "reject", "name": "Reject"]]]]
        let request = try XCTUnwrap(reviews.insert(permission, session: session, turnID: nil, dialect: .acp))
        XCTAssertEqual(request.choices.map(\.id), ["once", "reject"])
        let (_, outcome) = try reviews.consume(request, answer: .decision("once"))
        XCTAssertEqual(outcome["outcome"]["outcome"], "selected")
        XCTAssertEqual(outcome["outcome"]["optionId"], "once")

        let elicitation: JSON = ["id": .string("e-1"), "method": "elicitation/create",
            "params": ["mode": "form", "message": "Need a name", "requestedSchema": [
                "type": "object", "properties": ["name": ["type": "string", "minLength": 2]],
                "required": ["name"], "additionalProperties": false]]]
        let form = try XCTUnwrap(reviews.insert(elicitation, session: session, turnID: "turn-2", dialect: .acp))
        let (_, accepted) = try reviews.consume(form, answer: .answers([["Lagoon"]]))
        XCTAssertEqual(accepted["action"], "accept")
        XCTAssertEqual(accepted["content"]["name"], "Lagoon")
    }

    func testACPTranscriptMergesTextAndKeepsToolStatus() throws {
        var transcript = ACPTranscript()
        let user = try transcript.apply(["sessionUpdate": "user_message_chunk", "messageId": "m-user",
                                         "content": ["type": "text", "text": "hello"]])
        XCTAssertEqual(user?.0.kind, .user)
        let first = try transcript.apply(["sessionUpdate": "agent_message_chunk", "messageId": "m-agent",
                                          "content": ["type": "text", "text": "hel"]])
        let second = try transcript.apply(["sessionUpdate": "agent_message_chunk", "messageId": "m-agent",
                                           "content": ["type": "text", "text": "lo"]])
        XCTAssertEqual(first?.1, false)
        XCTAssertEqual(second?.1, true)
        _ = try transcript.apply(["sessionUpdate": "tool_call", "toolCallId": "tool-1",
                                  "title": "Shell", "status": "running", "rawInput": ["command": "ls"]])
        _ = try transcript.apply(["sessionUpdate": "tool_call_update", "toolCallId": "tool-1",
                                  "status": "completed", "content": [["type": "text", "text": "ok"]]])
        let parts = try transcript.page(cursor: nil).parts
        XCTAssertEqual(parts.first(where: { $0.messageID == "m-agent" })?.text, "hello")
        XCTAssertEqual(parts.first(where: { $0.id == "tool:tool-1" })?.status, "completed")
    }
}
