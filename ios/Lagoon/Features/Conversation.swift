import SwiftUI

enum InspectorPage: String, Identifiable {
    case changes, files, activity
    var id: Self { self }
    var title: LocalizedStringKey {
        switch self { case .changes: "Changes"; case .files: "Files"; case .activity: "Activity" }
    }
}

struct Conversation: View {
    let key: SessionKey
    @Environment(SessionStore.self) private var store
    @Environment(WindowModel.self) private var window
    @Environment(SystemCoordinator.self) private var system
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.openWindow) private var openWindow
    @Environment(\.supportsMultipleWindows) private var multiple
    @State private var inspector: InspectorPage?
    @State private var following = true
    @State private var updates = 0
    @State private var loaded = false
    @State private var loading = false
    @State private var scrollID: String?
    @State private var stop: UUID?
    @State private var askingToFollow = false
    @State private var askRename = false
    @State private var title = ""
    @State private var change: SessionMutation?
    @State private var issue: String?

    private var session: RemoteSession? { store.library.sessions[key] }
    private var timeline: Timeline { store.timelines[key] ?? Timeline() }
    private var run: RunRecord? { store.library.ledger.runs[key] }
    private var link: Connection? { store.connection(key) }
    private var features: Set<HarnessFeature> { link?.features ?? [] }
    private var requests: [ReviewSelection] {
        store.reviews.values.filter { $0.key.session == key }.sorted { $0.id.requestID < $1.id.requestID }
    }

    var body: some View {
        Group {
            if let session {
                transcript(session)
                    .navigationTitle(session.title)
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar { actions(session) }
                    .modifier(ConversationInspector(key: key, session: session, page: $inspector))
                    .task(id: link?.id) {
                        store.draft(key, scene: window.id)
                        if link != nil { await refresh() }
                        loaded = true
                    }
            } else { ContentUnavailableView("Session unavailable", systemImage: "bubble.left") }
        }
        .onDisappear {
            if let scrollID { window.anchors[key] = scrollID }
            if store.viewing[window.id] == key { store.leave(window.id) }
        }
        .confirmationDialog("Stop this turn?", isPresented: Binding(get: { stop != nil },
                            set: { if !$0 { stop = nil } }), titleVisibility: .visible, presenting: stop) { runID in
            Button("Request Stop", role: .destructive) {
                guard let generation = link?.id else { return }
                Task { do { try await store.stop(key, generation: generation, runID: runID) } catch { store.report(error) } }
            }
        }
        .confirmationDialog("Show generic task status on the Lock Screen? Following another run replaces this one.",
                            isPresented: $askingToFollow, titleVisibility: .visible) {
            Button("Follow on Lock Screen") { store.follow(key) }
        }
        .alert("Rename Session", isPresented: $askRename) {
            TextField("Title", text: $title)
            Button("Rename") { mutate(.rename(title)) }.disabled(title.isEmpty)
            Button("Cancel", role: .cancel) {}
        }
        .confirmationDialog("Apply this change to the remote session?", isPresented: Binding(get: { change != nil },
                            set: { if !$0 { change = nil } }), titleVisibility: .visible, presenting: change) { action in
            Button("Apply Changes", role: .destructive) { mutate(action) }
        } message: { action in
            switch action {
            case .revert: Text("This stages a revert of the selected message and all later work, including file changes.")
            case .unrevert: Text("Restore the staged messages and file changes.")
            default: Text("This updates the session on every connected client.")
            }
        }
    }

    private func transcript(_ session: RemoteSession) -> some View {
        ScrollViewReader { reader in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 16) {
                    header(session)
                    if timeline.cursor != nil {
                        Button("Earlier Messages", systemImage: "arrow.up") {
                            following = false
                            Task { await refresh(earlier: true) }
                        }.disabled(loading)
                    }
                    if timeline.clipped { Text("History display limit reached").font(.footnote) }
                    if timeline.parts.isEmpty {
                        if loading { ProgressView("Loading history") }
                        else if loaded { Text(link == nil ? "History is unavailable offline." : "Start a conversation.").foregroundStyle(.secondary) }
                    }
                    ForEach(timeline.parts) { part in
                        TranscriptRow(part: part, settled: part.kind == .assistant && run?.display.active != true,
                                      paused: { following = false }, open: { child in
                            openChild(child)
                        }, revert: features.contains(.revert) && part.kind == .user ? { change = .revert(part.messageID) } : nil)
                        .id(part.id)
                    }
                    if let queue = store.queues[key], !queue.isEmpty { queued(queue) }
                    Color.clear.frame(height: 1).id("latest")
                }
                .scrollTargetLayout()
                .padding()
                .frame(maxWidth: 900, alignment: .leading)
            }
            .scrollPosition(id: $scrollID)
            .scrollDismissesKeyboard(.interactively)
            .simultaneousGesture(DragGesture(minimumDistance: 8).onChanged { _ in following = false })
            .onChange(of: loaded) { _, _ in
                if let anchor = window.anchors[key] { following = false; reader.scrollTo(anchor, anchor: .top) }
                else { reader.scrollTo("latest", anchor: .bottom) }
            }
            .onChange(of: timeline.revision) { _, _ in
                if following { reader.scrollTo("latest", anchor: .bottom) } else { updates += 1 }
            }
            .refreshable { await refresh() }
            .composerBar {
                VStack(spacing: 6) {
                    if !following {
                        Button {
                            following = true
                            updates = 0
                            withAnimation(reduceMotion ? nil : .default) { reader.scrollTo("latest", anchor: .bottom) }
                        } label: {
                            Label("Jump to Latest", systemImage: "arrow.down")
                            if updates > 0 { Text(updates.formatted()).monospacedDigit() }
                        }.buttonStyle(.bordered)
                    }
                    ForEach(requests.prefix(2)) { selection in
                        Button {
                            window.panel = .review(selection)
                        } label: {
                            Label(selection.request.kind == .permission ? "Review Permission" : "Review Question",
                                  systemImage: "checkmark.shield")
                                .frame(maxWidth: .infinity, minHeight: 32)
                        }.buttonStyle(.bordered).accessibilityIdentifier("review." + selection.request.id)
                    }
                    HStack(alignment: .bottom) {
                        // The split view's session list already pins New Session.
                        // Keep Changes in the detail column, outside toolbar overflow.
                        if sizeClass == .regular && features.contains(.changes) {
                            changesButton.labelStyle(.iconOnly).buttonStyle(.bordered)
                                .frame(minWidth: 44, minHeight: 44)
                        }
                        if let link, let session = self.session, features.contains(.send) {
                            Composer(key: key, link: link, session: session, inspector: $inspector, onStop: { stop = run?.id })
                                .id(link.id)
                        } else {
                            Button("Device Details", systemImage: "desktopcomputer") {
                                if let d = store.library.graph.devices.first(where: { $0.harnesses.contains { $0.id == key.harnessID } }) {
                                    window.show(.device(d.id), in: .devices)
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal).padding(.vertical, 6)
            }
        }
    }

    private func header(_ session: RemoteSession) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(store.sourceName(key.harnessID)).font(.subheadline.weight(.medium))
            Text(verbatim: session.directory).font(.caption.monospaced()).textSelection(.enabled)
            if link != nil { PhaseLabel(phase: run?.display ?? .idle) }
            else { Label("Offline · cached history", systemImage: "wifi.slash") }
            if let last = run?.verified ?? store.library.verified[key.harnessID] {
                HStack { Text("Last checked"); Text(last, style: .relative) }.font(.caption)
            }
            if let issue { Text(LocalizedStringKey(issue)).foregroundStyle(.red) }
            if system.activity.failed {
                Text("Live Activity unavailable. Monitoring continues in the app.")
            }
        }.foregroundStyle(.secondary)
    }

    private var changesButton: some View {
        Button("Changes", systemImage: "plus.forwardslash.minus") { inspector = .changes }
            .accessibilityIdentifier("changes")
    }

    @ToolbarContentBuilder private func actions(_ session: RemoteSession) -> some ToolbarContent {
        if sizeClass != .regular && features.contains(.changes) {
            ToolbarItem(placement: .composeAction) { changesButton }
        }
        ToolbarItem(placement: .primaryAction) {
            Menu("Session Actions", systemImage: "ellipsis") {
                Button("Activity", systemImage: "waveform") { inspector = .activity }
                if features.contains(.files) { Button("Files", systemImage: "folder") { inspector = .files } }
                Button("Refresh", systemImage: "arrow.clockwise") { Task { await refresh() } }.disabled(link == nil)
                if multiple { Button("Open in New Window", systemImage: "macwindow.badge.plus") { openWindow(value: key) } }
                #if LAGOON_LIVE
                if store.library.ledger.followed?.session == key {
                    Button("Stop Following", systemImage: "pin.slash") { store.follow(nil) }
                } else if session.parentID == nil && run?.display.active == true {
                    Button("Follow on Lock Screen", systemImage: "pin") { askingToFollow = true }
                        .disabled(!store.enabledAlerts(key) || !system.activity.available)
                }
                #endif
                if features.contains(.rename) { Button("Rename") { title = session.title; askRename = true } }
                if features.contains(.fork) { Button("Fork Session") { mutate(.fork) } }
                if features.contains(.unrevert) && session.revertedAt != nil { Button("Undo Revert") { change = .unrevert } }
                if features.contains(session.archived ? .restore : .archive) {
                    Button(session.archived ? "Restore" : "Archive") { change = .archive(!session.archived) }
                }
            }
        }
    }

    private func queued(_ items: [QueueItem]) -> some View {
        VStack(alignment: .leading) {
            Text("Queued Input").font(.headline)
            ForEach(items) { item in
                HStack {
                    Text(verbatim: item.text).lineLimit(4)
                    if item.hasAttachments { Image(systemName: "paperclip") }
                    if let link, link.canEditQueue {
                        Menu("Queued Input", systemImage: "ellipsis") {
                            Button("Steer") { update(item, link.id, steer: true) }
                            Button("Remove", role: .destructive) { update(item, link.id, steer: false) }
                        }
                    }
                }
            }
        }.padding().background(Color(uiColor: .secondarySystemBackground), in: .rect(cornerRadius: 12))
    }

    private func update(_ item: QueueItem, _ generation: UUID, steer: Bool) {
        Task {
            do { try await store.updateQueue(item, key: key, generation: generation, steer: steer) }
            catch { store.report(error) }
        }
    }

    private func refresh(earlier: Bool = false) async {
        loading = true
        defer { loading = false }
        do { try await store.refresh(key, earlier: earlier); issue = nil }
        catch { if !Task.isCancelled { issue = SessionStore.message(error) } }
    }

    private func openChild(_ id: String) {
        guard let link, let client = link.client else { return }
        let child = SessionKey(harnessID: key.harnessID, sessionID: id)
        Task {
            do {
                let row = try await client.session(id)
                guard store.current(link), row.id == id, store.viewing[window.id] == key else { return }
                store.library.sessions[child] = row
                window.show(.conversation(child), push: true)
            } catch { store.report(error) }
        }
    }

    private func mutate(_ action: SessionMutation) {
        guard let link else { return }
        Task {
            do {
                if let result = try await store.mutate(action, key: key, generation: link.id), result != key,
                   store.viewing[window.id] == key {
                    window.show(.conversation(result), push: true)
                }
            } catch { store.report(error) }
        }
    }
}

