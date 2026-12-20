import SwiftUI

enum SecurityPrompt: Identifiable {
    case trust(SshDevice, SSHHostKey)
    case changed(SshDevice, SSHHostKey)
    case challenge(String, [SSHKeyboardPrompt])
    var id: String {
        switch self {
        case .trust: "trust"
        case .changed: "changed"
        case .challenge: "challenge"
        }
    }
}

@MainActor @Observable
final class ConnectionController {
    let pool = SSHTransportPool()
    var dialog: SecurityPrompt?
    var owner: UUID?
    var busy: String?
    var status: [String: String] = [:]
    private var decision: CheckedContinuation<Bool, Never>?
    private var answers: CheckedContinuation<[String]?, Never>?
    private var task: Task<Void, Never>?

    enum Action {
        case test, discover, connect(String), start(String, restart: Bool)
    }

    func cancelDialog() {
        dialog = nil
        decision?.resume(returning: false)
        answers?.resume(returning: nil)
        decision = nil
        answers = nil
    }

    func cancel() {
        task?.cancel()
        cancelDialog()
    }

    func approve() {
        dialog = nil
        decision?.resume(returning: true)
        decision = nil
    }

    func submit(_ values: [String]) {
        dialog = nil
        answers?.resume(returning: values)
        answers = nil
    }

    private func challenge(_ instruction: String, _ prompts: [SSHKeyboardPrompt]) async throws -> [String] {
        guard busy != nil, dialog == nil, !Task.isCancelled else { throw SSHTransportError.challengeUnavailable }
        let values = await withTaskCancellationHandler {
            await withCheckedContinuation {
                answers = $0
                dialog = .challenge(instruction, prompts)
            }
        } onCancel: {
            Task { @MainActor in self.cancelDialog() }
        }
        guard let values else { throw CancellationError() }
        return values
    }

    func perform(_ action: Action, for device: SshDevice, store: SessionStore, window: WindowModel) {
        guard busy == nil, device.enabled, !store.locked else { return }
        busy = device.id
        owner = window.id
        status[device.id] = nil
        task = Task { [self] in
            defer { busy = nil; owner = nil; task = nil }
            var trusted = device
            do {
                let key = try await pool.inspect(host: device.address.host, port: device.address.port)
                try Task.checkCancellation()
                if let pin = device.pin, pin != key {
                    for h in device.harnesses { store.disconnect(h.id) }
                    await pool.disconnect(deviceID: device.id)
                    try Task.checkCancellation()
                    _ = await withCheckedContinuation {
                        decision = $0
                        dialog = .changed(device, key)
                    }
                    return
                }
                if device.pin == nil {
                    let accepted = await withCheckedContinuation {
                        decision = $0
                        dialog = .trust(device, key)
                    }
                    guard accepted else { return }
                    guard store.library.graph.devices.contains(device) else { throw ClientFailure.stale }
                    trusted.pin = key
                    try store.saveDevice(trusted)
                }
                guard store.library.graph.devices.contains(trusted), !store.locked else { throw ClientFailure.stale }
                let responder: SSHChallenge = { [weak self] instruction, prompts in
                    guard let self else { throw SSHTransportError.challengeUnavailable }
                    return try await self.challenge(instruction, prompts)
                }
                if case .connect(let id) = action {
                    try await store.connect(id, challenge: responder)
                    select(id, window)
                    return
                }
                let auth = try store.io.secret(trusted.credentialID).authentication(trusted.method)
                let channel = try await store.lease(trusted, auth, responder)
                defer { Task { await channel.close() } }
                guard store.library.graph.devices.contains(trusted), !Task.isCancelled else { throw ClientFailure.stale }
                switch action {
                case .discover:
                    let result = try await channel.discover()
                    guard store.library.graph.devices.contains(trusted) else { throw ClientFailure.stale }
                    trusted.discovery = result
                    trusted.discoveredAt = Date()
                    try store.saveDevice(trusted)
                    status[device.id] = "Discovery complete"
                case .test: status[device.id] = "SSH login verified"
                case .start(let id, let restart):
                    guard trusted.harnesses.contains(where: { $0.id == id && $0.enabled && $0.protocolKind == .native &&
                        $0.registrationPath == nil }) else { throw ClientFailure.stale }
                    store.disconnect(id)
                    try await channel.startOpenCode(restart: restart)
                    guard store.library.graph.devices.contains(trusted) else { throw ClientFailure.stale }
                    try await store.connect(id, challenge: responder)
                    select(id, window)
                case .connect: break
                }
            } catch {
                if !(error is CancellationError) { status[device.id] = SessionStore.message(error) }
            }
        }
    }

    private func select(_ id: String, _ window: WindowModel) {
        guard !Task.isCancelled else { return }
        window.setScope(nil)
        window.sourceID = id
        window.search = ""
    }
}

struct SecurityDialog: View {
    let dialog: SecurityPrompt
    @Environment(ConnectionController.self) private var connection
    @State private var replies: [Int: String] = [:]

    var body: some View {
        NavigationStack {
            Form {
                switch dialog {
                case .changed(let device, let key):
                    Section("Host key changed") {
                        Text("Login blocked. Compare both keys with the host administrator before resetting trust.")
                        Text(device.pin?.fingerprint ?? "").font(.body.monospaced()).textSelection(.enabled)
                        fingerprint(key)
                    }
                case .trust(let device, let key):
                    Section("Verify host key") {
                        Text(device.address.host)
                        Text("Compare this fingerprint with the computer before sending credentials.")
                        fingerprint(key)
                    }
                    Button("Trust and Connect") { connection.approve() }.accessibilityIdentifier("confirmTrust")
                case .challenge(let instruction, let prompts):
                    Section {
                        Text(instruction)
                        ForEach(prompts.indices, id: \.self) { index in
                            let value = Binding(get: { replies[index] ?? "" }, set: { replies[index] = $0 })
                            if prompts[index].echo { TextField(prompts[index].text, text: value) }
                            else { SecureField(prompts[index].text, text: value) }
                        }
                    } footer: { Text("These responses are only used for this sign-in.") }
                    Button("Continue") { connection.submit(prompts.indices.map { replies[$0] ?? "" }) }
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", role: .cancel) { connection.cancelDialog() }
                }
            }
        }
    }

    private func fingerprint(_ key: SSHHostKey) -> some View {
        Group {
            Text(key.algorithm)
            Text(key.fingerprint).font(.body.monospaced()).textSelection(.enabled)
                .accessibilityIdentifier("trustFingerprint")
            Button("Copy Fingerprint", systemImage: "doc.on.doc") { UIPasteboard.general.string = key.fingerprint }
        }
    }
}
