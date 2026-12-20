import Foundation

/// All fields go into a public command argument. Keep passwords and cookies in the client only.
struct SSHServiceTarget: Encodable, Sendable {
    let kind: String
    let host: String
    let port: Int
    let pid: Int
    var path: String?
    var version: String?
    var id: String?
    var identity: [String]?
    var state: String?

    var authority: String { (host == "::1" ? "[::1]" : host) + ":" + String(port) }

    func validate() throws {
        guard host == "127.0.0.1" || host == "::1",
              (1...65535).contains(port), (1...Int(Int32.max)).contains(pid)
        else { throw SSHTransportError.registration }
        switch kind {
        case "opencode":
            guard let path, path.hasPrefix("/"), SSHWorkspace.valid(path),
                  let identity, identity.count == 4, state == nil
            else { throw SSHTransportError.registration }
        case "dsh":
            guard [".lagoon-ssh-dsh", ".dsh-app-remote"].contains(state), path == nil, host == "127.0.0.1"
            else { throw SSHTransportError.registration }
        default: throw SSHTransportError.registration
        }
    }

    /// A successful handshake licenses exactly this stream. Reconnecting even to the same port
    /// requires a fresh check. Unexpected bytes, a banner and a second line all fail closed.
    func verifiedStream(on lease: any SSHLease) async throws -> any SSHStream {
        try validate()
        let command = try SSHRemote.command(SSHRemote.proof, self)
        let stream = try await lease.stdio(command)
        do {
            try await withSSHDeadline(.seconds(12)) {
                var reply = Data()
                while let bytes = try await stream.read() {
                    guard reply.count + bytes.count <= 128 else { throw SSHTransportError.listenerMismatch }
                    reply.append(bytes)
                    if reply.contains(10) {
                        switch String(decoding: reply, as: UTF8.self) {
                        case "LAGOON_SOCKET_READY_V1\n": return
                        case "LAGOON_SOCKET_UNAVAILABLE_V1\n": throw SSHTransportError.unavailable
                        case "LAGOON_SOCKET_UNSUPPORTED_V1\n": throw SSHTransportError.proofUnavailable
                        default: throw SSHTransportError.listenerMismatch
                        }
                    }
                }
                throw SSHTransportError.proofUnavailable
            }
            try Task.checkCancellation()
            return stream
        } catch {
            await stream.close()
            throw error
        }
    }
}

private struct ServiceQuery: Encodable {
    let path: String
    let attach: Bool
}

private struct ServiceRegistration: Decodable {
    let path: String
    let host: String
    let port: Int
    let pid: Int
    let version: String?
    let id: String?
    let password: String?
    let identity: [String]

    var target: SSHServiceTarget {
        SSHServiceTarget(kind: "opencode", host: host, port: port, pid: pid, path: path,
                         version: version, id: id, identity: identity)
    }
}

private struct ServiceRecord: Decodable {
    let registration: ServiceRegistration?
}

private struct ServiceInfo: Decodable {
    let pid: Int
    let version: String
}

extension SSHDeviceLease {
    private func registration(_ path: String?, attach: Bool) async throws -> Data {
        if let path, !path.hasPrefix("/") || !SSHWorkspace.valid(path) { throw SSHTransportError.registration }
        let command = try SSHRemote.command(SSHRemote.discover, ServiceQuery(path: path ?? "", attach: attach))
        let data = try await exec(command)
        guard data.count <= 96 * 1024 else { throw SSHTransportError.tooLarge }
        return data
    }

    func discover(registrationPath: String?) async throws -> SSHDiscovery {
        let data = try await registration(registrationPath, attach: false)
        guard let record = try? JSONDecoder().decode(SSHDiscovery.self, from: data) else {
            throw SSHTransportError.invalidResponse
        }
        return record
    }

    func openCode(registrationPath: String?) async throws -> any SSHHTTPClient {
        let data = try await registration(registrationPath, attach: true)
        guard let record = try? JSONDecoder().decode(ServiceRecord.self, from: data).registration,
              registrationPath == nil || registrationPath == record.path
        else { throw SSHTransportError.registration }
        try record.target.validate()
        let client = SSHServiceClient(lease: self, target: record.target, password: record.password)
        let info = try await client.request("GET", "/api/info")
        guard info.status != 401, info.status != 403 else { throw SSHTransportError.serviceAuthentication }
        guard info.status == 200, let service = try? JSONDecoder().decode(ServiceInfo.self, from: info.body),
              service.pid == record.pid, record.version == nil || record.version == service.version,
              service.version.hasPrefix("2.") || service.version.hasPrefix("v2.")
        else { throw SSHTransportError.registration }
        // /api/info may be public. A protected route must confirm admission before any writes.
        let protected = try await client.request("GET", "/api/session/active")
        guard protected.status != 401, protected.status != 403 else { throw SSHTransportError.serviceAuthentication }
        guard protected.status == 200,
              let envelope = try? JSONSerialization.jsonObject(with: protected.body) as? [String: Any],
              envelope["data"] is [String: Any] else { throw SSHTransportError.invalidResponse }
        return client
    }

    func startOpenCode(restart: Bool) async throws {
        // The caller exposes this only on the default slot. Always re-attach through registration.
        let action = restart ? "restart" : "start"
        _ = try await exec("""
            case "$(opencode --version 2>/dev/null | head -n 1)" in
              2.*|v2.*|"opencode 2."*) exec opencode service \(action) >/dev/null ;;
              *) exit 64 ;;
            esac
            """)
    }

    func http(port: Int, pid: Int, host: String, stateDirectory: String) throws -> any SSHHTTPClient {
        let target = SSHServiceTarget(kind: "dsh", host: host, port: port, pid: pid, state: stateDirectory)
        try target.validate()
        return SSHServiceClient(lease: self, target: target, password: nil)
    }
}
