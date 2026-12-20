import SwiftUI

enum Area: String, Hashable, CaseIterable {
    case sessions, inbox, devices
    var title: LocalizedStringKey {
        switch self { case .sessions: "Sessions"; case .inbox: "Inbox"; case .devices: "Devices" }
    }
    var symbol: String {
        switch self { case .sessions: "bubble.left.and.bubble.right"; case .inbox: "tray"; case .devices: "desktopcomputer" }
    }
}

enum Destination: Hashable {
    case conversation(SessionKey)
    case device(String)
}

enum Panel: Identifiable {
    case add, edit(SshDevice), create, settings, groups, review(ReviewSelection)
    var id: String {
        switch self {
        case .add: "add"
        case .edit(let device): device.id
        case .create: "create"
        case .settings: "settings"
        case .groups: "groups"
        case .review(let review): review.request.id
        }
    }
}

@MainActor @Observable
final class WindowModel {
    let id = UUID()
    var area: Area = .sessions
    var paths: [Area: [Destination]] = [:]
    var search = ""
    var groupID: UUID?
    var sourceID: String?
    var workspace: String?
    var panel: Panel?
    var anchors: [SessionKey: String] = [:]
    var selection: Destination? { paths[area]?.last }

    func show(_ destination: Destination, in area: Area? = nil, push: Bool = false) {
        if let area { self.area = area }
        if push { paths[self.area, default: []].append(destination) }
        else { paths[self.area] = [destination] }
    }

    func setScope(_ id: UUID?) {
        groupID = id
        sourceID = nil
        workspace = nil
        area = .sessions
        paths[.sessions] = []
    }
}

struct RootView: View {
    let initial: SessionKey?
    @Environment(SessionStore.self) private var store
    @Environment(SystemCoordinator.self) private var system
    @Environment(ConnectionController.self) private var connection
    @Environment(\.scenePhase) private var phase
    @Environment(\.dynamicTypeSize) private var textSize
    @State private var window = WindowModel()
    @State private var columns = NavigationSplitViewVisibility.all
    @State private var opened = false

    var body: some View {
        @Bindable var model = window
        Group {
            if store.locked {
                ContentUnavailableView {
                    Label("Library locked", systemImage: "lock")
                } description: {
                    Text("Unlock this device to use saved connections and drafts.")
                } actions: {
                    Button("Try Again") { store.load() }
                }
            } else {
                GeometryReader { proxy in
                    if proxy.size.width >= 720 && !textSize.isAccessibilitySize {
                        splitView
                            .onChange(of: proxy.size.width >= 1020, initial: true) { _, wide in
                                columns = wide ? .all : .doubleColumn
                            }
                    } else {
                        TabView(selection: $model.area) {
                            ForEach(Area.allCases, id: \.self) { area in
                                stack(area).tabItem { Label(area.title, systemImage: area.symbol) }.tag(area)
                            }
                        }
                    }
                }
                .sheet(item: $model.panel) { panel in
                    NavigationStack { sheet(panel) }
                        .presentationSizingIfAvailable()
                }
                .sheet(item: Binding(get: {
                    connection.owner == window.id ? connection.dialog : nil
                }, set: { if $0 == nil && connection.owner == window.id { connection.cancelDialog() } })) { dialog in
                    SecurityDialog(dialog: dialog)
                }
            }
        }
        .environment(window)
        .alert("Lagoon", isPresented: Binding(get: { store.problem != nil && phase == .active },
                                                set: { if !$0 { store.problem = nil } })) {
            Button("OK", role: .cancel) { store.problem = nil }
        } message: { Text(LocalizedStringKey(store.problem ?? "")) }
        .onOpenURL { url in
            guard let id = TaskLedger.reference(from: url) else { window.area = .inbox; return }
            store.open(id)
        }
        .onChange(of: store.pendingRoute) { _, _ in route() }
        .onChange(of: phase, initial: true) { _, new in
            switch new {
            case .active:
                let first = store.activeWindows.isEmpty
                store.activeWindows.insert(window.id)
                if first { store.resume(); system.activated() }
                if !opened {
                    opened = true
                    if let initial, store.library.sessions[initial] != nil {
                        window.show(.conversation(initial), in: .sessions)
                    }
                }
                route()
            case .inactive:
                store.activeWindows.remove(window.id)
            case .background:
                store.activeWindows.remove(window.id)
                if store.activeWindows.isEmpty {
                    connection.cancel()
                    system.scheduleRefresh()
                    store.suspend()
                }
            @unknown default: break
            }
        }
        .onDisappear {
            store.activeWindows.remove(window.id)
            if connection.owner == window.id { connection.cancel() }
            store.leave(window.id)
        }
    }

