import SwiftUI

struct InspectorView: View {
    let key: SessionKey
    let session: RemoteSession
    @State var page: InspectorPage
    var inColumn = false
    let close: () -> Void
    @Environment(SessionStore.self) private var store
    @Environment(WindowModel.self) private var window
    @Environment(\.dynamicTypeSize) private var textSize
    @State private var changes = [FileChange]()
    @State private var files = [SSHFile]()
    @State private var path = ""
    @State private var search = ""
    @State private var loading = false
    @State private var issue: String?
    @State private var revision = UUID()
    @State private var preview: Preview?
    private struct Preview: Identifiable {
        let id: String
        let text: String
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                HStack {
                    tabs
                    if inColumn {
                        // A split-view inspector can share the host toolbar.
                        // Keep dismissal within the column even when it narrows.
                        Button("Done", systemImage: "xmark", action: close)
                            .labelStyle(.iconOnly)
                            .buttonStyle(.bordered)
                            .buttonBorderShape(.circle)
                            .controlSize(.large)
                            .fixedSize()
                            .accessibilityIdentifier("closeChanges")
                    }
                }.padding()
                if loading { ProgressView("Loading").padding() }
                else if let issue {
                    ContentUnavailableView {
                        Label(LocalizedStringKey(issue), systemImage: "exclamationmark.triangle")
                    } actions: { Button("Retry") { revision = UUID() } }
                } else {
                    switch page {
                    case .changes: changeList
                    case .activity: activity
                    case .files: fileList
                    }
                }
            }
            .navigationTitle(page.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if !inColumn {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done", action: close).accessibilityIdentifier("closeChanges")
                    }
                }
            }
            .task(id: revision) { await refresh() }
            .onChange(of: page) { _, _ in revision = UUID() }
            .onChange(of: key) { _, _ in path = ""; revision = UUID() }
            .sheet(item: $preview) { item in
                NavigationStack {
                    ScrollView { Text(verbatim: item.text).font(.body.monospaced()).textSelection(.enabled).padding() }
                        .navigationTitle(item.id)
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) { Button("Done") { preview = nil } }
                            if store.connection(key)?.features.contains(.references) == true && store.editors[key] == window.id {
                                ToolbarItem(placement: .confirmationAction) {
                                    Button("Reference in Prompt") {
                                        if var draft = store.drafts[key], !draft.references.contains(item.id) {
                                            draft.references.append(item.id)
                                            store.edit(draft, key: key, scene: window.id)
                                        }
                                        preview = nil
                                        close()
                                    }
                                }
                            }
                        }
                }
            }
        }
    }

    @ViewBuilder private var tabs: some View {
        let features = store.connection(key)?.features ?? []
        let picker = Picker("Show", selection: $page) {
            if features.contains(.changes) { Text("Changes").tag(InspectorPage.changes) }
            if features.contains(.files) { Text("Files").tag(InspectorPage.files) }
            Text("Activity").tag(InspectorPage.activity)
        }
        if textSize.isAccessibilitySize { picker.pickerStyle(.menu) }
        else {
            ViewThatFits(in: .horizontal) {
                if #available(iOS 27.0, *) { picker.pickerStyle(.tabs) }
                else { picker.pickerStyle(.segmented) }
                picker.pickerStyle(.menu)
            }
        }
    }

    private var changeList: some View {
        List {
            if changes.isEmpty { ContentUnavailableView("No changes", systemImage: "doc") }
            ForEach(changes) { file in
                NavigationLink {
                    PatchView(file: file)
                } label: {
                    VStack(alignment: .leading) {
                        Text(verbatim: file.path).font(.body.monospaced())
                        Text("+\(file.additions)   −\(file.deletions)").monospacedDigit().font(.caption)
                    }
                }.accessibilityIdentifier(file.path)
            }
        }
    }

    private var fileList: some View {
        List {
            Text(verbatim: session.directory + (path.isEmpty ? "" : "/" + path)).font(.caption.monospaced())
            if !path.isEmpty {
                Button("Up One Folder", systemImage: "arrow.up") {
                    path = path.split(separator: "/").dropLast().joined(separator: "/")
                    revision = UUID()
                }
            }
            ForEach(files.filter { search.isEmpty || $0.name.localizedCaseInsensitiveContains(search) }, id: \.name) { file in
                Button {
                    let target = path.isEmpty ? file.name : path + "/" + file.name
                    if file.isDirectory { path = target; revision = UUID(); search = "" }
                    else { Task { await show(target) } }
                } label: {
                    Label(file.name, systemImage: file.isDirectory ? "folder" : "doc")
                }
            }
        }.searchable(text: $search, prompt: "Files in this folder")
    }

    private var activity: some View {
        List {
            if let run = store.library.ledger.runs[key] {
                PhaseLabel(phase: run.display)
                LabeledContent("Last checked") { Text(run.verified, style: .relative) }
                if run.pendingInput { Text("Waiting for server") }
            }
            ForEach(store.library.ledger.notices.filter { $0.session == key }) { notice in
                HStack { PhaseLabel(phase: notice.phase); Spacer(); Text(notice.date, style: .time) }
            }
            if let muted = store.library.graph.route(key.harnessID)?.1.notifications, !muted {
                Text("Task notifications are off for this Harness.")
            }
        }
    }

    private func refresh() async {
        let version = revision
        loading = true
        issue = nil
        defer { if version == revision { loading = false } }
        do {
            guard let link = store.connection(key), let client = link.client, let lease = link.lease else {
                throw ClientFailure.disconnected
            }
            switch page {
            case .changes:
                let rows = try await client.changes(session)
                if store.current(link), version == revision { changes = rows }
            case .files:
                let rows = try await lease.listFiles(root: session.directory, path: path)
                if store.current(link), version == revision { files = rows }
            case .activity: break
            }
        } catch { if version == revision { issue = SessionStore.message(error) } }
    }

    private func show(_ path: String) async {
        guard let link = store.connection(key), let lease = link.lease else { return }
        do {
            let data = try await lease.readFile(root: session.directory, path: InputPolicy.relativePath(path), limit: 512 * 1024)
            guard store.current(link) else { return }
            if let text = String(data: data, encoding: .utf8), !data.contains(0) {
                preview = Preview(id: path, text: text)
            } else { issue = "Binary preview is unavailable." }
        } catch { issue = SessionStore.message(error) }
    }
}

