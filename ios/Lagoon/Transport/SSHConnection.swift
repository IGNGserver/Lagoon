import CLibSSH2
import Dispatch
import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// Only this flag crosses the libssh2 queue boundary synchronously. Dispatch jobs check it before
/// each operation, including retries. They never derive cancellation from their GCD thread.
final class SSHCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false

    var cancelled: Bool { lock.withLock { stopped } }

    @discardableResult
    func cancel() -> Bool {
        lock.withLock {
            defer { stopped = true }
            return !stopped
        }
    }
}

/// libssh2 requires a synchronous response on its calling thread. This bridge waits only on the
/// device's private I/O queue, times out, and never interprets a server prompt as a saved password.
private final class SSHInteractive: @unchecked Sendable {
    let ask: SSHChallenge
    let cancelled: @Sendable () -> Bool
    var failed = false  // confined to the login queue

    init(_ ask: @escaping SSHChallenge, cancelled: @escaping @Sendable () -> Bool) {
        self.ask = ask
        self.cancelled = cancelled
    }

    private final class Response: @unchecked Sendable {
        let ready = DispatchSemaphore(value: 0)
        private let lock = NSLock()
        private var answers: [String]?

        func supply(_ value: [String]?) {
            lock.withLock { answers = value }
            ready.signal()
        }

        func values() -> [String]? { lock.withLock { answers } }
    }

    func answer(_ instruction: String, prompts: [SSHKeyboardPrompt]) -> [String]? {
        let response = Response()
        let task = Task.detached { [ask] in response.supply(try? await ask(instruction, prompts)) }
        let deadline = ContinuousClock.now + .seconds(60)
        defer { task.cancel() }
        while !cancelled(), ContinuousClock.now < deadline {
            if response.ready.wait(timeout: .now() + .milliseconds(100)) == .success {
                guard !cancelled() else { return nil }
                return response.values()
            }
        }
        return nil
    }
}

private func keyboardCallback(
    _ name: UnsafePointer<CChar>?, _ nameLength: Int32,
    _ instruction: UnsafePointer<CChar>?, _ instructionLength: Int32, _ count: Int32,
    _ prompts: UnsafePointer<LIBSSH2_USERAUTH_KBDINT_PROMPT>?,
    _ responses: UnsafeMutablePointer<LIBSSH2_USERAUTH_KBDINT_RESPONSE>?,
    _ context: UnsafeMutablePointer<UnsafeMutableRawPointer?>?
) {
    guard let raw = context?.pointee else { return }
    let bridge = Unmanaged<SSHInteractive>.fromOpaque(raw).takeUnretainedValue()
    guard !bridge.failed, count > 0 else { return }
    bridge.failed = true
    guard count <= 8, (0...4096).contains(instructionLength), let prompts, let responses else { return }
    let detail = instruction.map { String(decoding: UnsafeRawBufferPointer(start: $0, count: Int(instructionLength)), as: UTF8.self) } ?? ""
    var questions = [SSHKeyboardPrompt]()
    for item in UnsafeBufferPointer(start: prompts, count: Int(count)) {
        guard let bytes = item.text, (0...4096).contains(item.length) else { return }
        let text = String(decoding: UnsafeBufferPointer(start: bytes, count: item.length), as: UTF8.self)
        questions.append(SSHKeyboardPrompt(text: text, echo: item.echo != 0))
    }
    guard let answers = bridge.answer(detail, prompts: questions), answers.count == questions.count,
          answers.allSatisfy({ $0.utf8.count <= 4096 && !$0.utf8.contains(0) }) else { return }
    for (index, answer) in answers.enumerated() {
        // libssh2 owns and frees each allocation after this callback.
        guard let copy = strdup(answer) else { return }
        responses[index].text = copy
        responses[index].length = UInt32(answer.utf8.count)
    }
    bridge.failed = false
}

/// The queue is the sole owner of the C session, socket and all channel handles. Polling never
/// blocks the main actor or Swift's cooperative executor. Stream reads use a readiness source.
final class SSHConnection: @unchecked Sendable {
    private static let initialized = libssh2_init(0) == 0
    let queue = DispatchQueue(label: "net.igng.lagoon.ssh.io", qos: .userInitiated)
    let stopped = SSHCancellation()
    private(set) var socketFD: Int32 = -1
    private(set) var session: OpaquePointer?
    private var keepAlive: DispatchSourceTimer?
    var channels: [UUID: SSHChannelState] = [:]
    var readable: DispatchSourceRead?
    var transfers: [UUID: SSHFileTransfer] = [:]
    var hasCapacity: Bool { channels.count + transfers.count < 8 }

