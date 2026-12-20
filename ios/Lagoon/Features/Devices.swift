import SwiftUI
import UniformTypeIdentifiers

struct DevicesView: View {
    @Environment(SessionStore.self) private var store
    @Environment(WindowModel.self) private var window
    var body: some View {
        List {
            ForEach(store.library.graph.devices) { device in
                Button {
                    window.show(.device(device.id), in: .devices)
                } label: {
                    Label {
                        VStack(alignment: .leading) {
                            Text(device.name).foregroundStyle(.primary)
                            Text(device.enabled ? device.address.host : String(localized: "Disabled"))
                                .font(.subheadline).foregroundStyle(.secondary)
                        }
                    } icon: { Image(systemName: "desktopcomputer") }
                }
            }
            Button("Add SSH Device", systemImage: "plus") { window.panel = .add }
                .accessibilityIdentifier("addDevice")
            Button("Manage Groups", systemImage: "folder.badge.gearshape") { window.panel = .groups }
        }
    }
}

struct DeviceForm: View {
    var existing: SshDevice?
    @Environment(SessionStore.self) private var store
    @Environment(WindowModel.self) private var window
    @Environment(\.dismiss) private var dismiss
    @State private var host = ""
    @State private var port = "22"
    @State private var username = ""
    @State private var name = ""
    @State private var secret = LoginSecret()
    @State private var method = LoginMethod.password
    @State private var initialProtocol = HarnessProtocol.native
    @State private var registration = ""
    @State private var replaceSecret = false
    @State private var warning = false
    @State private var errorText: String?
    @State private var chooseKey = false

    var body: some View {
        Form {
            Section {
                TextField("Host or user@host:port", text: $host)
                    .accessibilityIdentifier("host").keyboardType(.asciiCapable)
                TextField("Username", text: $username).accessibilityIdentifier("username")
                TextField("Port", text: $port).keyboardType(.numberPad).accessibilityIdentifier("port")
                TextField("Display name (optional)", text: $name)
            } header: { Text("SSH Device") }
            signIn
            if existing == nil {
                Section {
                    Picker("First Harness", selection: $initialProtocol) {
                        ForEach(HarnessProtocol.allCases, id: \.self) { kind in Text(kind.name).tag(kind) }
                    }
                    if initialProtocol == .native {
                        TextField("Registration path (optional)", text: $registration).accessibilityIdentifier("registrationPath")
                    }
                } footer: {
                    Text("Saving is offline. On first connection, allow Local Network access and compare the SSH host key.")
                }
            }
            if let errorText { Text(LocalizedStringKey(errorText)).foregroundStyle(.red) }
        }
        .autocorrectionDisabled()
        .textInputAutocapitalization(.never)
        .navigationTitle(existing == nil ? "Add SSH Device" : "Edit Device")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            CancelButton()
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") { save() }.disabled(host.isEmpty).accessibilityIdentifier("saveDevice")
            }
        }
        .onAppear {
            guard let device = existing, host.isEmpty else { return }
            host = device.address.host
            port = String(device.address.port)
            username = device.address.username
            name = device.name
            method = device.method
        }
        .confirmationDialog("Changing the account or endpoint clears trust, cached sessions and drafts for this device.",
                            isPresented: $warning, titleVisibility: .visible) {
            Button("Change Device", role: .destructive) { save(confirmed: true) }
        }
    }

    private var signIn: some View {
        Section("Authentication") {
            Picker("Sign in with", selection: $method) {
                Text("Password").tag(LoginMethod.password)
                Text("Private key").tag(LoginMethod.key)
                Text("Key, then password").tag(LoginMethod.keyFirst)
                Text("Keyboard interactive").tag(LoginMethod.interactive)
            }
            if existing?.method == method && method != .interactive {
                Toggle("Replace credentials", isOn: $replaceSecret)
            }
            if existing?.method != method || replaceSecret {
                if method == .password || method == .keyFirst {
                    SecureField("Password", text: $secret.password).accessibilityIdentifier("password")
                }
                if method == .key || method == .keyFirst {
                    Button(secret.privateKey.isEmpty ? "Import Private Key" : "Replace Private Key", systemImage: "key") {
                        chooseKey = true
                    }
                    .fileImporter(isPresented: $chooseKey, allowedContentTypes: [.data]) { result in
                        do {
                            let url = try result.get()
                            let access = url.startAccessingSecurityScopedResource()
                            defer { if access { url.stopAccessingSecurityScopedResource() } }
                            let handle = try FileHandle(forReadingFrom: url)
                            defer { try? handle.close() }
                            let data = try handle.read(upToCount: 65_537) ?? Data()
                            guard data.count <= 65_536, let text = String(data: data, encoding: .utf8),
                                  text.contains("PRIVATE KEY") else { throw ClientFailure.invalidInput }
                            secret.privateKey = text
                        } catch { errorText = "Choose a supported private key file." }
                    }
                    SecureField("Passphrase (optional)", text: $secret.passphrase)
                }
            }
        }
    }

    private func save(confirmed: Bool = false) {
        do {
            let address = try SSHAddress.parse(host, username: username, port: port)
            if let existing, existing.address != address {
                guard replaceSecret || method != existing.method || method == .interactive else {
                    errorText = "Enter credentials again for this endpoint."
                    return
                }
                if !confirmed { warning = true; return }
            }
            if let existing, !store.library.graph.devices.contains(existing) { throw ClientFailure.stale }
            var device = existing ?? SshDevice(name: "", address: address)
            device.address = address
            device.name = name.isEmpty ? address.host : name
            device.method = method
            if existing == nil {
                var h = DeviceHarness(protocolKind: initialProtocol)
                if initialProtocol == .native, !registration.isEmpty {
                    guard registration.hasPrefix("/") else { throw ClientFailure.invalidInput }
                    h.registrationPath = registration
                }
                _ = device.insert(h)
            }
            var value: LoginSecret?
            if existing?.method != method || replaceSecret {
                if method == .interactive { secret = LoginSecret() }
                if method == .key { secret.password = "" }
                if method == .password { secret.privateKey = ""; secret.passphrase = "" }
                _ = try secret.authentication(method)
                value = secret
            }
            try store.saveDevice(device, secret: value)
            secret = LoginSecret()
            dismiss()
            window.show(.device(device.id), in: .devices)
        } catch { errorText = SessionStore.message(error) }
    }
}

