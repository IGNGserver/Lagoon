import Foundation

/// Exactly one physical mux per authenticated browser/API peer. Each logical
/// stream gets a distinct server ID and deadline for the first complete item.
actor DSHMux {
    typealias Observer = @Sendable (JSON) async throws -> Void
    typealias End = @Sendable () async -> Void

    private struct Channel {
        let observer: Observer
        let ended: End
        var first: AsyncThrowingStream<JSON, Error>.Continuation?
        let deadline: Task<Void, Never>
    }

    private let pipe: any SSHStream
    private let writer: FrameWriter
    private var channels: [String: Channel] = [:]
    private var closed = false
    private var reader: Task<Void, Never>?

    init(_ socket: any SSHStream) {
        pipe = socket
        writer = FrameWriter(socket)
    }

    func start() throws {
        guard reader == nil, !closed else { throw ClientFailure.disconnected }
        reader = Task { [weak self, pipe] in
            do {
                while let data = try await pipe.read() {
                    try Task.checkCancellation()
                    guard data.count <= 16 * 1024 * 1024 else { throw AdapterError.overloaded }
                    try await self?.receive(JSON(data: data))
                }
            } catch {
                // Losing the physical peer invalidates all attached control routes.
            }
            await self?.close()
        }
    }

    /// Subscribe before sending. Inline observers must not wait for a later frame.
    @discardableResult
    func open(_ endpoint: String, _ args: JSON, id: String,
              observer: @escaping Observer, ended: @escaping End) async throws -> JSON {
        guard !closed, reader != nil else { throw ClientFailure.disconnected }
        guard channels.count < 28, channels[id] == nil else { throw AdapterError.overloaded }
        let frame: JSON = ["type": "open", "streamId": .string(id), "endpoint": .string(endpoint), "payload": ["args": args]]
        let (stream, first) = AsyncThrowingStream<JSON, Error>.makeStream(bufferingPolicy: .bufferingOldest(1))
        let timer = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(20)) } catch { return }
            await self?.expire(id)
        }
        channels[id] = Channel(observer: observer, ended: ended, first: first, deadline: timer)
        do {
            try await writer.send(frame.encoded())
            for try await item in stream {
                try Task.checkCancellation()
                return item
            }
            try Task.checkCancellation()
            throw ClientFailure.disconnected
        } catch {
            await cancel(id)
            throw error
        }
    }

    /// Register a long-lived route without waiting for its first item. Cancellation of
    /// the returned task should call `cancel(id)` so timed claims are released.
    func subscribe(_ endpoint: String, _ args: JSON, id: String,
                   observer: @escaping Observer, ended: @escaping End) async throws {
        guard !closed, reader != nil else { throw ClientFailure.disconnected }
        guard channels.count < 28, channels[id] == nil else { throw AdapterError.overloaded }
        let timer = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(3600)) } catch { return }
            await self?.expire(id)
        }
        channels[id] = Channel(observer: observer, ended: ended, first: nil, deadline: timer)
        let frame: JSON = ["type": "open", "streamId": .string(id), "endpoint": .string(endpoint), "payload": ["args": args]]
        do {
            try await writer.send(frame.encoded())
        } catch {
            await cancel(id)
            throw error
        }
    }

    func first(_ endpoint: String, _ args: JSON) async throws -> JSON {
        let id = UUID().uuidString
        let item = try await open(endpoint, args, id: id, observer: { _ in }, ended: {})
        await cancel(id)
        return item
    }

    private func expire(_ id: String) async {
        guard channels[id]?.first != nil else { return }
        await stop(id, error: AdapterError.timeout, notify: false, cancel: true)
    }

    private func receive(_ frame: JSON) async throws {
        guard !closed else { return }
        let id = try frame["streamId"].requireID()
        guard let channel = channels[id] else { return } // a late item from a cancelled stream
        switch frame["type"] {
        case "item":
            do {
                guard frame["value"].object != nil else { throw AdapterError.malformed }
                try await channel.observer(frame["value"])
                if let first = channels[id]?.first {
                    channels[id]?.first = nil
                    channel.deadline.cancel()
                    first.yield(frame["value"])
                    first.finish()
                }
            } catch {
                await stop(id, error: error, notify: true, cancel: true)
            }
        case "end":
            await stop(id, error: ClientFailure.disconnected, notify: true)
        case "error":
            await stop(id, error: DSHGateway.failure(frame["error"]["code"].text), notify: true)
        default: throw AdapterError.malformed
        }
    }

    func cancel(_ id: String) async {
        await stop(id, error: CancellationError(), notify: false, cancel: true)
    }

    private func stop(_ id: String, error: Error, notify: Bool, cancel: Bool = false) async {
        guard let channel = channels.removeValue(forKey: id) else { return }
        channel.deadline.cancel()
        channel.first?.finish(throwing: error)
        if cancel {
            let message: JSON = ["type": "cancel", "streamId": .string(id)]
            // Cancellation of a view must not prevent releasing the server-side claim.
            let task = Task { [writer] in try await writer.send(message.encoded()) }
            do { try await task.value } catch { await close() }
        }
        if notify { await channel.ended() }
    }

    func close() async {
        guard !closed else { return }
        closed = true
        reader?.cancel()
        reader = nil
        let pending = channels
        channels.removeAll()
        for channel in pending.values {
            channel.deadline.cancel()
            channel.first?.finish(throwing: ClientFailure.disconnected)
            await channel.ended()
        }
        await writer.close()
    }
}
