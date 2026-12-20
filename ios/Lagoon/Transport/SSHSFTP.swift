import CLibSSH2
import Foundation

enum SSHWorkspace {
    static func valid(_ path: String) -> Bool {
        path.utf8.count <= 4096 && !path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
            && !path.split(separator: "/").contains("..")
    }

    static func resolve(root: String, path: String) throws -> String {
        guard root.hasPrefix("/"), valid(root), valid(path) else { throw SSHTransportError.invalidPath }
        if path.isEmpty || path == "." { return root }
        if path.hasPrefix("/") {
            guard contains(root: root, path: path) else { throw SSHTransportError.invalidPath }
            return path
        }
        let result = (root.hasSuffix("/") ? root : root + "/") + path
        guard valid(result) else { throw SSHTransportError.invalidPath }
        return result
    }

    // POSIX paths are byte strings. Swift's default Unicode equivalence is too permissive here.
    static func contains(root: String, path: String) -> Bool {
        let prefix = root.hasSuffix("/") ? root : root + "/"
        return root.utf8.elementsEqual(path.utf8) || path.utf8.starts(with: prefix.utf8)
    }
}

/// All handles stay on the SSH queue. Only a random transfer ID crosses suspension points.
struct SSHFileTransfer {
    let owner: SSHCancellation
    let deadline: ContinuousClock.Instant
    let sftp: OpaquePointer
    let file: OpaquePointer
}

private struct SFTPReader {
    let connection: SSHConnection
    let job: SSHCancellation
    let owner: SSHCancellation
    let sftp: OpaquePointer
    let deadline: ContinuousClock.Instant

    func check() throws {
        guard !job.cancelled, !owner.cancelled, !connection.stopped.cancelled else { throw CancellationError() }
        guard ContinuousClock.now < deadline else { throw SSHTransportError.timedOut }
    }

    func realPath(_ path: String) throws -> String {
        try check()
        var bytes = [CChar](repeating: 0, count: 4097)
        let length = try connection.status(job, until: deadline) {
            libssh2_sftp_symlink_ex(sftp, path, UInt32(path.utf8.count), &bytes, 4097, LIBSSH2_SFTP_REALPATH)
        }
        guard (1...4096).contains(length),
              let result = String(bytes: bytes.prefix(Int(length)).map { UInt8(bitPattern: $0) }, encoding: .utf8),
              result.hasPrefix("/"), SSHWorkspace.valid(result) else { throw SSHTransportError.invalidPath }
        return result
    }

    func open(root: String, path: String, directory: Bool) throws -> OpaquePointer {
        let request = try SSHWorkspace.resolve(root: root, path: path)
        let workspace = try realPath(root)
        let resolved = try realPath(request)
        guard SSHWorkspace.contains(root: workspace, path: resolved) else { throw SSHTransportError.invalidPath }
        var attributes = LIBSSH2_SFTP_ATTRIBUTES()
        let code = try connection.status(job, until: deadline) {
            libssh2_sftp_stat_ex(sftp, resolved, UInt32(resolved.utf8.count), LIBSSH2_SFTP_LSTAT, &attributes)
        }
        let expected = directory ? LIBSSH2_SFTP_S_IFDIR : LIBSSH2_SFTP_S_IFREG
        guard code == 0, attributes.flags & UInt(LIBSSH2_SFTP_ATTR_PERMISSIONS) != 0,
              attributes.permissions & UInt(LIBSSH2_SFTP_S_IFMT) == UInt(expected) else {
            throw SSHTransportError.invalidPath
        }
        let handle = try connection.openHandle(job, until: deadline, error: .invalidPath) {
            libssh2_sftp_open_ex(sftp, resolved, UInt32(resolved.utf8.count), directory ? 0 : UInt(LIBSSH2_FXF_READ),
                                0, directory ? LIBSSH2_SFTP_OPENDIR : LIBSSH2_SFTP_OPENFILE)
        }
        do {
            guard try realPath(resolved).utf8.elementsEqual(resolved.utf8) else { throw SSHTransportError.invalidPath }
        } catch {
            close(handle)
            throw error
        }
        return handle
    }

    func close(_ handle: OpaquePointer) {
        _ = try? connection.status(SSHCancellation(), until: .now + .seconds(2)) { libssh2_sftp_close_handle(handle) }
    }

    func read(_ file: OpaquePointer, remaining: Int) throws -> Data {
        try check()
        var block = [UInt8](repeating: 0, count: min(32 * 1024, remaining + 1))
        let count: Int = try connection.retry(job, until: deadline) {
            let n = libssh2_sftp_read(file, &block, block.count)
            return n == LIBSSH2_ERROR_EAGAIN ? nil : n
        }
        guard count >= 0 else { throw SSHTransportError.commandFailed }
        guard count <= remaining else { throw SSHTransportError.tooLarge }
        return Data(block.prefix(count))
    }