    private func route() {
        guard let value = store.pendingRoute, !store.locked, phase == .active,
              store.routeScene == nil || store.routeScene == window.id else { return }
        store.pendingRoute = nil
        window.panel = nil
        if let target = store.target(value) {
            window.show(.conversation(target), in: .inbox, push: true)
            if let live = store.reviews.values.first(where: {
                $0.key.session == target && $0.request.id == store.library.ledger.notices.first { $0.id == value }?.requestID
            }) { window.panel = .review(live) }
            store.markRead(value)
        } else {
            window.area = .inbox
            window.paths[.inbox] = []
            store.problem = "This item changed. Refresh and review it again."
        }
    }

    private func stack(_ area: Area) -> some View {
        NavigationStack(path: Binding(get: { window.paths[area] ?? [] }, set: { window.paths[area] = $0 })) {
            list(area).navigationDestination(for: Destination.self) { destination in detail(destination) }
        }
    }

    private var splitView: some View {
        NavigationSplitView(columnVisibility: $columns) {
            List {
                Section {
                    ForEach(Area.allCases, id: \.self) { area in
                        Button {
                            if area == .sessions { window.setScope(nil) }
                            window.area = area
                        } label: {
                            Label(area.title, systemImage: area.symbol)
                        }.accessibilityAddTraits(window.area == area ? .isSelected : [])
                    }
                }
                Section("Groups") {
                    ForEach(store.library.graph.groups) { group in
                        Button { window.setScope(group.id) } label: { Label(group.name, systemImage: "folder") }
                    }
                    Button("Manage Groups", systemImage: "folder.badge.gearshape") { window.panel = .groups }
                }
                Button("Settings", systemImage: "gear") { window.panel = .settings }
            }
            .navigationTitle("Lagoon")
            .navigationSplitViewColumnWidth(min: 175, ideal: 215, max: 280)
        } content: {
            list(window.area)
                .navigationSplitViewColumnWidth(min: 235, ideal: 310, max: 440)
        } detail: {
            NavigationStack {
                if let selection = window.selection {
                    detail(selection)
                        .id(selection)
                        .toolbar {
                            if (window.paths[window.area]?.count ?? 0) > 1 {
                                ToolbarItem(placement: .topBarLeading) {
                                    Button("Back", systemImage: "chevron.backward") { _ = window.paths[window.area]?.popLast() }
                                }
                            }
                        }
                } else {
                    ContentUnavailableView("Select an item", systemImage: window.area.symbol)
                }
            }
        }.navigationSplitViewStyle(.balanced)
    }

    @ViewBuilder private func list(_ area: Area) -> some View {
        Group {
            switch area {
            case .sessions: SessionList()
            case .inbox: InboxView()
            case .devices: DevicesView()
            }
        }.navigationTitle(area.title)
            .toolbar {
                ToolbarItem(placement: .secondaryAction) {
                    Button("Settings", systemImage: "gear") { window.panel = .settings }
                }
            }
    }

    @ViewBuilder private func detail(_ destination: Destination) -> some View {
        switch destination {
        case .conversation(let key): Conversation(key: key)
        case .device(let id): DeviceDetail(id: id)
        }
    }

    @ViewBuilder private func sheet(_ panel: Panel) -> some View {
        switch panel {
        case .add: DeviceForm()
        case .edit(let device): DeviceForm(existing: device)
        case .settings: SettingsView()
        case .groups: GroupsView()
        case .create: CreateSession()
        case .review(let selection): ReviewView(selection: selection)
        }
    }
}

extension View {
    @ViewBuilder func presentationSizingIfAvailable() -> some View {
        if #available(iOS 18.0, *) { presentationSizing(.form) }
        else { self }
    }

    @ViewBuilder func lagoonField() -> some View {
        if #available(iOS 27.0, *) { textFieldStyle(.bordered) }
        else { textFieldStyle(.roundedBorder) }
    }
}

extension ToolbarItemPlacement {
    static var composeAction: ToolbarItemPlacement {
        if #available(iOS 27.0, *) { .topBarPinnedTrailing } else { .primaryAction }
    }
}

struct CancelButton: ToolbarContent {
    @Environment(\.dismiss) private var dismiss
    var body: some ToolbarContent {
        ToolbarItem(placement: .cancellationAction) { Button("Cancel", role: .cancel) { dismiss() } }
    }
}
