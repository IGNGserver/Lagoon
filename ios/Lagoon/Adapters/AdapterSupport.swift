import Foundation

/// Creation happens only after explicit device/Harness selection and SSH authentication.
/// The device pool retains ownership of the lease across this client's lifetime.
enum AdditionalHarnesses {
    static func connect(_ harness: DeviceHarness, lease: any SSHLease) async throws -> any HarnessClient {
        guard harness.enabled else { throw ClientFailure.unavailable }
        try Task.checkCancellation()
        switch harness.protocolKind {
        case .codex:
            let stream = try await lease.stdio("exec codex app-server --listen stdio://")
            return try await CodexClient.connect(stream)
        case .openCodeACP, .antigravity:
            let agy = harness.protocolKind == .antigravity
            let stream = try await lease.stdio(agy ? "exec agy acp" : "exec opencode acp")
            return try await ACPClient.connect(stream, lease: lease, antigravity: agy)
        case .dsh:
            return try await DSHClient.connect(harness, lease: lease)
        case .native:
            throw ClientFailure.unsupported
        }
    }
}

/// Bounded, single-consumer handoff to the process-wide reducer. Losing any event
/// invalidates this entire generation. The owner will reconnect and reconcile.
struct AdapterEvents: Sendable {
    private let channel = AsyncThrowingStream<HarnessEvent, Error>.makeStream(bufferingPolicy: .bufferingOldest(256))
    private var taken = false
    private(set) var closed = false

    mutating func stream() throws -> AsyncThrowingStream<HarnessEvent, Error> {
        guard !taken, !closed else { throw ClientFailure.disconnected }
        taken = true
        return channel.stream
    }

    mutating func emit(_ event: HarnessEvent) throws {
        guard !closed else { throw ClientFailure.disconnected }
        guard case .enqueued = channel.continuation.yield(event) else {
            finish(AdapterError.overloaded)
            throw AdapterError.overloaded
        }
    }

    mutating func finish(_ error: Error? = nil) {
        guard !closed else { return }
        closed = true
        channel.continuation.finish(throwing: error)
    }
}

extension JSON {
    var display: String {
        if let string { return string }
        guard self != .null, let data = try? encoded() else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    func requireID() throws -> String {
        guard let string, !string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              string.utf8.count <= 1024, !string.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        else { throw AdapterError.malformed }
        return string
    }

    func objects(maximum: Int = 10_000) throws -> [JSON] {
        guard let array, array.count <= maximum, array.allSatisfy({ $0.object != nil }) else {
            throw AdapterError.malformed
        }
        return array
    }

    var remoteDate: Date? {
        if let value = int, value > 0 {
            return Date(timeIntervalSince1970: value > 9_999_999_999 ? Double(value) / 1000 : Double(value))
        }
        guard let string else { return nil }
        let format = ISO8601DateFormatter()
        format.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return format.date(from: string) ?? ISO8601DateFormatter().date(from: string)
    }

    func nextCursor() throws -> String? {
        if self == .null || self == "" { return nil }
        guard let string, string.utf8.count <= 8192 else { throw AdapterError.malformed }
        return string
    }
}

enum AgentInput {
    static func directory(_ value: String) throws -> String {
        guard value.hasPrefix("/"), value.utf8.count <= 4096,
              !value.split(separator: "/").contains(".."),
              !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        else { throw AdapterError.directory }
        return value
    }

    static func fileReference(_ path: String, directory: String) throws -> String {
        let root = try self.directory(directory)
        guard !path.hasPrefix("/"), path.utf8.count <= 4096,
              !path.split(separator: "/", omittingEmptySubsequences: false).contains(where: { ["", ".", ".."].contains($0) }),
              !path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        else { throw ClientFailure.invalidInput }
        var uri = URLComponents()
        uri.scheme = "file"
        uri.host = ""
        uri.path = root + (root.hasSuffix("/") ? "" : "/") + path
        guard let url = uri.string else { throw ClientFailure.invalidInput }
        return url
    }

    static func validate(_ prompt: Prompt, acceptsTextFiles: Bool = false) throws {
        guard !prompt.id.isEmpty, prompt.id.utf8.count <= 1024,
              prompt.text.utf8.count <= 1024 * 1024, prompt.attachments.count <= 4,
              prompt.references.count <= 128,
              !prompt.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                !prompt.attachments.isEmpty || !prompt.references.isEmpty || prompt.command != nil
        else { throw ClientFailure.invalidInput }
        var remaining = 20 * 1024 * 1024
        for file in prompt.attachments {
            guard !file.data.isEmpty, file.data.count <= min(remaining, 8 * 1024 * 1024) else {
                throw ClientFailure.tooLarge
            }
            remaining -= file.data.count
            let image = ["image/png", "image/jpeg", "image/webp", "image/gif"].contains(file.mime)
            guard image || (acceptsTextFiles && file.mime.hasPrefix("text/") && String(data: file.data, encoding: .utf8) != nil)
            else { throw ClientFailure.unsupported }
        }
    }

    static func workspace(_ path: String) -> Workspace {
        Workspace(id: path, directory: path, name: path.split(separator: "/").last.map(String.init) ?? path)
    }

    /// Traverse read-only pages with opaque cursors. No truncated response is a complete inventory.
    static func catalog(_ client: any HarnessClient) async throws -> [Workspace] {
        var cursor: String?
        var seen = Set<String>()
        var paths = Set<String>()
        repeat {
            let page = try await client.sessions(cursor: cursor)
            paths.formUnion(page.sessions.map(\.directory))
            cursor = page.cursor
            if let cursor, !seen.insert(cursor).inserted || seen.count > 100 { throw AdapterError.malformed }
        } while cursor != nil
        return paths.sorted().map(workspace)
    }
}