    func list(_ file: OpaquePointer) throws -> (entries: [SSHFile], done: Bool) {
        var entries: [SSHFile] = []
        var bytes = [CChar](repeating: 0, count: 4097)
        for _ in 0..<32 {
            try check()
            var attrs = LIBSSH2_SFTP_ATTRIBUTES()
            let n = try connection.status(job, until: deadline) {
                libssh2_sftp_readdir_ex(file, &bytes, 4097, nil, 0, &attrs)
            }
            if n == 0 { return (entries, true) }
            guard (1...4096).contains(n) else { throw SSHTransportError.commandFailed }
            guard let name = String(bytes: bytes.prefix(Int(n)).map { UInt8(bitPattern: $0) }, encoding: .utf8),
                  name != ".", !name.contains("/"), SSHWorkspace.valid(name),
                  attrs.flags & UInt(LIBSSH2_SFTP_ATTR_PERMISSIONS) != 0 else { continue }
            let mode = attrs.permissions & UInt(LIBSSH2_SFTP_S_IFMT)
            guard mode == UInt(LIBSSH2_SFTP_S_IFDIR) || mode == UInt(LIBSSH2_SFTP_S_IFREG) else { continue }
            entries.append(SSHFile(name: name, isDirectory: mode == UInt(LIBSSH2_SFTP_S_IFDIR), size: UInt64(attrs.filesize)))
        }
        return (entries, false)
    }
}

extension SSHConnection {
    func endTransfer(_ id: UUID) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard !stopped.cancelled, let transfer = transfers.removeValue(forKey: id) else { return }
        let job = SSHCancellation()
        _ = try? status(job, until: .now + .seconds(2)) { libssh2_sftp_close_handle(transfer.file) }
        _ = try? status(job, until: .now + .seconds(2)) { libssh2_sftp_shutdown(transfer.sftp) }
    }

    func finishTransfer(_ id: UUID) async {
        await withCheckedContinuation { continuation in
            queue.async {
                self.endTransfer(id)
                self.serviceReaders()
                continuation.resume()
            }
        }
    }

    fileprivate func chunk<Value: Sendable>(
        _ id: UUID, _ operation: @escaping @Sendable (SFTPReader, OpaquePointer) throws -> Value
    ) async throws -> Value {
        try await perform { io, job in
            guard let state = io.transfers[id] else { throw SSHTransportError.closed }
            let reader = SFTPReader(connection: io, job: job, owner: state.owner, sftp: state.sftp, deadline: state.deadline)
            return try operation(reader, state.file)
        }
    }
}

extension SSHDeviceLease {
    private func sftp<Value: Sendable>(
        root: String, path: String, directory: Bool,
        _ operation: (UUID) async throws -> Value
    ) async throws -> Value {
        _ = try SSHWorkspace.resolve(root: root, path: path)
        let id = UUID()
        do {
            try await connection.perform(owner: owner) { [owner] io, job in
                guard io.hasCapacity else { throw SSHTransportError.busy }
                let deadline = ContinuousClock.now + .seconds(20)
                let sftp = try io.openHandle(job, until: deadline, error: .unsupported) { libssh2_sftp_init(io.session) }
                do {
                    let reader = SFTPReader(connection: io, job: job, owner: owner, sftp: sftp, deadline: deadline)
                    let file = try reader.open(root: root, path: path, directory: directory)
                    io.transfers[id] = SSHFileTransfer(owner: owner, deadline: deadline, sftp: sftp, file: file)
                } catch {
                    _ = try? io.status(SSHCancellation(), until: .now + .seconds(2)) { libssh2_sftp_shutdown(sftp) }
                    throw error
                }
            }
            let result = try await operation(id)
            await connection.finishTransfer(id)
            try Task.checkCancellation()
            guard !owner.cancelled, !connection.stopped.cancelled else { throw SSHTransportError.closed }
            return result
        } catch {
            await connection.finishTransfer(id)
            throw error
        }
    }

    func readFile(root: String, path: String, limit: Int) async throws -> Data {
        guard (1...8 * 1024 * 1024).contains(limit) else { throw SSHTransportError.tooLarge }
        return try await sftp(root: root, path: path, directory: false) { id in
            var data = Data()
            while true {
                // Queue each bounded batch separately so other harnesses can make progress.
                let remaining = limit - data.count
                let bytes = try await connection.chunk(id) { try $0.read($1, remaining: remaining) }
                if bytes.isEmpty { return data }
                data.append(bytes)
            }
        }
    }

    func listFiles(root: String, path: String) async throws -> [SSHFile] {
        try await sftp(root: root, path: path, directory: true) { id in
            var entries: [SSHFile] = []
            for _ in 0..<128 {  // Up to 4096 directory records, including skipped entries.
                let page = try await connection.chunk(id) { try $0.list($1) }
                entries.append(contentsOf: page.entries)
                if page.done { return entries }
            }
            throw SSHTransportError.tooLarge
        }
    }
}
