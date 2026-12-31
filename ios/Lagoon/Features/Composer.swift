import SwiftUI
import PhotosUI
#if canImport(_PhotosUI_SwiftUI)
import _PhotosUI_SwiftUI
#endif
import UniformTypeIdentifiers
import ImageIO

struct Composer: View {
    let key: SessionKey
    let link: Connection
    let session: RemoteSession
    @Binding var inspector: InspectorPage?
    let onStop: () -> Void
    @Environment(SessionStore.self) private var store
    @Environment(WindowModel.self) private var window
    @Environment(\.dynamicTypeSize) private var textSize
    @State private var options = ComposerOptions()
    @State private var importFile = false
    @State private var photo: PhotosPickerItem?
    @State private var importPhoto = false
    @State private var takeover = false
    @State private var warning = false
    @State private var staging = false
    @FocusState private var focused: Bool

    private var editable: Bool { store.editors[key] == window.id && store.viewing[window.id] == key }
    private var active: Bool { store.library.ledger.runs[key]?.display.active == true }
    private var sending: Bool { store.writes.contains(key) }
    private var features: Set<HarnessFeature> { link.features }
    private var draft: Binding<Prompt> {
        Binding(get: { store.drafts[key] ?? Prompt(id: "", text: "") },
                set: { store.edit($0, key: key, scene: window.id) })
    }

    var body: some View {
        Group {
            if store.library.uncertain.contains(key) && !sending {
                VStack {
                    Text("Delivery is uncertain. Check history and queued input before trying again.").font(.callout)
                    Button("I Checked · Keep Draft") { store.acknowledgeUncertain(key) }
                }
            } else if editable {
                editor
            } else if store.drafts[key] != nil {
                Button("Edit Draft in This Window") { takeover = true }
            } else if store.storageProblem { Text("Draft unavailable") }
        }
        .confirmationDialog("Move editing here? The other window will become read-only.", isPresented: $takeover, titleVisibility: .visible) {
            Button("Move Here") {
                store.flush(key)
                if !store.dirty.contains(key) { store.editors[key] = window.id }
            }
        }
        .confirmationDialog("This turn may stop when its SSH channel closes or the app is suspended.",
                            isPresented: $warning, titleVisibility: .visible) { Button("Send") { submit() } }
        .task(id: link.id) {
            if let client = link.client, !features.isDisjoint(with: [.agents, .models, .commands]) {
                options = (try? await client.options(session)) ?? ComposerOptions()
            }
        }
        .fileImporter(isPresented: $importFile, allowedContentTypes: [.image, .text, .sourceCode, .json, .xml]) { result in
            guard case .success(let url) = result else { return }
            stage { try await AttachmentReader.file(url) }
        }
        .photosPicker(isPresented: $importPhoto, selection: $photo, matching: .images)
        .onChange(of: photo) { _, item in
            guard let item else { return }
            stage {
                guard let data = try await item.loadTransferable(type: Data.self) else { throw ClientFailure.invalidInput }
                return try await AttachmentReader.image(data, name: "Photo.jpg")
            }
            photo = nil
        }
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: 6) {
            if staging { ProgressView("Preparing attachment") }
            if !draft.wrappedValue.attachments.isEmpty || !draft.wrappedValue.references.isEmpty { tray }
            if let command = draft.wrappedValue.command { Text("/" + command).font(.caption.monospaced()) }
            if let model = draft.wrappedValue.model { Text(model.name).font(.caption).lineLimit(1) }
            if let agent = draft.wrappedValue.agent { Text(agent).font(.caption).lineLimit(1) }
            if active && features.contains(.steer) {
                Picker("Delivery", selection: draft.delivery) {
                    if features.contains(.queue) { Text("Queue").tag(Delivery.queue) }
                    Text("Steer").tag(Delivery.steer)
                }.pickerStyle(.segmented)
            }
            let layout = textSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading)) : AnyLayout(HStackLayout(alignment: .bottom))
            layout {
                menu
                TextField("Message", text: draft.text, axis: .vertical)
                    .lagoonField().lineLimit(1...6).focused($focused)
                    .accessibilityIdentifier("prompt")
                    .dropDestination(for: URL.self) { urls, _ in
                        guard let url = urls.first, urls.count == 1, url.isFileURL else { return false }
                        stage { try await AttachmentReader.file(url) }
                        return true
                    }
                HStack(spacing: 4) {
                    if active && features.contains(.interrupt) {
                        Button("Stop", systemImage: "stop.fill", role: .destructive, action: onStop)
                            .labelStyle(.iconOnly).frame(minWidth: 44, minHeight: 44)
                            .disabled(store.library.ledger.runs[key]?.stopping == true)
                    }
                    sendButton
                        .disabled(draft.wrappedValue.isEmpty || staging || sending || (active && !features.contains(.queue) && !features.contains(.steer)))
                }
            }
        }
        .disabled(sending)
        .onChange(of: active, initial: true) { _, active in
            if !active { draft.wrappedValue.delivery = .queue }
            else if !features.contains(.queue) && features.contains(.steer) { draft.wrappedValue.delivery = .steer }
        }
    }

    private var tray: some View {
        ScrollView(.horizontal) {
            HStack {
                ForEach(draft.wrappedValue.attachments) { item in
                    Button {
                        draft.wrappedValue.attachments.removeAll { $0.id == item.id }
                    } label: {
                        Label(item.name + " · " + item.data.count.formatted(.byteCount(style: .file)), systemImage: "xmark.circle")
                    }.accessibilityHint("Remove attachment")
                }
                ForEach(draft.wrappedValue.references, id: \.self) { file in
                    Button { draft.wrappedValue.references.removeAll { $0 == file } } label: {
                        Label(file, systemImage: "xmark.circle")
                    }.accessibilityHint("Remove reference")
                }
            }
        }.font(.footnote)
    }

    private var menu: some View {
        Menu("Prompt Options", systemImage: "plus") {
            if features.contains(.images) { Button("Photos", systemImage: "photo") { importPhoto = true } }
            if features.contains(.images) || features.contains(.textFiles) {
                Button("Import File", systemImage: "doc") { importFile = true }
            }
            if features.contains(.files) { Button("Workspace", systemImage: "folder") { inspector = .files } }
            if !options.models.isEmpty {
                Picker("Model", selection: draft.model) {
                    Text("Server default").tag(nil as ModelChoice?)
                    ForEach(options.models, id: \.self) { Text($0.name).tag(Optional($0)) }
                }
            }
            if !options.agents.isEmpty {
                Picker("Agent", selection: draft.agent) {
                    Text("Server default").tag(nil as String?)
                    ForEach(options.agents, id: \.self) { Text($0).tag(Optional($0)) }
                }
            }
            if !options.commands.isEmpty {
                Picker("Command", selection: draft.command) {
                    Text("Plain prompt").tag(nil as String?)
                    ForEach(options.commands, id: \.self) { Text("/" + $0).tag(Optional($0)) }
                }
            }
            Button("Hide Keyboard", systemImage: "keyboard.chevron.compact.down") { focused = false }
        }.labelStyle(.iconOnly).frame(minWidth: 44, minHeight: 44)
    }

    @ViewBuilder private var sendButton: some View {
        let button = Button {
            if link.harness.protocolKind.channelBound { warning = true } else { submit() }
        } label: {
            Label("Send", systemImage: "arrow.up").labelStyle(.iconOnly).frame(minWidth: 24, minHeight: 28)
        }.keyboardShortcut(.return, modifiers: .command).accessibilityIdentifier("send")
        if #available(iOS 26.0, *) { button.buttonStyle(.glassProminent) }
        else { button.buttonStyle(.borderedProminent) }
    }

    private func submit() {
        focused = false
        Task {
            do { try await store.send(key, generation: link.id, scene: window.id) }
            catch { store.report(error) }
        }
    }

    private func stage(_ read: @escaping @Sendable () async throws -> PromptAttachment) {
        guard !staging, !sending, editable else { return }
        staging = true
        Task {
            defer { staging = false }
            do {
                let file = try await read()
                guard editable, store.current(link), !sending else { return }
                guard features.contains(file.mime == "text/plain" ? .textFiles : .images) else { throw ClientFailure.unsupported }
                let items = draft.wrappedValue.attachments + [file]
                try InputPolicy.validate(items)
                draft.wrappedValue.attachments = items
            } catch { store.report(error) }
        }
    }
}

