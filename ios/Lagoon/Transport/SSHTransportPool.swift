import Foundation

/// One physical login per device, pinned endpoint and Keychain item generation. A pending login
/// can be shared, but a retired task can never re-install itself over its replacement.
actor SSHTransportPool {
    private struct Route: Equatable {
        let host: String
        let port: Int
        let username: String
        let hostKey: SSHHostKey
        let credentialID: String
    }

    private struct Entry {
        let route: Route
        let connection: SSHConnection
        let login: Task<Void, Error>
        var leases = Set<UUID>()
    }

    private var devices: [String: Entry] = [:]

    func inspect(host: String, port: Int) async throws -> SSHHostKey {
        let connection = SSHConnection()
        do {
            let key = try await connection.perform { try $0.handshake(host: host, port: port, job: $1) }
            await connection.close()
            try Task.checkCancellation()
            return key
        } catch {
            await connection.close()
            throw error
        }
    }

    func lease(
        deviceID: String, host: String, port: Int, username: String,
        hostKey: SSHHostKey, credentialID: String, authentication: SSHAuthentication,
        challenge: SSHChallenge? = nil
    ) async throws -> any SSHLease {
        try Task.checkCancellation()
        guard !deviceID.isEmpty, !credentialID.isEmpty else { throw SSHTransportError.invalidEndpoint }
        let route = Route(host: host, port: port, username: username, hostKey: hostKey, credentialID: credentialID)
        let id = UUID()
        var entry: Entry
        if let active = devices[deviceID], active.route == route, !active.connection.stopped.cancelled {
            entry = active
        } else {
            let retired = devices.removeValue(forKey: deviceID)
            retired?.connection.stopped.cancel()
            retired?.login.cancel()
            let connection = SSHConnection()
            let login = Task {
                await retired?.connection.close()
                try Task.checkCancellation()
                try await connection.perform { io, job in
                    let presented = try io.handshake(host: host, port: port, job: job)
                    guard presented == hostKey else {
                        throw SSHTransportError.hostKeyMismatch(expected: hostKey, actual: presented)
                    }
                    try io.login(username: username, authentication: authentication, challenge: challenge, job: job)
                }
            }
            entry = Entry(route: route, connection: connection, login: login)
        }
        entry.leases.insert(id)
        devices[deviceID] = entry
        let connection = entry.connection
        do {
            try await withTaskCancellationHandler {
                try await entry.login.value
            } onCancel: {
                Task { await self.release(deviceID: deviceID, id: id, connection: connection) }
            }
            try Task.checkCancellation()
            guard devices[deviceID]?.connection === connection, !connection.stopped.cancelled else {
                throw SSHTransportError.closed
            }
            return SSHDeviceLease(connection: connection) {
                await self.release(deviceID: deviceID, id: id, connection: connection)
            }
        } catch {
            await release(deviceID: deviceID, id: id, connection: connection)
            throw error
        }
    }

    private func release(deviceID: String, id: UUID, connection: SSHConnection) async {
        guard var entry = devices[deviceID], entry.connection === connection,
              entry.leases.remove(id) != nil else { return }
        if entry.leases.isEmpty {
            devices.removeValue(forKey: deviceID)
            entry.login.cancel()
            await entry.connection.close()
        } else {
            devices[deviceID] = entry
        }
    }

    func disconnect(deviceID: String) async {
        guard let entry = devices.removeValue(forKey: deviceID) else { return }
        entry.login.cancel()
        await entry.connection.close()
    }

    func disconnectAll() async {
        let retired = devices.values
        devices.removeAll()
        for entry in retired {
            entry.connection.stopped.cancel()
            entry.login.cancel()
        }
        for entry in retired { await entry.connection.close() }
    }
}

final class SSHDeviceLease: SSHLease {
    let connection: SSHConnection
    let owner = SSHCancellation()
    private let release: @Sendable () async -> Void

    init(connection: SSHConnection, release: @escaping @Sendable () async -> Void) {
        self.connection = connection
        self.release = release
    }

    func close() async {
        guard owner.cancel() else { return }
        await connection.releaseChannels(of: owner)
        await release()
    }

    deinit {
        if owner.cancel() {
            Task { [connection, owner, release] in
                await connection.releaseChannels(of: owner)
                await release()
            }
        }
    }

    func stdio(_ command: String) async throws -> any SSHStream {
        try await connection.open(command: command, owner: owner)
    }

    func exec(_ command: String) async throws -> Data {
        try await withSSHDeadline(.seconds(35)) { [connection, owner] in
            let stream = try await connection.open(command: command, owner: owner)
            do {
                var result = Data()
                while let chunk = try await stream.read() {
                    guard result.count + chunk.count <= 512 * 1024 else { throw SSHTransportError.tooLarge }
                    result.append(chunk)
                }
                guard await stream.finish() == 0 else { throw SSHTransportError.commandFailed }
                return result
            } catch {
                await stream.close()
                throw error
            }
        }
    }
}
