import CLibSSH2
import Dispatch
import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

func withSSHDeadline<Value: Sendable>(
    _ duration: Duration, operation: @escaping @Sendable () async throws -> Value
) async throws -> Value {
    try await withThrowingTaskGroup(of: Value.self) { group in
        group.addTask(operation: operation)
        group.addTask {
            try await Task.sleep(for: duration)
            throw SSHTransportError.timedOut
        }
        defer { group.cancelAll() }
        guard let first = try await group.next() else { throw CancellationError() }
        return first
    }
}

/// Only used on SSHConnection.queue.
final class SSHChannelState {
    let channel: OpaquePointer
    let owner: SSHCancellation
    var reader: CheckedContinuation<Data?, Error>?
    var pendingJob: SSHCancellation?

    init(channel: OpaquePointer, owner: SSHCancellation) {
        self.channel = channel
        self.owner = owner
    }

    func finish(throwing error: Error) {
        reader?.resume(throwing: error)
        reader = nil
        pendingJob = nil
    }

    func finish(returning value: Data?) {
        reader?.resume(returning: value)
        reader = nil
        pendingJob = nil
    }
}

extension SSHConnection {
    func openHandle(
        _ job: SSHCancellation, until deadline: ContinuousClock.Instant,
        error: SSHTransportError = .commandFailed,
        _ body: () -> OpaquePointer?
    ) throws -> OpaquePointer {
        let pointer: OpaquePointer? = try retry(job, until: deadline) {
            if let handle = body() { return .some(handle) }
            return libssh2_session_last_errno(session) == LIBSSH2_ERROR_EAGAIN ? nil : .some(nil)
        }
        guard let pointer else { throw error }
        return pointer
    }

    func open(command: String, owner: SSHCancellation) async throws -> SSHRawStream {
        let script = SSHRemote.searchPath + "\n" + command
        guard !script.utf8.contains(0), script.utf8.count <= 64 * 1024 else { throw SSHTransportError.commandFailed }
        let id = UUID()
        return try await perform(owner: owner) { connection, job in
            guard connection.hasCapacity else { throw SSHTransportError.busy }
            let deadline = ContinuousClock.now + .seconds(15)
            let channel = try connection.openHandle(job, until: deadline) {
                libssh2_channel_open_ex(connection.session, "session", 7, 1 << 20, 32 << 10, nil, 0)
            }
            connection.channels[id] = SSHChannelState(channel: channel, owner: owner)
            do {
                // Never request a PTY. Shell diagnostics must not parse as a proof, event or RPC frame.
                guard libssh2_channel_handle_extended_data2(channel, LIBSSH2_CHANNEL_EXTENDED_DATA_IGNORE) == 0,
                      !owner.cancelled, !job.cancelled, !connection.stopped.cancelled else { throw SSHTransportError.closed }
                let code = try connection.status(job, until: deadline) {
                    libssh2_channel_process_startup(channel, "exec", 4, script, UInt32(script.utf8.count))
                }
                guard code == 0 else { throw SSHTransportError.commandFailed }
                return SSHRawStream(id: id, connection: connection, owner: owner)
            } catch {
                _ = connection.finishChannel(id)
                throw error
            }
        }
    }

    func serviceReaders() {
        dispatchPrecondition(condition: .onQueue(queue))
        guard session != nil, !stopped.cancelled else { return }
        var waiting = false
        for state in channels.values where state.reader != nil {
            if state.owner.cancelled || state.pendingJob?.cancelled == true {
                state.finish(throwing: CancellationError())
                continue
            }
            var buffer = [UInt8](repeating: 0, count: 32 * 1024)
            let count = libssh2_channel_read_ex(state.channel, 0, &buffer, buffer.count)
            if count > 0 {
                state.finish(returning: Data(buffer.prefix(count)))
            } else if count == LIBSSH2_ERROR_EAGAIN || count == 0 {
                if libssh2_channel_eof(state.channel) != 0 { state.finish(returning: nil) }
                else { waiting = true }
            } else {
                state.finish(throwing: SSHTransportError.closed)
                if count == LIBSSH2_ERROR_SOCKET_DISCONNECT || count == LIBSSH2_ERROR_SOCKET_RECV {
                    tearDown()
                    return
                }
            }
        }
        if !waiting {
            readable?.cancel()
            readable = nil
        } else if readable == nil {
            // A dispatch source owns its descriptor through its cancellation callback.
            let fd = dup(socketFD)
            guard fd >= 0 else { tearDown(); return }
            let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
            source.setEventHandler { [weak self] in self?.serviceReaders() }
            source.setCancelHandler {
                #if canImport(Darwin)
                _ = Darwin.close(fd)
                #else
                _ = Glibc.close(fd)
                #endif
            }
            readable = source
            source.activate()
        }
    }

