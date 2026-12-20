import Foundation
import XCTest
@testable import Lagoon

private actor ScriptedPipe: SSHStream {
    private var chunks: [Data]
    private(set) var writes = [Data]()
    private(set) var closed = false

    init(_ chunks: [Data]) { self.chunks = chunks }

    func read() -> Data? { chunks.isEmpty || closed ? nil : chunks.removeFirst() }
    func write(_ data: Data) { writes.append(data) }
    func close() { closed = true }
}

private struct ScriptedLease: SSHLease {
    let pipe: ScriptedPipe
    func close() async { await pipe.close() }
    func stdio(_ command: String) async throws -> any SSHStream {
        guard !command.contains("synthetic-credential") else { throw SSHTransportError.invalidPath }
        return pipe
    }
    func exec(_ command: String) async throws -> Data { throw SSHTransportError.unsupported }
    func readFile(root: String, path: String, limit: Int) async throws -> Data { throw SSHTransportError.unsupported }
    func listFiles(root: String, path: String) async throws -> [SSHFile] { throw SSHTransportError.unsupported }
    func discover(registrationPath: String?) async throws -> SSHDiscovery { throw SSHTransportError.unsupported }
    func startOpenCode(restart: Bool) async throws { throw SSHTransportError.unsupported }
    func openCode(registrationPath: String?) async throws -> any SSHHTTPClient { throw SSHTransportError.unsupported }
    func http(port: Int, pid: Int, host: String, stateDirectory: String) throws -> any SSHHTTPClient {
        throw SSHTransportError.unsupported
    }
}

final class SSHProtocolTests: XCTestCase, @unchecked Sendable {
    private var target: SSHServiceTarget {
        SSHServiceTarget(kind: "opencode", host: "127.0.0.1", port: 4321, pid: 42,
                         path: "/fixture/service.json", identity: ["1", "2", "3", "4"])
    }

    private func client(_ pipe: ScriptedPipe) -> SSHServiceClient {
        SSHServiceClient(lease: ScriptedLease(pipe: pipe), target: target, password: "synthetic-credential")
    }

    func testProofFailureNeverSendsCredentialsOrHTTP() async throws {
        for proof in ["", "READY\n", "LAGOON_SOCKET_UNSUPPORTED_V1\n", "LAGOON_SOCKET_UNVERIFIED_V1\n",
                      "LAGOON_SOCKET_READY_V1\nextra", "banner\nLAGOON_SOCKET_READY_V1\n",
                      String(repeating: "?", count: 130)] {
            let pipe = ScriptedPipe([Data(proof.utf8)])
            do {
                _ = try await client(pipe).request("GET", "/api/session")
                XCTFail("An unverified socket must be discarded")
            } catch SSHTransportError.listenerMismatch {
            } catch SSHTransportError.proofUnavailable {}
            let writes = await pipe.writes
            let closed = await pipe.closed
            XCTAssertTrue(writes.isEmpty)
            XCTAssertTrue(closed)
        }
    }

    func testInvalidAuthorityHeadersAndPathsCannotLeaveTheChannel() async throws {
        for host in ["example.org", "127.0.0.1.evil", "0.0.0.0", "::ffff:127.0.0.1"] {
            let endpoint = SSHServiceTarget(kind: "opencode", host: host, port: target.port, pid: target.pid,
                                            path: target.path, identity: target.identity)
            XCTAssertThrowsError(try endpoint.validate())
        }
        let pipe = ScriptedPipe([Data("LAGOON_SOCKET_READY_V1\n".utf8)])
        for path in ["https://example.org/", "//example.org/", "/api/info\r\nX: 1", "/api#frag", "/x\\y"] {
            do {
                _ = try await client(pipe).request("GET", path)
                XCTFail("Path unexpectedly allowed")
            } catch SSHTransportError.invalidPath {}
        }
        for field in ["Host", "Authorization", "Cookie", "Content-Length", "Transfer-Encoding", "Origin", "Connection"] {
            do {
                _ = try await client(pipe).request("GET", "/", headers: [field: "1"])
                XCTFail("Caller must not override transport headers")
            } catch SSHTransportError.invalidPath {}
        }
        let writes = await pipe.writes
        XCTAssertTrue(writes.isEmpty)
    }