struct DeviceDetail: View {
    let id: String
    @Environment(SessionStore.self) private var store
    @Environment(ConnectionController.self) private var control
    @Environment(WindowModel.self) private var window
    @Environment(SystemCoordinator.self) private var system
    @State private var editing: DeviceHarness?
    @State private var confirmation: Confirmation?
    @State private var disable = false
    @State private var removal: DeviceHarness?

    private enum Confirmation: Identifiable {
        case reset, forget, start(String, Bool), disconnect(String), disableDevice, disableChild(String)
        var id: String { String(describing: self) }
    }

    var body: some View {
        if let device = store.library.graph.devices.first(where: { $0.id == id }) {
            Form {
                Section {
                    Toggle("Device enabled", isOn: Binding(get: { device.enabled }, set: { enabled in
                        if !enabled { confirmation = .disableDevice; return }
                        update(device) { $0.enabled = true }
                    }))
                    Text("\(device.address.username)@\(device.address.host):\(device.address.port)")
                        .textSelection(.enabled).font(.body.monospaced())
                    if let pin = device.pin {
                        Text(pin.algorithm).font(.caption)
                        Text(pin.fingerprint).font(.caption.monospaced()).textSelection(.enabled)
                    } else { Label("Host key not verified", systemImage: "lock.open") }
                }
                ForEach(device.harnesses) { h in harness(h, device) }
                Section {
                    Button("Add Harness", systemImage: "plus") { editing = DeviceHarness(protocolKind: .native) }
                }
                Section("Connection") {
                    if control.busy == device.id {
                        ProgressView("Connecting")
                        Button("Cancel", role: .cancel) { control.cancel() }
                    }
                    if let status = control.status[id] { Text(LocalizedStringKey(status)) }
                    Button("Test SSH") { run(.test, device) }.disabled(!device.enabled || control.busy != nil)
                    Button("Refresh Discovery") { run(.discover, device) }.disabled(!device.enabled || control.busy != nil)
                    if let discovery = device.discovery, let date = device.discoveredAt {
                        Text(date, style: .relative).font(.caption)
                        Text(discovery.commands.joined(separator: " · "))
                        if discovery.openCodeListening { Text("OpenCode service detected") }
                    }
                    if device.pin != nil { Button("Reset Trust", role: .destructive) { confirmation = .reset } }
                }
                Button("Forget Device", role: .destructive) { confirmation = .forget }
            }
            .navigationTitle(device.name)
            .toolbar { Button("Edit") { window.panel = .edit(device) } }
            .sheet(item: $editing) { h in
                HarnessForm(device: device, value: h)
            }
            .alert("Remove Harness and its drafts?", isPresented: Binding(get: { removal != nil }, set: { if !$0 { removal = nil } }),
                   presenting: removal) { value in
                Button("Remove", role: .destructive) { update(device) { $0.harnesses.removeAll { $0.id == value.id } } }
                Button("Cancel", role: .cancel) {}
            }
            .confirmationDialog("Confirm device action", isPresented: Binding(get: { confirmation != nil },
                                 set: { if !$0 { confirmation = nil } }), titleVisibility: .visible, presenting: confirmation) { choice in
                switch choice {
                case .reset: Button("Reset Trust and Clear Drafts", role: .destructive) { update(device) { $0.pin = nil } }
                case .forget:
                    Button("Forget Device and Delete Drafts", role: .destructive) {
                        do { try store.forget(device); window.paths[.devices] = [] } catch { store.report(error) }
                    }
                case .start(let id, let restart):
                    Button(restart ? "Restart OpenCode" : "Start OpenCode", role: .destructive) { run(.start(id, restart: restart), device) }
                case .disconnect(let id): Button("Disconnect", role: .destructive) { store.disconnect(id) }
                case .disableDevice: Button("Disable Device", role: .destructive) { update(device) { $0.enabled = false } }
                case .disableChild(let child):
                    Button("Disable Harness", role: .destructive) { change(device, child) { $0.enabled = false } }
                }
            } message: { _ in Text("Disconnecting may interrupt channel-bound work. Restarting a service can affect other clients.") }
        } else { ContentUnavailableView("Device unavailable", systemImage: "desktopcomputer") }
    }