private enum AttachmentReader {
    static func file(_ url: URL) async throws -> PromptAttachment {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        guard let data = try handle.read(upToCount: InputPolicy.byteLimit + 1), data.count <= InputPolicy.byteLimit else {
            throw ClientFailure.tooLarge
        }
        if url.pathExtension.lowercased() != "svg", CGImageSourceCreateWithData(data as CFData, nil) != nil {
            return try await image(data, name: url.deletingPathExtension().lastPathComponent + ".jpg")
        }
        guard !data.contains(0), String(data: data, encoding: .utf8) != nil else { throw ClientFailure.unsupported }
        return PromptAttachment(name: url.lastPathComponent, mime: "text/plain", data: data)
    }

    static func image(_ data: Data, name: String) async throws -> PromptAttachment {
        guard data.count <= InputPolicy.byteLimit else { throw ClientFailure.tooLarge }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 2000
              ] as CFDictionary) else { throw ClientFailure.invalidInput }
        let result = NSMutableData()
        guard let out = CGImageDestinationCreateWithData(result, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw ClientFailure.invalidInput
        }
        CGImageDestinationAddImage(out, image, [kCGImageDestinationLossyCompressionQuality: 0.88] as CFDictionary)
        guard CGImageDestinationFinalize(out) else { throw ClientFailure.invalidInput }
        return PromptAttachment(name: name, mime: "image/jpeg", data: result as Data)
    }
}