    func testFragmentedProofAndResponseUseOneSocketAndNeverFollowRedirects() async throws {
        let pipe = ScriptedPipe([
            Data("LAGOON_SOCKET_".utf8), Data("READY_V1\n".utf8),
            Data("HTTP/1.1 302 Found\r\nLocation: https://example.org/\r\n".utf8),
            Data("Content-Length: 3\r\n\r\nabc".utf8)
        ])
        let result = try await client(pipe).request("GET", "/api/session/active")
        XCTAssertEqual(result.status, 302)
        XCTAssertEqual(result.headers["location"], "https://example.org/")
        XCTAssertEqual(result.body, Data("abc".utf8))
        let request = await pipe.writes.reduce(Data(), +)
        let headers = String(decoding: request, as: UTF8.self)
        XCTAssertTrue(headers.hasPrefix("GET /api/session/active HTTP/1.1\r\n"))
        XCTAssertTrue(headers.contains("Authorization: Basic "))
        XCTAssertFalse(headers.contains("example.org"))
        XCTAssertFalse(headers.contains("synthetic-credential"))
    }

    func testTruncatedEnvelopeIsNotSuccess() async throws {
        let pipe = ScriptedPipe([Data("LAGOON_SOCKET_READY_V1\n".utf8),
                                 Data("HTTP/1.1 200 OK\r\nContent-Length: 7\r\n\r\nabc".utf8)])
        do {
            _ = try await client(pipe).request("GET", "/")
            XCTFail("Partial response accepted")
        } catch SSHTransportError.invalidResponse {}
    }

    func testBoundedServerEventsPreserveMultilineUTF8AndOrder() throws {
        var parser = SSHServerEvents()
        var values = [Data]()
        let input = "\u{feff}: ready\r\n\r\ndata: 江\r\ndata: 🪷\r\n\r\ndata: second\n\ndata: partial"
        for byte in input.utf8 {
            try parser.feed(Data([byte])) { values.append($0) }
        }
        XCTAssertEqual(values, [Data("江\n🪷".utf8), Data("second".utf8)])
        XCTAssertThrowsError(try parser.feed(Data(repeating: 0x61, count: 512 * 1024)) { _ in })
        var invalid = SSHServerEvents()
        XCTAssertThrowsError(try invalid.feed(Data("data: ".utf8) + Data([255, 10, 10])) { _ in })
    }

    func testWebSocketFragmentsAndInterleavedPing() async throws {
        let stream = ScriptedPipe([Data([0x01, 0x02, 0x68]), Data([0x69, 0x89, 0x01, 0x78]),
                                   Data([0x80, 0x01, 0x21])])
        let socket = try await SSHWebSocket(stream: stream, leftover: nil)
        let message = try await socket.read()
        XCTAssertEqual(message, Data("hi!".utf8))
        try await socket.write(Data("OK".utf8))
        let packets = await stream.writes
        XCTAssertEqual(packets.map { $0.first }, [0x8a, 0x81])
        XCTAssertTrue(packets.allSatisfy { $0.count >= 6 && $0[1] & 0x80 != 0 })
        await socket.close()
    }

    func testWorkspaceBoundaryDoesNotMatchSiblingOrUnicodeAlias() throws {
        XCTAssertEqual(try SSHWorkspace.resolve(root: "/work", path: "a/b"), "/work/a/b")
        for name in ["../secret", "a/../secret", "/work-other/a", "/work\u{0}/x"] {
            XCTAssertThrowsError(try SSHWorkspace.resolve(root: "/work", path: name))
        }
        XCTAssertFalse(SSHWorkspace.contains(root: "/\u{e9}", path: "/e\u{301}/secret"))
        XCTAssertTrue(SSHWorkspace.contains(root: "/", path: "/source"))
    }
}
