import SwiftUI

struct ServerStatsSettings: View {
    let device: ServerStatsDevice

    @State private var configuration: ServerStatsConfiguration?
    @State private var sources: [ServerStatsSource] = []
    @State private var unverifiedKey: Data?
    @State private var verificationCode = ""
    @State private var editor: ServerStatsSource?
    @State private var request: Task<Void, Never>?
    @State private var busy = false
    @State private var error: String?
    @State private var saved = false
    @State private var confirmReload = false

    private var client: ServerStatsProvisioning { ServerStatsProvisioning(device: device) }
    private var changed: Bool { configuration.map { $0.sources != sources } ?? false }

    var body: some View {
        Section {
            if let key = unverifiedKey {
                Text("Open Server Stats on the CoreBar and enter the setup code. If machine tiles are visible, tap CoreBar setup on the first tile.")
                    .font(.callout).foregroundStyle(.secondary)
                TextField("CoreBar setup code", text: $verificationCode)
                    .monospaced()
                Button("Verify CoreBar") { verify(key) }.disabled(busy || verificationCode.isEmpty)
            } else if configuration != nil {
                ForEach(sources) { source in sourceRow(source) }
                HStack {
                    Button("Add source") { editor = ServerStatsSource() }.disabled(sources.count >= 20)
                    Spacer()
                    Button("Save to CoreBar", action: save).disabled(!changed)
                }
                .disabled(busy)
            }
            HStack {
                Button(configuration == nil ? "Load sources" : "Reload from CoreBar") {
                    if changed { confirmReload = true } else { reload() }
                }.disabled(busy)
                if busy { ProgressView().controlSize(.small) }
            }
            if let error {
                StatusLabel(error, .failed)
            } else if saved {
                StatusLabel("Saved on the CoreBar.", .ok)
            }
        } header: {
            Text("Sources")
        } footer: {
            Footnote("The CoreBar connects directly to these servers and keeps updating when the Mac is off.")
        }
        .sheet(item: $editor) { source in
            ServerStatsSourceEditor(source: source, client: client) { edited in
                if let index = sources.firstIndex(where: { $0.id == edited.id }) {
                    sources[index] = edited
                } else {
                    sources.append(edited)
                }
                saved = false
            }
        }
        .confirmationDialog("Discard unsaved source changes?", isPresented: $confirmReload) {
            Button("Discard Changes", role: .destructive, action: reload)
        }
        .onAppear {
            if configuration == nil && unverifiedKey == nil && !busy { reload() }
        }
        .onDisappear {
            request?.cancel()
        }
    }

    private func sourceRow(_ source: ServerStatsSource) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 3) {
                Text(source.name)
                Text(source.provider.label).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button { move(source, by: -1) } label: { Image(systemName: "chevron.up") }
                .accessibilityLabel("Move \(source.name) up")
                .disabled(sources.first?.id == source.id)
            Button { move(source, by: 1) } label: { Image(systemName: "chevron.down") }
                .accessibilityLabel("Move \(source.name) down")
                .disabled(sources.last?.id == source.id)
            Button("Edit") { editor = source }
                .accessibilityLabel("Edit \(source.name)")
            Button(role: .destructive) {
                sources.removeAll { $0.id == source.id }
                saved = false
            } label: {
                Image(systemName: "trash")
            }
            .accessibilityLabel("Remove \(source.name)")
        }
        .buttonStyle(.borderless)
        .disabled(busy)
    }

    private func move(_ source: ServerStatsSource, by offset: Int) {
        guard let index = sources.firstIndex(where: { $0.id == source.id }),
              sources.indices.contains(index + offset) else { return }
        sources.swapAt(index, index + offset)
        saved = false
    }

    private func reload() {
        perform {
            saved = false
            let key = try await client.deviceKey()
            try Task.checkCancellation()
            guard key == device.trustedKey else {
                configuration = nil
                sources = []
                unverifiedKey = key
                verificationCode = ""
                return
            }
            let applied = try await client.list()
            configuration = applied
            sources = applied.sources
            unverifiedKey = nil
        }
    }

    private func verify(_ key: Data) {
        let entered = verificationCode.uppercased().filter { !$0.isWhitespace && $0 != "-" }
        guard entered == ServerStatsProvisioning.code(for: key) else {
            error = "That code does not match the selected CoreBar."
            return
        }
        device.trust(key)
        reload()
    }

    private func save() {
        guard let configuration else { return }
        let sourcesToSave = sources
        perform {
            let applied = try await client.save(sourcesToSave, revision: configuration.revision)
            self.configuration = applied
            sources = applied.sources
            saved = true
        }
    }

    private func perform(_ action: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy = true
        error = nil
        request = Task {
            defer { busy = false }
            do { try await action() }
            catch is CancellationError {}
            catch { self.error = error.localizedDescription }
        }
    }
}

