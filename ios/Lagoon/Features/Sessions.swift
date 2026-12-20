import SwiftUI

extension RunPhase {
    var label: LocalizedStringKey {
        switch self {
        case .queued: "Waiting for server"
        case .running: "Working"
        case .tool: "Using a tool"
        case .testing: "Testing"
        case .subagent: "Running a subagent"
        case .permission: "Approval needed"
        case .question: "Answer needed"
        case .stopping: "Stop requested"
        case .completed: "Finished"
        case .failed: "Failed"
        case .stopped: "Stopped"
        case .idle: "Idle"
        case .unknown: "Last known status"
        }
    }
    var symbol: String {
        switch self {
        case .permission: "checkmark.shield"
        case .question: "questionmark.bubble"
        case .failed: "exclamationmark.triangle"
        case .completed: "checkmark.circle"
        case .unknown: "clock.badge.questionmark"
        case .idle: "circle"
        case .queued: "clock"
        case .stopping, .stopped: "stop.circle"
        case .testing: "testtube.2"
        case .tool: "wrench.and.screwdriver"
        case .subagent: "rectangle.stack"
        case .running: "waveform"
        }
    }
}

struct PhaseLabel: View {
    var phase: RunPhase
    var body: some View {
        Label(phase.label, systemImage: phase.symbol)
            .foregroundStyle(phase == .failed ? Color.red : phase.active ? Color.accentColor : Color.secondary)
    }
}

extension SessionStore {
    func sourceName(_ id: String) -> String {
        for device in library.graph.devices {
            if let h = device.harnesses.first(where: { $0.id == id }) { return device.name + " · " + h.name }
        }
        return ""
    }
}

struct SessionList: View {
    @Environment(SessionStore.self) private var store
    @Environment(WindowModel.self) private var window
    @Environment(\.openWindow) private var openWindow
    @Environment(\.supportsMultipleWindows) private var multiple
    @State private var archived = false

    private var sources: [String] {
        let group = store.library.graph.groups.first { $0.id == window.groupID }
        return store.library.graph.devices.filter { group?.members.contains($0.id) ?? true }.flatMap { $0.harnesses.map(\.id) }
    }

    private var keys: [SessionKey] {
        let scope = Set(sources)
        return store.library.sessions.filter { key, row in
            row.parentID == nil && row.archived == archived && scope.contains(key.harnessID) &&
            (window.sourceID == nil || window.sourceID == key.harnessID) &&
            (window.workspace == nil || window.workspace == row.directory) &&
            (window.search.isEmpty || row.title.localizedCaseInsensitiveContains(window.search) ||
             row.directory.localizedCaseInsensitiveContains(window.search))
        }.sorted { $0.value.updated > $1.value.updated }.map(\.key)
    }

    var body: some View {
        @Bindable var window = window
        Group {
            if store.library.graph.devices.isEmpty {
                ContentUnavailableView {
                    Label("Work stays on your computer", systemImage: "terminal")
                } description: {
                    Text("Connect over SSH to follow coding sessions, send prompts and review requests.")
                } actions: {
                    Button("Add SSH Device", systemImage: "plus") { window.panel = .add }
                        .buttonStyle(.borderedProminent).accessibilityIdentifier("addDevice")
                }
            } else {
                results
                    .searchable(text: $window.search, prompt: "Loaded titles and folders")
                    .refreshable { await reload() }
                    .toolbar {
                        ToolbarItem(placement: .composeAction) {
                            Button("New Session", systemImage: "square.and.pencil") { window.panel = .create }
                                .keyboardShortcut("n", modifiers: .command)
                                .disabled(!store.links.values.contains { $0.ready && $0.features.contains(.create) })
                        }
                        ToolbarItem(placement: .primaryAction) { filter }
                    }
            }
        }
    }

