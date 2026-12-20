import Foundation

/// Keep the numeric and string namespaces separate when a peer reuses an ID.
enum PeerID: Hashable, Sendable {
    case number(Int64)
    case string(String)

    init(_ value: JSON) throws {
        switch value {
        case .int(let id): self = .number(id)
        case .string(let id) where !id.isEmpty && id.utf8.count <= 512: self = .string(id)
        default: throw AdapterError.malformed
        }
    }

    var json: JSON {
        switch self {
        case .number(let id): .int(id)
        case .string(let id): .string(id)
        }
    }
}

/// Messages can contain secrets. Report a local category instead of logging wire data.
enum AdapterError: Error, Equatable, LocalizedError {
    case disconnected, timeout, overloaded, malformed, stale, unsupported, login, directory, dshLaunch
    case rpc(Int64)

    var errorDescription: String? {
        switch self {
        case .disconnected: "The SSH channel closed. Reconnect and check the session."
        case .timeout: "The host did not respond. Check the result before trying again."
        case .overloaded: "The stream exceeded its limit. Reconnect to refresh the session."
        case .malformed: "The host returned an invalid response."
        case .stale: "This operation no longer matches the current session. Refresh to continue."
        case .unsupported: "This action is unavailable through the connected agent."
        case .login: "Sign in to the agent on the SSH host, then reconnect."
        case .directory: "Choose an existing absolute directory on the SSH host."
        case .dshLaunch: "Check the DSH installation, launch settings and managed instance on the host."
        case .rpc: "The agent rejected this request. Check its settings on the host."
        }
    }
}