private struct PatchView: View {
    let file: FileChange
    @State private var wrap = true
    @Environment(\.colorSchemeContrast) private var contrast
    var body: some View {
        ScrollView(wrap ? .vertical : [.vertical, .horizontal]) {
            LazyVStack(alignment: .leading, spacing: 2) {
                if file.expired { Text("This diff expired on the host.") }
                else if file.binary || file.patch.isEmpty { Text("Binary or unavailable patch") }
                else {
                    if file.truncated { Text("Only part of the patch is available.").bold() }
                    let lines = file.patch.components(separatedBy: "\n")
                    ForEach(lines.indices, id: \.self) { index in
                        let line = lines[index]
                        HStack(alignment: .top) {
                            Text((index + 1).formatted()).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                            Text(verbatim: line).font(.body.monospaced()).fixedSize(horizontal: !wrap, vertical: true)
                        }
                        .accessibilityElement(children: .combine)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(line.hasPrefix("+") ? Color.green.opacity(contrast == .increased ? 0.22 : 0.12) :
                                      line.hasPrefix("-") ? Color.red.opacity(contrast == .increased ? 0.22 : 0.12) : Color.clear)
                    }
                }
            }.textSelection(.enabled).padding()
        }.navigationTitle(file.path)
            .toolbar {
                Toggle("Wrap Lines", isOn: $wrap)
                Button("Copy", systemImage: "doc.on.doc") { UIPasteboard.general.string = file.patch }
            }
    }
}
