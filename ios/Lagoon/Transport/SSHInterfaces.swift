import Foundation

/// The algorithm and OpenSSH SHA256 fingerprint form one trust decision.
struct SSHHostKey: Codable, Hashable, Sendable {
    let algorithm: String
    let fingerprint: String
}

/// Supplied from the private Keychain for one login. Never encode this into the device graph.
enum SSHAuthentication: Sendable, CustomStringConvertible {
    case password(String)
    case key(privateKey: String, passphrase: String?)
    case keyFirst(privateKey: String, passphrase: String?, password: String)
    case interactive

    var description: String { "SSHAuthentication(<private>)" }
}

struct SSHKeyboardPrompt: Sendable, Hashable {
    let text: String
    let echo: Bool
}

typealias SSHChallenge = @Sendable (_ instruction: String, _ prompts: [SSHKeyboardPrompt]) async throws -> [String]

struct SSHDiscovery: Codable, Sendable, Equatable {
    let commands: [String]
    let registrationPath: String?
    let openCodeRegistered: Bool
    let openCodeListening: Bool
}

struct SSHFile: Sendable, Equatable {
    let name: String
    let isDirectory: Bool
    let size: UInt64
}

struct SSHHTTPResponse: Sendable {
    let status: Int
    /// Lowercase names. The transport never follows redirects or uses a global cookie jar.
    let headers: [String: String]
    let body: Data
}

protocol SSHStream: Sendable {
    /// stdout bytes for exec, one complete text/binary message for WebSocket. A nil result means EOF.
    func read() async throws -> Data?
    func write(_ data: Data) async throws
    func close() async
}

protocol SSHHTTPClient: Sendable {
    func request(_ method: String, _ path: String, body: Data?, headers: [String: String]) async throws -> SSHHTTPResponse
    func events(_ path: String) async throws -> AsyncThrowingStream<Data, Error>
    func webSocket(_ path: String, headers: [String: String]) async throws -> any SSHStream
}

extension SSHHTTPClient {
    func request(_ method: String, _ path: String, body: Data? = nil) async throws -> SSHHTTPResponse {
        try await request(method, path, body: body, headers: [:])
    }

    func request(_ method: String, _ path: String, headers: [String: String]) async throws -> SSHHTTPResponse {
        try await request(method, path, body: nil, headers: headers)
    }

    func events() async throws -> AsyncThrowingStream<Data, Error> {
        try await events("/api/event")
    }

    func webSocket(_ path: String) async throws -> any SSHStream {
        try await webSocket(path, headers: [:])
    }

    func webSocket(_ path: String, headers: [String: String]) async throws -> any SSHStream {
        throw SSHTransportError.unsupported
    }
}

/// A single consumer's lifetime within a shared, authenticated physical device connection.
/// Closing it interrupts its own channels. Sibling harnesses retain their independent leases.
protocol SSHLease: Sendable {
    func close() async
    func stdio(_ command: String) async throws -> any SSHStream
    func exec(_ command: String) async throws -> Data
    func readFile(root: String, path: String, limit: Int) async throws -> Data
    func listFiles(root: String, path: String) async throws -> [SSHFile]
    func discover(registrationPath: String?) async throws -> SSHDiscovery
    func startOpenCode(restart: Bool) async throws
    func openCode(registrationPath: String?) async throws -> any SSHHTTPClient
    func http(port: Int, pid: Int, host: String, stateDirectory: String) throws -> any SSHHTTPClient
}

extension SSHLease {
    func discover() async throws -> SSHDiscovery { try await discover(registrationPath: nil) }
    func openCode() async throws -> any SSHHTTPClient { try await openCode(registrationPath: nil) }

    func http(port: Int, pid: Int, stateDirectory: String = ".lagoon-ssh-dsh") throws -> any SSHHTTPClient {
        try http(port: port, pid: pid, host: "127.0.0.1", stateDirectory: stateDirectory)
    }

    func http(port: Int, pid: Int, host: String) throws -> any SSHHTTPClient {
        try http(port: port, pid: pid, host: host, stateDirectory: ".lagoon-ssh-dsh")
    }
}

/// Classify failures without propagating shell output, endpoint addresses or credential material.
enum SSHTransportError: Error, Sendable, Equatable, LocalizedError {
    case invalidEndpoint
    case hostKeyMismatch(expected: SSHHostKey, actual: SSHHostKey)
    case authentication
    case challengeUnavailable
    case unavailable
    case closed
    case timedOut
    case commandFailed
    case tooLarge
    case unsupported
    case registration
    case listenerMismatch
    case proofUnavailable
    case serviceAuthentication
    case invalidResponse
    case invalidPath
    case busy

    var errorDescription: String? {
        switch self {
        case .invalidEndpoint: "Check the SSH address, port and username."
        case .hostKeyMismatch: "The SSH host key changed. Verify it before connecting again."
        case .authentication: "SSH authentication failed. Check the sign-in method and credentials."
        case .challengeUnavailable: "Interactive sign-in requires an active window."
        case .unavailable: "The SSH connection is unavailable."
        case .closed: "The SSH connection closed."
        case .timedOut: "The connection timed out."
        case .commandFailed: "The remote command failed."
        case .tooLarge: "The response exceeded the transfer limit. Refresh to reconcile."
        case .unsupported: "This operation is unavailable on this connection."
        case .registration: "Check the OpenCode 2.x service registration and permissions."
        case .listenerMismatch: "The registered process could not be verified on this connection."
        case .proofUnavailable: "Listener verification requires Python 3 and process information on the host."
        case .serviceAuthentication: "The service rejected the registered credentials."
        case .invalidResponse: "The service returned an invalid or incomplete response."
        case .invalidPath: "Choose a file inside the workspace."
        case .busy: "The connection is busy. Try again when a channel is available."
        }
    }
}