    func read(_ id: UUID) async throws -> Data? {
        let job = SSHCancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async {
                    guard let state = self.channels[id], !self.stopped.cancelled, !state.owner.cancelled else {
                        continuation.resume(throwing: SSHTransportError.closed)
                        return
                    }
                    guard state.reader == nil else {
                        continuation.resume(throwing: SSHTransportError.busy)
                        return
                    }
                    state.reader = continuation
                    state.pendingJob = job
                    self.serviceReaders()
                }
            }
        } onCancel: {
            job.cancel()
            self.queue.async { self.serviceReaders() }
        }
    }

    func finishChannel(_ id: UUID) -> Int32? {
        dispatchPrecondition(condition: .onQueue(queue))
        guard !stopped.cancelled, let state = channels.removeValue(forKey: id) else { return nil }
        state.finish(throwing: SSHTransportError.closed)
        let job = SSHCancellation()
        let deadline = ContinuousClock.now + .seconds(3)
        do {
            _ = try status(job, until: deadline) { libssh2_channel_close(state.channel) }
            let exit = libssh2_channel_get_exit_status(state.channel)
            _ = try status(job, until: deadline) { libssh2_channel_free(state.channel) }
            return exit
        } catch {
            tearDown()
            return nil
        }
    }

    func releaseChannels(of owner: SSHCancellation) async {
        await withCheckedContinuation { continuation in
            queue.async {
                let ids = self.channels.filter { $0.value.owner === owner }.keys
                for id in ids { _ = self.finishChannel(id) }
                let files = self.transfers.filter { $0.value.owner === owner }.keys
                for id in files { self.endTransfer(id) }
                self.serviceReaders()
                continuation.resume()
            }
        }
    }
}

final class SSHRawStream: SSHStream {
    private let id: UUID
    private let connection: SSHConnection
    private let owner: SSHCancellation
    private let closed = SSHCancellation()

    init(id: UUID, connection: SSHConnection, owner: SSHCancellation) {
        self.id = id
        self.connection = connection
        self.owner = owner
    }

    func read() async throws -> Data? {
        try await connection.read(id)
    }

    func write(_ data: Data) async throws {
        guard data.count <= 40 * 1024 * 1024 else { throw SSHTransportError.tooLarge }
        try await connection.perform(owner: owner) { [id, owner, closed] io, job in
            guard let channel = io.channels[id]?.channel else { throw SSHTransportError.closed }
            let deadline = ContinuousClock.now + .seconds(30)
            try data.withUnsafeBytes { raw in
                guard let bytes = raw.bindMemory(to: CChar.self).baseAddress else { return }
                var sent = 0
                while sent < raw.count {
                    guard !closed.cancelled, !owner.cancelled, !job.cancelled, !io.stopped.cancelled
                    else { throw CancellationError() }
                    let length = min(16 * 1024, raw.count - sent)
                    let count: Int = try io.retry(job, until: deadline) {
                        let n = libssh2_channel_write_ex(channel, 0, bytes.advanced(by: sent), length)
                        return n == LIBSSH2_ERROR_EAGAIN || n == 0 ? nil : n
                    }
                    guard count > 0 else { throw SSHTransportError.closed }
                    sent += count
                }
            }
        }
    }

    func finish() async -> Int32? {
        guard closed.cancel() else { return nil }
        return await withCheckedContinuation { continuation in
            connection.queue.async { [connection, id] in
                continuation.resume(returning: connection.finishChannel(id))
                connection.serviceReaders()
            }
        }
    }

    func close() async { _ = await finish() }

    deinit {
        if closed.cancel() {
            connection.queue.async { [connection, id] in
                _ = connection.finishChannel(id)
                connection.serviceReaders()
            }
        }
    }
}