    private var results: some View {
        List {
            if let id = window.sourceID { Text(store.sourceName(id)).font(.caption).foregroundStyle(.secondary) }
            if archived { Label("Archived", systemImage: "archivebox") }
            ForEach(sources, id: \.self) { id in
                if let error = store.errors[id] {
                    Section(store.sourceName(id)) {
                        Text(LocalizedStringKey(error))
                        if let device = store.library.graph.route(id)?.0 {
                            Button("Device Details") { window.show(.device(device.id), in: .devices) }
                        }
                    }
                } else if store.links[id]?.partial == true {
                    Label("Activity covers observed sessions only", systemImage: "info.circle").font(.footnote)
                }
            }
            let rows = keys
            if rows.isEmpty { empty }
            ForEach(rows) { key in
                if let session = store.library.sessions[key] { row(key, session) }
            }
            ForEach(sources, id: \.self) { id in
                if let link = store.links[id], link.ready, link.cursor != nil, window.sourceID == nil || window.sourceID == id {
                    Button {
                        Task { do { try await store.catalog(link, next: true) } catch { store.report(error) } }
                    } label: { Label("Load More", systemImage: "arrow.down") }
                }
            }
        }
    }

    @ViewBuilder private var empty: some View {
        if !window.search.isEmpty { ContentUnavailableView.search(text: window.search) }
        else if window.workspace != nil || archived {
            ContentUnavailableView("No matching sessions", systemImage: "line.3.horizontal.decrease.circle")
        } else if store.links.values.contains(where: { $0.ready }) {
            ContentUnavailableView("No sessions yet", systemImage: "bubble.left")
        } else if !store.links.isEmpty { ProgressView("Connecting") }
        else {
            Button("Choose a device to connect", systemImage: "desktopcomputer") {
                window.area = .devices
                window.paths[.devices] = []
            }
        }
    }

