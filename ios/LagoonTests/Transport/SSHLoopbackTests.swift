import Foundation
import XCTest
@testable import Lagoon

/// The fixture exists only in the test bundle. Missing input is a failure on both simulator jobs.
final class SSHLoopbackTests: XCTestCase, @unchecked Sendable {
    private struct Fixture: Decodable, Sendable {
        let host: String
        let port: Int
        let username: String
        let password: String
        let algorithm: String
        let fingerprint: String
        let registrationPath: String

        var pin: SSHHostKey { SSHHostKey(algorithm: algorithm, fingerprint: fingerprint) }

        func lease(_ pool: SSHTransportPool, key: SSHHostKey? = nil) async throws -> any SSHLease {
            try await pool.lease(deviceID: "disposable", host: host, port: port, username: username,
                                 hostKey: key ?? pin, credentialID: "fixture", authentication: .password(password))
        }
    }

    func testSSHOpenCode() async throws {
        #if os(Linux)
        let path = try XCTUnwrap(ProcessInfo.processInfo.environment["LAGOON_LOOPBACK_PATH"])
        let url = URL(fileURLWithPath: path)
        #else
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "Loopback", withExtension: "json"))
        #endif
        let settings = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: url))
        guard settings.host == "127.0.0.1" else { return XCTFail("The SSH fixture must be isolated on loopback") }
        let pool = SSHTransportPool()
        do {
            let inspected = try await pool.inspect(host: settings.host, port: settings.port)
            XCTAssertEqual(inspected, settings.pin)
            let wrong = SSHHostKey(algorithm: "different", fingerprint: inspected.fingerprint)
            do {
                _ = try await settings.lease(pool, key: wrong)
                XCTFail("A changed algorithm must stop authentication")
            } catch SSHTransportError.hostKeyMismatch(let expected, let actual) {
                XCTAssertEqual(expected, wrong)
                XCTAssertEqual(actual, settings.pin)
            }

            async let first = settings.lease(pool)
            async let second = settings.lease(pool)
            let (control, monitor) = try await (first, second)
            let controlSession = try XCTUnwrap(control as? SSHDeviceLease)
            let monitorSession = try XCTUnwrap(monitor as? SSHDeviceLease)
            XCTAssertTrue(controlSession.connection === monitorSession.connection)
            let hello = try await control.exec("printf 'hello'")
            XCTAssertEqual(hello, Data("hello".utf8))

            let root = URL(fileURLWithPath: settings.registrationPath)
                .deletingLastPathComponent().appendingPathComponent("workspace").path
            let listing = try await control.listFiles(root: root, path: "")
            XCTAssertEqual(listing.map(\.name), ["hello.txt"])
            let bytes = try await control.readFile(root: root, path: "hello.txt", limit: 5)
            XCTAssertEqual(bytes, hello)
            do {
                _ = try await control.readFile(root: root, path: "../service.json", limit: 5)
                XCTFail("Parent traversal must fail locally")
            } catch SSHTransportError.invalidPath {}
            do {
                _ = try await control.readFile(root: root, path: "hello.txt", limit: 4)
                XCTFail("The transfer limit must be enforced")
            } catch SSHTransportError.tooLarge {}

            let observation = try await control.discover()
            XCTAssertTrue(observation.openCodeRegistered)
            XCTAssertTrue(observation.openCodeListening)

            let client = try await monitor.openCode(registrationPath: settings.registrationPath)
            let service = try XCTUnwrap(client as? SSHServiceClient)
            var stale = service.target
            stale.id = UUID().uuidString
            do {
                let denied = try await stale.verifiedStream(on: control)
                await denied.close()
                XCTFail("A stale registration must not receive a ready stream")
            } catch SSHTransportError.listenerMismatch {}

            // The server is waiting for a request. Expire a suspended read on this lease and
            // prove that a sibling lease can still open channels on the physical connection.
            let idle = try await service.target.verifiedStream(on: control)
            do {
                _ = try await withSSHDeadline(.milliseconds(150)) { try await idle.read() }
                XCTFail("An idle read must respect cancellation")
            } catch SSHTransportError.timedOut {}
            await idle.close()
            await control.close()
            do {
                _ = try await control.exec("printf 'hello'")
                XCTFail("Retired leases must reject new work")
            } catch SSHTransportError.closed {}

            let native = OpenCodeClient(client)
            let features = await native.capabilities()
            XCTAssertTrue(features.contains(.changes))
            let events = try await native.events()
            async let active = client.request("GET", "/api/session/active")
            async let listingTask = native.sessions(cursor: nil)
            let (response, catalog) = try await (active, listingTask)
            XCTAssertEqual(response.status, 200)
            let session = try XCTUnwrap(catalog.sessions.first)
            XCTAssertEqual(session.id, "ses_fixture")
            _ = try await native.send(Prompt(id: "msg_transport", text: "Review fixture"), to: session)
            let (text, review) = try await withSSHDeadline(.seconds(12)) {
                var text = ""
                for try await event in events {
                    switch event {
                    case .part(_, let part, true): text += part.text
                    case .review(let request): return (text, request)
                    default: break
                    }
                }
                throw SSHTransportError.invalidResponse
            }
            XCTAssertEqual(text, "Preview ready")
            XCTAssertEqual(review.id, "per_fixture")
            let diff = try await native.changes(session)
            XCTAssertEqual(diff.first?.path, "plan.swift")
            try await native.reply(review, answer: .decision("once"))
            do {
                try await native.reply(review, answer: .decision("once"))
                XCTFail("A stale review must never be repeated")
            } catch ClientFailure.stale {}
            let final = try await native.history(session, cursor: nil)
            XCTAssertTrue(final.parts.contains { $0.text == "Fixture complete" })
            await native.close()
            await monitor.close()
            await pool.disconnectAll()
        } catch {
            await pool.disconnectAll()
            throw error
        }
    }
}
