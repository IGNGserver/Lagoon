import SwiftUI
import UserNotifications

struct GroupsView: View {
    @Environment(SessionStore.self) private var store
    @Environment(WindowModel.self) private var window
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var selected = Set<String>()
    @State private var editing: UUID?

    var body: some View {
        Form {
            Section("Groups") {
                ForEach(store.library.graph.groups) { group in
                    Button {
                        window.setScope(group.id)
                        dismiss()
                    } label: {
                        LabeledContent(group.name, value: group.members.count.formatted())
                    }.contextMenu {
                        Button("Edit") { editing = group.id; name = group.name; selected = group.members }
                        Button("Remove Group", role: .destructive) {
                            store.library.graph.groups.removeAll { $0.id == group.id }
                            store.persist()
                            if window.groupID == group.id { window.setScope(nil) }
                        }
                    }
                }
            }
            Section {
                TextField("Group name", text: $name)
                ForEach(store.library.graph.devices) { device in
                    Toggle(device.name, isOn: Binding(get: { selected.contains(device.id) }, set: { enabled in
                        if enabled { selected.insert(device.id) } else { selected.remove(device.id) }
                    }))
                }
                Button("Save Group") {
                    let group = DeviceGroup(id: editing ?? UUID(), name: name, members: selected)
                    store.library.graph.groups.removeAll { $0.id == group.id }
                    store.library.graph.groups.append(group)
                    store.persist()
                    editing = nil
                    selected = []
                    name = ""
                }.disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }.navigationTitle("Manage Groups")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
    }
}

struct SettingsView: View {
    @Environment(SessionStore.self) private var store
    @Environment(SystemCoordinator.self) private var system
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var cacheSize = 0
    @State private var confirm = false
    @State private var notices = false

    private var permission: LocalizedStringKey {
        switch system.permission {
        case .authorized: "Allowed"
        case .denied: "Denied"
        case .notDetermined: "Not requested"
        case .provisional, .ephemeral: "Limited"
        @unknown default: "Unavailable"
        }
    }

    var body: some View {
        Form {
            Section {
                LabeledContent("Local notifications") { Text(permission) }
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    Button("Open System Settings", systemImage: "gear") { openURL(url) }
                }
                #if LAGOON_LIVE
                LabeledContent("Live Activities") {
                    if !system.activity.installed { Text("Extension missing") }
                    else if system.activity.failed { Text("Could not start") }
                    else { Text(system.activity.available ? "Available" : "Disabled") }
                }
                if store.library.ledger.followed != nil { Button("Stop Following") { store.follow(nil) } }
                #endif
                Toggle("Background refresh", isOn: Binding(get: { store.library.graph.refreshEnabled }, set: {
                    store.library.graph.refreshEnabled = $0
                    store.persist()
                    system.scheduleRefresh()
                })).disabled(!system.supportsRefresh)
            } header: { Text("Monitoring") } footer: {
                Text("Enable alerts on each Harness. Monitoring pauses when suspended. iOS may refresh previously connected OpenCode tasks while unlocked.")
            }
            Section("Local data") {
                LabeledContent("Cached history", value: ByteCountFormatter.string(fromByteCount: Int64(cacheSize), countStyle: .file))
                Button("Clear Cached History", role: .destructive) { confirm = true }
                if store.storageProblem { Text("Some local data could not be saved. Preserve your drafts before closing.") }
            }
            Section("Updates") {
                UpdateCard()
            }
            Section("Diagnostics") {
                #if LAGOON_LIVE
                LabeledContent("Variant", value: "Live")
                #else
                LabeledContent("Variant", value: "Core")
                #endif
                LabeledContent("Version", value: Bundle.main.object(forInfoDictionaryKey: "LagoonVersion") as? String ?? "")
                LabeledContent("Connected Harnesses", value: store.links.values.filter(\.ready).count.formatted())
                if let last = store.library.verified.values.max() {
                    LabeledContent("Last checked") { Text(last, style: .relative) }
                }
                Button("Third-Party Notices") { notices = true }
            }
        }
        .task {
            cacheSize = (try? store.io.cacheSize()) ?? 0
            await system.checkPermission()
        }
        .navigationTitle("Settings")
        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        .confirmationDialog("Remove cached transcripts? Drafts and device settings will stay.", isPresented: $confirm,
                            titleVisibility: .visible) {
            Button("Clear Cached History", role: .destructive) {
                do {
                    try store.io.clearCache()
                    store.timelines = store.timelines.filter { store.connection($0.key) != nil }
                    cacheSize = 0
                } catch { store.storageProblem = true }
            }
        }
        .navigationDestination(isPresented: $notices) {
            ScrollView {
                if let url = Bundle.main.url(forResource: "ThirdPartyNotices", withExtension: "txt"),
                   let text = try? String(contentsOf: url, encoding: .utf8) {
                    Text(verbatim: text).font(.footnote).textSelection(.enabled).padding()
                }
            }.navigationTitle("Third-Party Notices")
        }
    }
}