    private func row(_ key: SessionKey, _ session: RemoteSession) -> some View {
        Button {
            window.show(.conversation(key), in: .sessions)
        } label: {
            VStack(alignment: .leading, spacing: 5) {
                Text(session.title).font(.headline).foregroundStyle(.primary).lineLimit(2)
                Text(store.sourceName(key.harnessID)).font(.caption).foregroundStyle(.secondary)
                Text(session.directory).font(.caption.monospaced()).lineLimit(1).truncationMode(.middle)
                HStack {
                    if store.connection(key) == nil { Label("Offline", systemImage: "wifi.slash") }
                    else { PhaseLabel(phase: store.library.ledger.runs[key]?.display ?? .idle) }
                    Spacer()
                    if session.updated != .distantPast { Text(session.updated, style: .relative).monospacedDigit() }
                }.font(.caption)
            }.padding(.vertical, 3)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier((store.connection(key) == nil ? "cachedSession." : "session.") + key.sessionID)
        .contextMenu {
            Button("Open") { window.show(.conversation(key), in: .sessions) }
            if multiple { Button("Open in New Window", systemImage: "macwindow.badge.plus") { openWindow(value: key) } }
            Button("Copy Folder", systemImage: "doc.on.doc") { UIPasteboard.general.string = session.directory }
        }
    }

    private var filter: some View {
        @Bindable var window = window
        let directories = Set(store.library.sessions.filter { window.sourceID == nil || window.sourceID == $0.key.harnessID }.map(\.value.directory))
        return Menu("Filter", systemImage: "line.3.horizontal.decrease") {
            Picker("Source", selection: $window.sourceID) {
                Text("All sources").tag(nil as String?)
                ForEach(sources, id: \.self) { Text(store.sourceName($0)).tag(Optional($0)) }
            }.onChange(of: window.sourceID) { _, _ in window.workspace = nil }
            Picker("Workspace", selection: $window.workspace) {
                Text("All folders").tag(nil as String?)
                ForEach(directories.sorted(), id: \.self) { Text($0).tag(Optional($0)) }
            }
            Toggle("Archived", isOn: $archived)
            Button("Refresh", systemImage: "arrow.clockwise") { Task { await reload() } }
            Button("Clear Filters") { window.setScope(nil); window.search = ""; archived = false }
        }
    }

    private func reload() async {
        for id in sources {
            if let link = store.links[id], link.ready {
                do { try await store.catalog(link) } catch { store.errors[id] = SessionStore.message(error) }
            }
        }
    }
}

struct CreateSession: View {
    @Environment(WindowModel.self) private var window
    @Environment(SessionStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var source = ""
    @State private var generation: UUID?
    @State private var directory = ""
    @State private var title = ""
    @State private var error: String?
    @State private var pending = false
    private var sources: [String] {
        store.links.filter { $0.value.ready && $0.value.features.contains(.create) }.keys.sorted()
    }
    var body: some View {
        Form {
            Picker("Source", selection: $source) {
                ForEach(sources, id: \.self) { id in Text(store.sourceName(id)).tag(id) }
            }
            if let link = store.links[source] {
                if !link.workspaces.isEmpty {
                    Menu("Choose Workspace") {
                        ForEach(link.workspaces) { w in Button(w.name) { directory = w.directory } }
                    }
                }
                TextField("Execution folder", text: $directory)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                TextField("Title (optional)", text: $title)
                if store.library.uncertainCreation.contains(source) {
                    Text("Creation was not confirmed. Check the session list before trying again.")
                    Button("Refresh and Review Sessions") {
                        Task {
                            do {
                                try await store.catalog(link)
                                store.library.uncertainCreation.remove(source)
                                store.persist()
                                dismiss()
                            } catch { self.error = SessionStore.message(error) }
                        }
                    }
                }
            }
            if let error { Text(LocalizedStringKey(error)) }
        }
        .navigationTitle("New Session")
        .onAppear { source = sources.contains(window.sourceID ?? "") ? window.sourceID ?? "" : sources.first ?? "" }
        .onChange(of: source) { _, id in
            generation = store.links[id]?.id
            directory = store.links[id]?.workspaces.first?.directory ?? ""
        }
        .toolbar {
            CancelButton()
            ToolbarItem(placement: .confirmationAction) {
                Button("Create") { create() }.disabled(!directory.hasPrefix("/") || pending || store.library.uncertainCreation.contains(source))
            }
        }
    }

    private func create() {
        guard let generation else { return }
        let workspace = store.links[source]?.workspaces.first { $0.directory == directory }
        let route = DraftRoute(source: source, generation: generation, directory: directory, workspace: workspace?.id)
        pending = true
        Task {
            defer { pending = false }
            do {
                let key = try await store.create(route, title: title)
                dismiss()
                window.show(.conversation(key), in: .sessions)
            } catch { self.error = SessionStore.message(error) }
        }
    }
}

struct InboxView: View {
    @Environment(SessionStore.self) private var store
    @Environment(WindowModel.self) private var window
    var body: some View {
        List {
            if store.library.ledger.notices.isEmpty {
                ContentUnavailableView("Inbox is empty", systemImage: "tray",
                    description: Text("Requests and verified task results appear here while connected."))
            }
            Section("Needs Review") { rows(.permission) }
            Section("Questions") { rows(.question) }
            Section("Results") { rows(nil) }
        }
    }

    private func rows(_ phase: RunPhase?) -> some View {
        ForEach(store.library.ledger.notices.filter { phase == nil ? $0.requestID == nil : $0.phase == phase }) { notice in
            Button {
                window.show(.conversation(notice.session), in: .inbox)
                if let request = notice.requestID {
                    let key = ReviewKey(session: notice.session, requestID: request)
                    if let value = store.reviews[key] { window.panel = .review(value) }
                } else { store.markRead(notice.id) }
            } label: {
                VStack(alignment: .leading) {
                    PhaseLabel(phase: notice.phase)
                    Text(store.library.sessions[notice.session]?.title ?? store.sourceName(notice.session.harnessID))
                        .font(.headline).foregroundStyle(.primary)
                    Text(store.sourceName(notice.session.harnessID)).font(.caption)
                    Text(notice.date, style: .relative).font(.caption)
                    if store.connection(notice.session) == nil { Label("Offline", systemImage: "wifi.slash") }
                }
            }.opacity(notice.unread ? 1 : 0.75)
        }
    }
}