/// Let compact presentations receive the selected item directly. For a split
/// view, derive visibility during body evaluation so the selected page and
/// presentation change together even when the transcript itself stays still.
private struct ConversationInspector: ViewModifier {
    let key: SessionKey
    let session: RemoteSession
    @Binding var page: InspectorPage?
    @Environment(\.horizontalSizeClass) private var sizeClass

    func body(content: Content) -> some View {
        if sizeClass == .compact {
            content.sheet(item: $page) { selected in
                InspectorView(key: key, session: session, page: selected) { page = nil }
            }
        } else {
            let selected = page
            content.inspector(isPresented: Binding(
                get: { selected != nil },
                set: { if !$0 { page = nil } }
            )) {
                if let selected {
                    InspectorView(key: key, session: session, page: selected, inColumn: true) { page = nil }
                        .id(selected)
                        .inspectorColumnWidth(min: 260, ideal: 360, max: 530)
                }
            }
        }
    }
}

private extension View {
    @ViewBuilder func composerBar<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        if #available(iOS 26.0, *) { safeAreaBar(edge: .bottom, spacing: 0, content: content) }
        else { safeAreaInset(edge: .bottom, spacing: 0) { content().background(Color(uiColor: .systemBackground)) } }
    }
}

/// Keep active deltas cheap. Interpret only inline formatting in settled text.
/// Links and embedded media remain inert, and code always stays selectable.
private struct SettledReply: View {
    let source: String
    @State private var rendered: AttributedString?