private struct ServerStatsSourceEditor: View {
    @Environment(\.dismiss) private var dismiss

    let original: ServerStatsSource
    let client: ServerStatsProvisioning
    let apply: (ServerStatsSource) -> Void

    @State private var draft: ServerStatsSource
    @State private var inspection: ServerStatsInspection?
    @State private var request: Task<Void, Never>?
    @State private var busy = false
    @State private var error: String?

    init(source: ServerStatsSource, client: ServerStatsProvisioning, apply: @escaping (ServerStatsSource) -> Void) {
        original = source
        self.client = client
        self.apply = apply
        _draft = State(initialValue: source)
    }

    var body: some View {
        Form {
            Section("Connection") {
                Picker("Provider", selection: $draft.provider) {
                    ForEach(ServerStatsProvider.allCases) { provider in Text(provider.label).tag(provider) }
                }
                TextField("Display name", text: $draft.name)
                TextField("Server URL", text: $draft.url, prompt: Text("https://server.example"))
                TextField("Username", text: textBinding($draft.username, blank: nil))
                SecureField(draft.provider.secretLabel, text: textBinding($draft.secret, blank: nil))
                if hasSavedSecret {
                    if draft.secret == "" {
                        Button("Keep saved credential") { draft.secret = nil }
                    } else {
                        Button("Clear saved credential") { draft.secret = "" }
                    }
                }
                HStack {
                    Button("Test from CoreBar", action: inspect).disabled(busy || validatedSource == nil)
                    if busy { ProgressView().controlSize(.small) }
                }
                if let error {
                    StatusLabel(error, .failed)
                } else if inspection != nil {
                    StatusLabel("Connected from the CoreBar.", .ok)
                }
            }

            if draft.provider == .beszel {
                Section("Machine") {
                    Picker("System", selection: textBinding($draft.machineId, blank: nil)) {
                        Text("Choose a system").tag("")
                        ForEach(choices(inspection?.machines ?? [], current: draft.machineId)) { choice in
                            Text(choice.name).tag(choice.id)
                        }
                    }
                    if draft.machineId == nil { Footnote("Test the hub connection to list machines.") }
                }
            }

            if let inspection {
                temperatures(inspection)
            }

            Section("Disks & pools") {
                let all = choices(inspection?.storage ?? [], selected: draft.storageIds)
                let issues = inspection?.storageIssues ?? []
                ForEach(issues) { issue in
                    StatusLabel(issue.message, .attention)
                }
                if all.isEmpty && issues.isEmpty {
                    Footnote(inspection == nil ? "Test the connection to list the available storage." : "This source reported no storage.")
                }
                ForEach(all) { choice in
                    HStack {
                        Toggle(isOn: selection(for: choice.id)) {
                            LabeledContent(choice.name, value: storageDetail(choice))
                        }
                        if draft.storageIds.contains(choice.id) {
                            Button { moveStorage(choice.id, by: -1) } label: { Image(systemName: "chevron.up") }
                                .accessibilityLabel("Move \(choice.name) up")
                                .disabled(draft.storageIds.first == choice.id)
                            Button { moveStorage(choice.id, by: 1) } label: { Image(systemName: "chevron.down") }
                                .accessibilityLabel("Move \(choice.name) down")
                                .disabled(draft.storageIds.last == choice.id)
                        }
                    }
                    .buttonStyle(.borderless)
                }
            }
        }
        .formStyle(.grouped)
        .disabled(busy)
        .safeAreaInset(edge: .bottom) {
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Apply Source") {
                    guard let source = validatedSource else { return }
                    apply(source)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(busy || validatedSource == nil || (draft.provider == .beszel && draft.machineId == nil))
            }
            .padding()
            .background(.bar)
        }
        .frame(width: 560, height: 580)
        .onChange(of: draft.provider) { _ in
            draft.username = nil
            draft.secret = nil
            resetConnection()
        }
        .onChange(of: normalizedURL(draft.url)) { _ in resetConnection() }
        .onChange(of: draft.username) { _ in inspection = nil }
        .onChange(of: draft.secret) { _ in inspection = nil }
        .onChange(of: draft.machineId) { machine in
            draft.cpuSensor = nil
            draft.gpuSensor = nil
            draft.storageIds = []
            if machine != nil { inspect() }
        }
        .onDisappear { request?.cancel() }
    }

    private var hasSavedSecret: Bool {
        original.hasSecret == true && matchesOriginalConnection
    }

    private var matchesOriginalConnection: Bool {
        draft.provider == original.provider
            && normalizedURL(draft.url) == normalizedURL(original.url)
            && normalizedUsername(draft.username) == normalizedUsername(original.username)
    }

    private var validatedSource: ServerStatsSource? {
        var source = draft
        source.name = source.name.trimmingCharacters(in: .whitespacesAndNewlines)
        source.url = normalizedURL(source.url)
        source.username = normalizedUsername(source.username)
        guard !source.name.isEmpty,
              source.name.count <= 80,
              source.url.count <= 512,
              let endpoint = URLComponents(string: source.url),
              let host = endpoint.host, !host.isEmpty,
              endpoint.user == nil, endpoint.password == nil,
              endpoint.query == nil, endpoint.fragment == nil,
              let scheme = endpoint.scheme, ["http", "https"].contains(scheme) else { return nil }
        let hasCredential = source.secret.map { !$0.isEmpty } ?? hasSavedSecret
        if source.provider != .glances {
            guard hasCredential, source.username?.isEmpty == false else { return nil }
        }
        if hasCredential || source.username != nil {
            guard scheme != "http", hasCredential, source.username?.isEmpty == false else { return nil }
        }
        if !matchesOriginalConnection && source.secret == nil { source.secret = "" }
        return source
    }

    private func normalizedURL(_ url: String) -> String {
        String(url.trimmingCharacters(in: .whitespacesAndNewlines).reversed().drop(while: { $0 == "/" }).reversed())
    }

    private func normalizedUsername(_ username: String?) -> String? {
        guard let value = username?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        return value
    }

    private func resetConnection() {
        draft.machineId = nil
        draft.cpuSensor = nil
        draft.gpuSensor = nil
        draft.storageIds = []
        inspection = nil
        error = nil
    }

    private func inspect() {
        guard !busy, let source = validatedSource else { return }
        busy = true
        error = nil
        request = Task {
            defer { busy = false }
            do {
                let result = try await client.inspect(source)
                try Task.checkCancellation()
                inspection = result
            } catch is CancellationError {
            } catch {
                inspection = nil
                self.error = error.localizedDescription
            }
        }
    }

    private func temperatures(_ inspection: ServerStatsInspection) -> some View {
        Section("Temperature sensors") {
            sensorPicker("CPU", binding: $draft.cpuSensor, available: inspection.cpuSensors ?? [])
            sensorPicker("GPU", binding: $draft.gpuSensor, available: inspection.gpuSensors ?? [])
        }
    }

    private func sensorPicker(_ label: String, binding: Binding<String?>,
                              available: [ServerStatsInspection.Choice]) -> some View {
        Picker(label, selection: textBinding(binding, blank: nil)) {
            Text("Automatic").tag("")
            ForEach(choices(available, current: binding.wrappedValue)) { choice in
                Text(choice.name).tag(choice.id)
            }
        }
    }

    private func textBinding(_ binding: Binding<String?>, blank: String?) -> Binding<String> {
        Binding(get: { binding.wrappedValue ?? "" }, set: { binding.wrappedValue = $0.isEmpty ? blank : $0 })
    }

    private func choices(_ available: [ServerStatsInspection.Choice], current: String?) -> [ServerStatsInspection.Choice] {
        choices(available, selected: current.map { [$0] } ?? [])
    }

    private func choices(_ available: [ServerStatsInspection.Choice], selected: [String]) -> [ServerStatsInspection.Choice] {
        let chosen = selected.map { id in
            available.first { $0.id == id }
                ?? ServerStatsInspection.Choice(id: id, name: id, kind: nil, usedPercent: nil, capacityBytes: nil)
        }
        return chosen + available.filter { !selected.contains($0.id) }
    }

    private func selection(for id: String) -> Binding<Bool> {
        Binding(get: { draft.storageIds.contains(id) }, set: { isSelected in
            if isSelected {
                if !draft.storageIds.contains(id) { draft.storageIds.append(id) }
            } else {
                draft.storageIds.removeAll { $0 == id }
            }
        })
    }

    private func moveStorage(_ id: String, by offset: Int) {
        guard let index = draft.storageIds.firstIndex(of: id),
              draft.storageIds.indices.contains(index + offset) else { return }
        draft.storageIds.swapAt(index, index + offset)
    }

    private func storageDetail(_ choice: ServerStatsInspection.Choice) -> String {
        if let usedPercent = choice.usedPercent, usedPercent.isFinite { return "\(Int(usedPercent.rounded()))% used" }
        if let bytes = choice.capacityBytes { return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }
        return choice.kind?.capitalized ?? ""
    }
}