    private func harness(_ h: DeviceHarness, _ device: SshDevice) -> some View {
        Section {
            Toggle("Harness enabled", isOn: Binding(get: { h.enabled }, set: { enabled in
                if !enabled { confirmation = .disableChild(h.id); return }
                change(device, h.id) { $0.enabled = true }
            }))
            if let issue = store.errors[h.id] { Text(LocalizedStringKey(issue)).foregroundStyle(.secondary) }
            if store.links[h.id]?.ready == true {
                Button("Show Sessions", systemImage: "bubble.left.and.bubble.right") {
                    window.setScope(nil)
                    window.sourceID = h.id
                }
                Button("Disconnect") { confirmation = .disconnect(h.id) }
            } else {
                Button("Connect", systemImage: "bolt") { run(.connect(h.id), device) }
                    .disabled(!device.enabled || !h.enabled || control.busy != nil || store.links[h.id] != nil)
                    .accessibilityIdentifier("connectHarness")
            }
            Toggle("Task notifications", isOn: Binding(get: { h.notifications }, set: { enabled in
                change(device, h.id) { $0.notifications = enabled }
                if enabled { Task { await system.checkPermission(request: true) } }
            }))
            Menu("Manage Harness") {
                Button("Configure") { editing = h }
                if h.protocolKind == .native && h.registrationPath == nil {
                    Button("Start OpenCode") { confirmation = .start(h.id, false) }
                    Button("Restart OpenCode") { confirmation = .start(h.id, true) }
                }
                Button("Remove Harness", role: .destructive) { removal = h }
            }
        } header: { Text(h.name) } footer: {
            if h.protocolKind.channelBound { Text("Keeping this connection open is required for channel-bound turns.") }
            else if h.protocolKind == .dsh { Text("Connecting can start the managed DSH service on this device.") }
            else { Text("Local alerts cover observed requests and results. Monitoring pauses during suspension.") }
        }
    }

    private func run(_ action: ConnectionController.Action, _ device: SshDevice) {
        control.perform(action, for: device, store: store, window: window)
    }

    private func update(_ device: SshDevice, _ edit: (inout SshDevice) -> Void) {
        var value = device
        edit(&value)
        do { try store.saveDevice(value) } catch { store.report(error) }
    }

    private func change(_ device: SshDevice, _ id: String, _ edit: (inout DeviceHarness) -> Void) {
        update(device) {
            if let index = $0.harnesses.firstIndex(where: { $0.id == id }) { edit(&$0.harnesses[index]) }
        }
    }
}

struct HarnessForm: View {
    let device: SshDevice
    @State var value: DeviceHarness
    @Environment(SessionStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var confirm = false
    @State private var message: String?
    private var existing: Bool { device.harnesses.contains { $0.id == value.id } }
    var body: some View {
        NavigationStack {
            Form {
                Picker("Harness", selection: $value.protocolKind) {
                    ForEach(HarnessProtocol.allCases, id: \.self) { Text($0.name).tag($0) }
                }.disabled(existing)
                if value.protocolKind == .native {
                    TextField("Registration path (optional)", text: Binding(get: { value.registrationPath ?? "" },
                        set: { value.registrationPath = $0.isEmpty ? nil : $0 }))
                }
                if value.protocolKind == .dsh {
                    TextField("Launch command", text: $value.launchCommand)
                    TextField("Working directory", text: $value.workingDirectory)
                }
                if let message { Text(LocalizedStringKey(message)) }
            }
            .textInputAutocapitalization(.never).autocorrectionDisabled()
            .navigationTitle("Harness")
            .toolbar {
                CancelButton()
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { if existing { confirm = true } else { save() } }
                }
            }
            .confirmationDialog("Changing the service route clears its drafts and history.", isPresented: $confirm, titleVisibility: .visible) {
                Button("Apply Changes", role: .destructive) { save() }
            }
        }
    }

    private func save() {
        do {
            guard store.library.graph.devices.contains(device) else { throw ClientFailure.stale }
            var copy = device
            if value.protocolKind != .native { value.registrationPath = nil }
            if let path = value.registrationPath, !path.hasPrefix("/") { throw ClientFailure.invalidInput }
            if let i = copy.harnesses.firstIndex(where: { $0.id == value.id }) { copy.harnesses[i] = value }
            else { _ = copy.insert(value) }
            try store.saveDevice(copy)
            dismiss()
        } catch { message = SessionStore.message(error) }
    }
}