    var body: some View {
        Group {
            if let rendered { Text(rendered) }
            else { Text(verbatim: source).font(source.contains("```") ? .body.monospaced() : .body) }
        }
        .task(id: source) {
            rendered = nil
            guard source.utf8.count <= 128 * 1024, !source.contains("```"),
                  !source.contains("!["), !source.contains("<") else { return }
            let result = await Task.detached(priority: .utility) { [source] in
                var text = try? AttributedString(markdown: source, options: .init(
                    interpretedSyntax: .inlineOnlyPreservingWhitespace))
                text?.link = nil
                return text
            }.value
            if !Task.isCancelled { rendered = result }
        }
    }
}

private struct TranscriptRow: View {
    let part: TimelinePart
    let settled: Bool
    let paused: () -> Void
    let open: (String) -> Void
    let revert: (() -> Void)?
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            switch part.kind {
            case .tool, .reasoning:
                DisclosureGroup(isExpanded: $expanded) {
                    VStack(alignment: .leading, spacing: 8) {
                        if let input = part.input { Text(verbatim: input) }
                        Text(verbatim: part.text)
                        if let id = part.childID { Button("Open Child Session") { open(id) } }
                    }.font(.body.monospaced()).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                } label: {
                    HStack {
                        if let title = part.title { Text(verbatim: title).font(.headline) }
                        else { Text(part.kind == .reasoning ? "Reasoning" : "Tool").font(.headline) }
                        Spacer()
                        if let status = part.status { Text(verbatim: status).font(.caption) }
                    }
                }.onChange(of: expanded) { _, open in if open { paused() } }
                    .onAppear { expanded = part.status == "error" || part.status == "waiting" }
            case .code, .patch: Text(verbatim: part.text).font(.body.monospaced()).textSelection(.enabled)
            case .error: Text(verbatim: part.text).foregroundStyle(.red).textSelection(.enabled)
            case .notice, .file: Label(part.text, systemImage: part.kind == .file ? "doc" : "info.circle").font(.footnote)
            case .assistant, .user:
                Text(part.kind == .user ? "You" : "Assistant").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    .accessibilityAddTraits(.isHeader)
                if settled {
                    SettledReply(source: part.text).textSelection(.enabled)
                } else { Text(verbatim: part.text).textSelection(.enabled) }
            }
            if part.truncated { Text("Output truncated").font(.caption) }
            HStack {
                Button("Copy", systemImage: "doc.on.doc") { UIPasteboard.general.string = part.text }
                if let revert { Button("Revert from Here", role: .destructive, action: revert) }
            }.font(.caption).buttonStyle(.borderless)
        }.frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 4)
    }
}