/// Frame writes must never interleave, including when the SSH implementation suspends mid-write.
actor FrameWriter {
    private let pipe: any SSHStream
    private var tail: Task<Void, Error>?
    private var pendingBytes = 0
    private var count = 0
    private var closed = false

    init(_ pipe: any SSHStream) {
        self.pipe = pipe
    }

    func send(_ bytes: Data) async throws {
        try Task.checkCancellation()
        guard !closed else { throw AdapterError.disconnected }
        guard count < 64, bytes.count <= 32 * 1024 * 1024 - pendingBytes else { throw AdapterError.overloaded }
        count += 1
        pendingBytes += bytes.count
        let task = Task { [tail, pipe] in
            try await tail?.value
            try Task.checkCancellation()
            guard !closed else { throw AdapterError.disconnected }
            try await pipe.write(bytes)
        }
        tail = task
        defer {
            count -= 1
            pendingBytes -= bytes.count
            if count == 0 { tail = nil }
        }
        try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    func close() async {
        guard !closed else { return }
        closed = true
        tail?.cancel()
        await pipe.close()
    }
}

/// One reader per non-PTY exec. Awaiting each delivery preserves the replay/response
/// barrier for ACP session/load and the order of turn, tool and decision events.
actor StdioRPC {
    typealias Handler = @Sendable (JSON) async throws -> Void
    typealias Completion = @Sendable (Result<JSON, Error>) async -> Void

    private struct Pending {
        let complete: Completion
        let deadline: Task<Void, Never>
    }

    private let pipe: any SSHStream
    private let writer: FrameWriter
    private let acp: Bool
    private var reader: Task<Void, Never>?
    private var disconnected: (@Sendable () async -> Void)?
    private var closed = false
    private var pending: [Int64: Pending] = [:]
    private var sequence: Int64 = 0

    init(pipe: any SSHStream, acp: Bool) {
        self.pipe = pipe
        writer = FrameWriter(pipe)
        self.acp = acp
    }

    func start(events: @escaping Handler, disconnected: @escaping @Sendable () async -> Void) throws {
        guard !closed, reader == nil else { throw AdapterError.disconnected }
        self.disconnected = disconnected
        reader = Task { [weak self, pipe] in
            var line = Data()
            do {
                while let data = try await pipe.read() {
                    try Task.checkCancellation()
                    var slice = data[...]
                    while !slice.isEmpty {
                        let end = slice.firstIndex(of: 10) ?? slice.endIndex
                        guard line.count + (end - slice.startIndex) <= 32 * 1024 * 1024 else {
                            throw AdapterError.overloaded
                        }
                        line.append(contentsOf: slice[..<end])
                        if end == slice.endIndex { break }
                        guard let self else { return }
                        let frame = try JSON(data: line)
                        line.removeAll(keepingCapacity: line.count <= 65_536)
                        try await self.receive(frame, events: events)
                        slice = slice[slice.index(after: end)...]
                    }
                }
            } catch {
                // Never include invalid frames or remote stderr in a diagnostic.
            }
            await self?.close()
        }
    }

    private func receive(_ frame: JSON, events: Handler) async throws {
        guard !closed, frame.object != nil else { throw AdapterError.malformed }
        if acp, frame["jsonrpc"].string != "2.0" { throw AdapterError.malformed }
        if let method = frame["method"].string {
            guard !method.isEmpty, method.utf8.count <= 256 else { throw AdapterError.malformed }
            try await events(frame)
            return
        }
        guard case .int(let id) = frame["id"] else { throw AdapterError.malformed }
        guard let pending = pending.removeValue(forKey: id) else { return }
        pending.deadline.cancel()
        let result = frame["result"]
        if let code = frame["error"]["code"].int {
            await pending.complete(.failure(AdapterError.rpc(code)))
        } else if result.object != nil {
            await pending.complete(.success(result))
        } else {
            await pending.complete(.failure(AdapterError.malformed))
            throw AdapterError.malformed
        }
    }

    func call(_ method: String, _ params: JSON = [:], timeout: Duration = .seconds(60)) async throws -> JSON {
        let (stream, continuation) = AsyncThrowingStream<JSON, Error>.makeStream(bufferingPolicy: .bufferingOldest(1))
        let id = try await begin(method, params, timeout: timeout) { result in
            continuation.yield(with: result)
            continuation.finish()
        }
        defer { pending.removeValue(forKey: id)?.deadline.cancel() }
        for try await result in stream { return result }
        try Task.checkCancellation()
        throw AdapterError.disconnected
    }

    /// ACP replies to session/prompt at the *end* of the turn. Return after
    /// the write while retaining the response callback for terminal evidence.
    @discardableResult
    func begin(
        _ method: String, _ params: JSON, timeout: Duration, completion: @escaping Completion
    ) async throws -> Int64 {
        try Task.checkCancellation()
        guard !closed, reader != nil else { throw AdapterError.disconnected }
        guard pending.count < 64 else { throw AdapterError.overloaded }
        sequence += 1
        let id = sequence
        let timer = Task { [weak self] in
            do { try await Task.sleep(for: timeout) } catch { return }
            await self?.expire(id)
        }
        pending[id] = Pending(complete: completion, deadline: timer)
        do {
            try await send(["method": .string(method), "params": params, "id": .int(id)])
            return id
        } catch {
            pending.removeValue(forKey: id)?.deadline.cancel()
            await close()
            throw error
        }
    }

    private func expire(_ id: Int64) async {
        guard let item = pending.removeValue(forKey: id) else { return }
        await item.complete(.failure(AdapterError.timeout))
        await close()
    }

    func notify(_ method: String, _ params: JSON) async throws {
        try await send(["method": .string(method), "params": params])
    }

    func respond(_ id: PeerID, _ result: JSON) async throws {
        try await send(["id": id.json, "result": result])
    }

    func unsupported(_ id: PeerID) async throws {
        try await send(["id": id.json, "error": ["code": -32601, "message": "Unsupported client method"]])
    }

    private func send(_ frame: [String: JSON]) async throws {
        guard !closed else { throw AdapterError.disconnected }
        var frame = frame
        if acp { frame["jsonrpc"] = "2.0" }
        var bytes = try JSON.object(frame).encoded()
        bytes.append(10)
        do {
            try await writer.send(bytes)
            guard !closed else { throw AdapterError.disconnected }
        } catch {
            await close()
            throw error
        }
    }

    func close() async {
        guard !closed else { return }
        closed = true
        reader?.cancel()
        reader = nil
        let outstanding = pending
        pending.removeAll()
        for item in outstanding.values {
            item.deadline.cancel()
            await item.complete(.failure(AdapterError.disconnected))
        }
        await disconnected?()
        disconnected = nil
        await writer.close()
    }
}