    func perform<T: Sendable>(
        owner: SSHCancellation? = nil,
        _ operation: @escaping @Sendable (SSHConnection, SSHCancellation) throws -> T
    ) async throws -> T {
        let job = SSHCancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async {
                    do {
                        guard !self.stopped.cancelled, owner?.cancelled != true else { throw SSHTransportError.closed }
                        guard !job.cancelled else { throw CancellationError() }
                        let value = try operation(self, job)
                        guard !job.cancelled else { throw CancellationError() }
                        guard !self.stopped.cancelled, owner?.cancelled != true else { throw SSHTransportError.closed }
                        continuation.resume(returning: value)
                    } catch {
                        continuation.resume(throwing: error)
                    }
                    // Any libssh2 call may have read packets for other channels.
                    self.serviceReaders()
                }
            }
        } onCancel: { job.cancel() }
    }

    func close() async {
        stopped.cancel()
        await withCheckedContinuation { continuation in
            queue.async {
                self.tearDown()
                continuation.resume()
            }
        }
    }

    func tearDown() {
        dispatchPrecondition(condition: .onQueue(queue))
        stopped.cancel()
        keepAlive?.cancel()
        keepAlive = nil
        readable?.cancel()
        readable = nil
        for state in channels.values { state.finish(throwing: SSHTransportError.closed) }
        channels.removeAll()
        if socketFD >= 0 { _ = shutdown(socketFD, Int32(SHUT_RDWR)) }
        if let session {
            libssh2_session_set_blocking(session, 1)
            libssh2_session_set_timeout(session, 250)
            for transfer in transfers.values {
                _ = libssh2_sftp_close_handle(transfer.file)
                _ = libssh2_sftp_shutdown(transfer.sftp)
            }
            transfers.removeAll()
            _ = libssh2_session_free(session)
            self.session = nil
        }
        if socketFD >= 0 {
            closeSocket(socketFD)
            socketFD = -1
        }
    }

    private func closeSocket(_ fd: Int32) {
        #if canImport(Darwin)
        _ = Darwin.close(fd)
        #else
        _ = Glibc.close(fd)
        #endif
    }

    private func pollSocket(_ fd: Int32, events: Int16, job: SSHCancellation, until deadline: ContinuousClock.Instant) throws {
        var request = pollfd(fd: fd, events: events, revents: 0)
        while !stopped.cancelled && !job.cancelled {
            guard ContinuousClock.now < deadline else { throw SSHTransportError.timedOut }
            let count = poll(&request, 1, 100)
            if count > 0 { return }
            if count < 0, errno != EINTR { throw SSHTransportError.unavailable }
        }
        throw CancellationError()
    }

    /// A nonblocking libssh2 operation must be resumed with precisely its original arguments.
    /// Leaving it half-complete makes the transport unusable for all further operations.
    func retry<T>(
        _ job: SSHCancellation, until deadline: ContinuousClock.Instant, _ body: () -> T?
    ) throws -> T {
        guard !stopped.cancelled, !job.cancelled else { throw CancellationError() }
        guard ContinuousClock.now < deadline else { throw SSHTransportError.timedOut }
        var polling = job
        var bound = deadline
        while true {
            if let value = body() { return value }
            let directions = libssh2_session_block_directions(session)
            var events: Int16 = 0
            if directions & LIBSSH2_SESSION_BLOCK_INBOUND != 0 { events |= Int16(POLLIN) }
            if directions & LIBSSH2_SESSION_BLOCK_OUTBOUND != 0 { events |= Int16(POLLOUT) }
            do {
                try pollSocket(socketFD, events: events == 0 ? Int16(POLLIN) : events, job: polling, until: bound)
            } catch is CancellationError where !stopped.cancelled && polling === job {
                // Finish only the outstanding EAGAIN operation, so sibling leases stay usable.
                // The caller sees cancellation and can release any handle that was just opened.
                polling = SSHCancellation()
                bound = min(deadline, .now + .seconds(1))
            } catch {
                // An incomplete C operation may refer to a borrowed buffer. Do not reuse its
                // session. Let the current operation unwind before invalidating all handles.
                if stopped.cancel() { queue.async { self.tearDown() } }
                throw error
            }
        }
    }

    func status(_ job: SSHCancellation, until deadline: ContinuousClock.Instant, _ body: () -> Int32) throws -> Int32 {
        try retry(job, until: deadline) {
            let result = body()
            return result == LIBSSH2_ERROR_EAGAIN ? nil : result
        }
    }

    private func dial(_ host: String, port: Int, job: SSHCancellation) throws {
        guard !host.isEmpty, host.utf8.count <= 1024, !host.utf8.contains(0), (1...65535).contains(port)
        else { throw SSHTransportError.invalidEndpoint }
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        #if canImport(Darwin)
        hints.ai_socktype = SOCK_STREAM
        #else
        hints.ai_socktype = Int32(SOCK_STREAM.rawValue)
        #endif
        hints.ai_protocol = Int32(IPPROTO_TCP)
        var list: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, String(port), &hints, &list) == 0, let first = list else {
            throw SSHTransportError.unavailable
        }
        defer { freeaddrinfo(first) }
        let deadline = ContinuousClock.now + .seconds(12)
        var current = list
        while let address = current?.pointee {
            current = address.ai_next
            guard !job.cancelled, !stopped.cancelled else { throw CancellationError() }
            let fd = socket(address.ai_family, address.ai_socktype, address.ai_protocol)
            guard fd >= 0 else { continue }
            defer { if socketFD != fd { closeSocket(fd) } }
            guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { continue }
            var one: Int32 = 1
            let size = socklen_t(MemoryLayout<Int32>.size)
            #if canImport(Darwin)
            guard setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, size) == 0 else { continue }
            #endif
            _ = setsockopt(fd, SOL_SOCKET, SO_KEEPALIVE, &one, size)
            _ = setsockopt(fd, Int32(IPPROTO_TCP), TCP_NODELAY, &one, size)
            if connect(fd, address.ai_addr, address.ai_addrlen) != 0 {
                guard errno == EINPROGRESS else { continue }
                do {
                    try pollSocket(fd, events: Int16(POLLOUT), job: job,
                                   until: min(deadline, .now + .seconds(current == nil ? 12 : 4)))
                } catch SSHTransportError.timedOut where current != nil { continue }
                var error: Int32 = 0
                var length = size
                guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &length) == 0, error == 0 else { continue }
            }
            socketFD = fd
            return
        }
        throw SSHTransportError.unavailable
    }

    func handshake(host: String, port: Int, job: SSHCancellation) throws -> SSHHostKey {
        try dial(host, port: port, job: job)
        guard Self.initialized, let handle = libssh2_session_init_ex(nil, nil, nil, nil) else {
            throw SSHTransportError.unavailable
        }
        session = handle
        libssh2_session_set_blocking(handle, 0)
        let kex = "curve25519-sha256,curve25519-sha256@libssh.org,ecdh-sha2-nistp256,ecdh-sha2-nistp384,ecdh-sha2-nistp521,diffie-hellman-group14-sha256,ext-info-c,kex-strict-c-v00@openssh.com"
        let keys = "ssh-ed25519,ecdsa-sha2-nistp256,ecdsa-sha2-nistp384,ecdsa-sha2-nistp521,rsa-sha2-512,rsa-sha2-256"
        let ciphers = "aes256-gcm@openssh.com,aes128-gcm@openssh.com,aes256-ctr,aes128-ctr"
        let macs = "hmac-sha2-512-etm@openssh.com,hmac-sha2-256-etm@openssh.com,hmac-sha2-512,hmac-sha2-256"
        for (method, names) in [(LIBSSH2_METHOD_KEX, kex), (LIBSSH2_METHOD_HOSTKEY, keys),
                                (LIBSSH2_METHOD_CRYPT_CS, ciphers), (LIBSSH2_METHOD_CRYPT_SC, ciphers),
                                (LIBSSH2_METHOD_MAC_CS, macs), (LIBSSH2_METHOD_MAC_SC, macs)] {
            guard libssh2_session_method_pref(handle, method, names) == 0 else { throw SSHTransportError.unsupported }
        }
        guard try status(job, until: .now + .seconds(15), { libssh2_session_handshake(handle, socketFD) }) == 0,
              let hash = libssh2_hostkey_hash(handle, LIBSSH2_HOSTKEY_HASH_SHA256)
        else { throw SSHTransportError.unavailable }
        var type: Int32 = 0
        var length = 0
        guard libssh2_session_hostkey(handle, &length, &type) != nil else { throw SSHTransportError.unsupported }
        let algorithm: String
        switch type {
        case LIBSSH2_HOSTKEY_TYPE_ED25519: algorithm = "ssh-ed25519"
        case LIBSSH2_HOSTKEY_TYPE_ECDSA_256: algorithm = "ecdsa-sha2-nistp256"
        case LIBSSH2_HOSTKEY_TYPE_ECDSA_384: algorithm = "ecdsa-sha2-nistp384"
        case LIBSSH2_HOSTKEY_TYPE_ECDSA_521: algorithm = "ecdsa-sha2-nistp521"
        case LIBSSH2_HOSTKEY_TYPE_RSA: algorithm = "ssh-rsa"
        default: throw SSHTransportError.unsupported
        }
        let fingerprint = Data(bytes: hash, count: 32).base64EncodedString().replacingOccurrences(of: "=", with: "")
        return SSHHostKey(algorithm: algorithm, fingerprint: "SHA256:" + fingerprint)
    }

    func login(username: String, authentication: SSHAuthentication, challenge: SSHChallenge?, job: SSHCancellation) throws {
        guard let session, !username.isEmpty, username.utf8.count <= 1024, !username.utf8.contains(0),
              !job.cancelled, !stopped.cancelled else { throw SSHTransportError.invalidEndpoint }
        let length = UInt32(username.utf8.count)
        let deadline = ContinuousClock.now + .seconds(20)

        func password(_ value: String) throws -> Int32 {
            guard !value.isEmpty, value.utf8.count <= 16384, !value.utf8.contains(0), !job.cancelled, !stopped.cancelled
            else { throw SSHTransportError.authentication }
            return try status(job, until: deadline) {
                libssh2_userauth_password_ex(session, username, length, value, UInt32(value.utf8.count), nil)
            }
        }
        func key(_ value: String, _ passphrase: String?) throws -> Int32 {
            guard !value.isEmpty, value.utf8.count <= 256 * 1024, !value.utf8.contains(0),
                  !(passphrase ?? "").utf8.contains(0) else { throw SSHTransportError.authentication }
            return try status(job, until: deadline) {
                libssh2_userauth_publickey_frommemory(session, username, Int(length), nil, 0, value,
                                                      value.utf8.count, passphrase ?? "")
            }
        }

        let result: Int32
        switch authentication {
        case .password(let value): result = try password(value)
        case .key(let value, let passphrase): result = try key(value, passphrase)
        case .keyFirst(let value, let passphrase, let secret):
            let code = try key(value, passphrase)
            if [LIBSSH2_ERROR_AUTHENTICATION_FAILED, LIBSSH2_ERROR_PUBLICKEY_UNVERIFIED, LIBSSH2_ERROR_KEYFILE_AUTH_FAILED].contains(code) {
                result = try password(secret)
            } else { result = code }
        case .interactive:
            guard let challenge else { throw SSHTransportError.challengeUnavailable }
            let interactive = SSHInteractive(challenge) { [stopped] in stopped.cancelled || job.cancelled }
            libssh2_session_abstract(session)?.pointee = Unmanaged.passUnretained(interactive).toOpaque()
            defer { libssh2_session_abstract(session)?.pointee = nil }
            result = try status(job, until: .now + .seconds(75)) {
                libssh2_userauth_keyboard_interactive_ex(session, username, length, keyboardCallback)
            }
            guard !interactive.failed else { throw CancellationError() }
        }
        guard result == 0, libssh2_userauth_authenticated(session) != 0 else { throw SSHTransportError.authentication }
        libssh2_keepalive_config(session, 1, 25)
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 25, repeating: .seconds(25), leeway: .seconds(3))
        timer.setEventHandler { [weak self] in
            guard let self, !self.stopped.cancelled, let session = self.session else { return }
            var seconds: Int32 = 0
            let code = libssh2_keepalive_send(session, &seconds)
            if code < 0 && code != LIBSSH2_ERROR_EAGAIN { self.tearDown() }
        }
        keepAlive = timer
        timer.activate()
    }
}
