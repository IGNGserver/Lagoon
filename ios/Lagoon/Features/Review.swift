import SwiftUI

struct ReviewView: View {
    let selection: ReviewSelection
    @Environment(SessionStore.self) private var store
    @Environment(WindowModel.self) private var window
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @State private var ready = false
    @State private var deadline: Date?
    @State private var working = false
    @State private var permit: ReviewChoice?
    @State private var values: [String: Set<String>] = [:]
    @State private var custom: [String: String] = [:]
    @State private var issue: String?

    private var request: ReviewRequest { selection.request }
    private var valid: Bool {
        store.reviews[selection.key] == selection && store.connection(selection.key.session)?.id == selection.generation
    }

    var body: some View {
        Form {
            Section {
                Text(store.sourceName(selection.key.session.harnessID))
                Text(verbatim: request.directory).font(.body.monospaced()).textSelection(.enabled)
            } header: { Text("Destination") }
            if !valid {
                Label("Already handled or changed", systemImage: "clock.badge.checkmark")
            } else if request.kind == .hostOnly {
                Text("This request requires review on the host.")
            } else {
                Section {
                    if !request.title.isEmpty { Text(verbatim: request.title).font(.headline).textSelection(.enabled) }
                    if !request.detail.isEmpty {
                        Text(verbatim: request.detail).font(.body.monospaced()).textSelection(.enabled)
                    }
                    if (request.title + request.detail + request.directory).unicodeScalars.contains(where: {
                        (0x202A...0x202E).contains($0.value) || (0x2066...0x2069).contains($0.value)
                    }) { Label("Contains bidirectional control characters", systemImage: "exclamationmark.triangle") }
                    if let date = deadline ?? request.deadline {
                        let start = min(Date(), date)
                        Text(timerInterval: start...date, countsDown: true).monospacedDigit()
                    }
                }
                if !request.scope.isEmpty {
                    Section("Saved rule scope") {
                        Text(verbatim: request.scope.joined(separator: "\n")).font(.body.monospaced()).textSelection(.enabled)
                    }
                }
                Group {
                    if request.kind == .permission {
                        ForEach(request.choices) { choice in
                            Button(role: choice.destructive ? .destructive : nil) {
                                if choice.persistent { permit = choice } else { submit(.decision(choice.id)) }
                            } label: {
                                let kind = store.connection(selection.key.session)?.harness.protocolKind
                                if kind == .openCodeACP || kind == .antigravity {
                                    Text(verbatim: choice.label)
                                } else { Text(LocalizedStringKey(choice.label)) }
                            }
                            .accessibilityIdentifier("decision." + choice.id)
                        }
                    } else {
                        ForEach(request.fields) { field in question(field) }
                        Button("Submit Answers") { submit(.answers(rows)) }
                        if request.canDismiss { Button("Reject", role: .destructive) { submit(.reject) } }
                    }
                }.disabled(!ready || working || phase != .active)
                if let issue { Text(LocalizedStringKey(issue)).foregroundStyle(.red) }
            }
        }
        .navigationTitle("Review")
        .toolbar { CancelButton() }
        .task(id: phase) {
            if phase == .active && valid {
                do {
                    deadline = try await store.present(selection, scene: window.id)
                    ready = !Task.isCancelled
                    if let deadline {
                        try await Task.sleep(for: .seconds(max(0, deadline.timeIntervalSinceNow)))
                        ready = false
                        issue = SessionStore.message(ClientFailure.expired)
                    }
                } catch {
                    if !Task.isCancelled { issue = SessionStore.message(error) }
                }
            } else {
                ready = false
                store.dismiss(selection, scene: window.id)
            }
        }
        .onDisappear { store.dismiss(selection, scene: window.id) }
        .confirmationDialog("Allow future requests in this scope?", isPresented: Binding(get: { permit != nil },
                            set: { if !$0 { permit = nil } }), titleVisibility: .visible, presenting: permit) { choice in
            Button("Save Rule", role: .destructive) { submit(.decision(choice.id)) }
        }
    }

    private var rows: [[String]] {
        request.fields.map { field in
            let selected = values[field.id] ?? []
            var row = field.choices.map(\.id).filter { selected.contains($0) }
            if let answer = custom[field.id], !answer.isEmpty { row.append(answer) }
            return row
        }
    }

    private func question(_ field: ReviewField) -> some View {
        Section {
            ForEach(field.choices) { option in
                Button {
                    var ids = values[field.id] ?? []
                    if ids.contains(option.id) { ids.remove(option.id) }
                    else if field.multiple { ids.insert(option.id) }
                    else { ids = [option.id]; custom[field.id] = nil }
                    values[field.id] = ids
                } label: {
                    Label(option.label, systemImage: values[field.id]?.contains(option.id) == true ? "checkmark.circle.fill" : "circle")
                }
            }
            if field.allowText {
                TextField("Answer", text: Binding(get: { custom[field.id] ?? "" }, set: { text in
                    custom[field.id] = text
                    if !field.multiple && !text.isEmpty { values[field.id] = nil }
                }), axis: .vertical)
            }
        } header: { Text(verbatim: field.prompt) } footer: { if field.required { Text("Required") } }
    }

    private func submit(_ answer: ReviewAnswer) {
        guard ready, !working, valid else { return }
        working = true
        Task {
            defer { working = false }
            do {
                try await store.reply(selection, answer: answer, scene: window.id)
                dismiss()
            } catch { issue = SessionStore.message(error) }
        }
    }
}
