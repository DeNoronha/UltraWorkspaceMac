import Network
import SwiftUI

struct HomeAssistantConnectionSettings: Codable, Equatable {
    var baseURL = ""
    var allowLocalHTTP = false

    init() {}

    init(legacy: LegacyHomeAssistantSettings) {
        baseURL = [legacy.baseURL, legacy.externalURL, legacy.internalURL]
            .compactMap { $0.flatMap { try? Self.endpoint($0).absoluteString } }
            .first ?? ""
        allowLocalHTTP = legacy.allowLocalHTTP ?? false
    }

    var sanitizedForPersistence: Self {
        var copy = self
        copy.baseURL = (try? Self.endpoint(baseURL))?.absoluteString ?? ""
        return copy
    }

    func connectionURL(token: String) throws -> URL {
        let url = try Self.endpoint(baseURL)
        if url.scheme == "http", !allowLocalHTTP { throw HomeAssistantConnectionError.requiresHTTPOptIn }
        guard (1...4096).contains(token.utf8.count), token.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw HomeAssistantConnectionError.invalidToken
        }
        return url
    }

    private static func endpoint(_ raw: String) throws -> URL {
        let input = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard input.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil,
              input.utf8.count <= 512,
              !input.contains("\\"),
              var components = URLComponents(string: input),
              let scheme = components.scheme?.lowercased(), scheme == "https" || scheme == "http",
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil,
              components.port.map({ (1...65_535).contains($0) }) ?? true else {
            throw HomeAssistantConnectionError.invalidURL
        }
        components.scheme = scheme
        guard let url = components.url, url.absoluteString.utf8.count <= 512 else { throw HomeAssistantConnectionError.invalidURL }
        return url
    }
}


struct LegacyHomeAssistantSettings: Codable {
    var baseURL: String?
    var externalURL: String?
    var internalURL: String?
    var allowLocalHTTP: Bool?
    var entityID: String?
    var entityName: String?
    var iconMode: String?
    var onImage: String?
    var offImage: String?
}

struct HomeAssistantEntitySelection: Codable, Equatable, Identifiable {
    static let maximumConfiguredCount = 32

    var id = ""
    var name = ""

    static func supports(id: String) -> Bool {
        id.utf8.count <= 255 && id.wholeMatch(of: #/(?:light|switch)\.[a-z0-9_]+/#) != nil
    }

    var displayName: String { name.isEmpty ? id : name }

    var provisioningName: String? {
        let normalized = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...128).contains(normalized.utf8.count),
              normalized.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        return normalized
    }
}

private enum HomeAssistantConnectionError: LocalizedError {
    case invalidURL, requiresHTTPOptIn, invalidToken
    case localAddressRequired, rejectedToken, invalidResponse, unreachable

    var errorDescription: String? {
        switch self {
        case .invalidURL: "Enter the Home Assistant base URL, such as https://home.example.com."
        case .requiresHTTPOptIn: "Use HTTPS or allow HTTP for this local server."
        case .invalidToken: "Add a Home Assistant long-lived access token."
        case .localAddressRequired: "For HTTP, enter a local Home Assistant address."
        case .rejectedToken: "Home Assistant didn’t accept the token or its permissions."
        case .invalidResponse: "Home Assistant didn’t return its entity list. Check the base URL."
        case .unreachable: "This Mac couldn’t reach Home Assistant. Check the URL, network, and TLS certificate."
        }
    }
}

private enum HomeAssistantDiscovery {
    private struct StateResponse: Decodable {
        struct Attributes: Decodable {
            let friendlyName: String?
            enum CodingKeys: String, CodingKey { case friendlyName = "friendly_name" }
        }

        let id: String
        let attributes: Attributes
        enum CodingKeys: String, CodingKey { case id = "entity_id", attributes }
    }

    private final class RejectRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    static func entities(baseURL: URL, token: String) async throws -> [HomeAssistantEntitySelection] {
        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.timeoutIntervalForRequest = 10
        sessionConfig.timeoutIntervalForResource = 10
        sessionConfig.httpShouldSetCookies = false
        sessionConfig.urlCache = nil
        sessionConfig.urlCredentialStorage = nil
        let url = baseURL.appendingPathComponent("api").appendingPathComponent("states")
        var request = URLRequest(url: url)
        if url.scheme == "http" {
            request = try await localRequest(url: url)
            sessionConfig.connectionProxyDictionary = ["HTTPEnable": false, "HTTPSEnable": false, "SOCKSEnable": false]
        }
        try Task.checkCancellation()
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let session = URLSession(configuration: sessionConfig)
        defer { session.invalidateAndCancel() }
        let states: [StateResponse]
        do {
            let (bytes, response) = try await session.bytes(for: request, delegate: RejectRedirects())
            guard let status = (response as? HTTPURLResponse)?.statusCode else {
                throw HomeAssistantConnectionError.invalidResponse
            }
            if status == 401 || status == 403 { throw HomeAssistantConnectionError.rejectedToken }
            guard status == 200 else { throw HomeAssistantConnectionError.invalidResponse }
            var data = Data()
            for try await byte in bytes {
                guard data.count < 8 * 1024 * 1024 else { throw HomeAssistantConnectionError.invalidResponse }
                data.append(byte)
            }
            guard let decoded = try? JSONDecoder().decode([StateResponse].self, from: data) else {
                throw HomeAssistantConnectionError.invalidResponse
            }
            states = decoded
        } catch let error as HomeAssistantConnectionError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw HomeAssistantConnectionError.unreachable
        }
        return states.compactMap { item in
            guard HomeAssistantEntitySelection.supports(id: item.id) else { return nil }
            let name = item.attributes.friendlyName?.trimmingCharacters(in: .whitespacesAndNewlines)
            return HomeAssistantEntitySelection(id: item.id, name: name ?? "")
        }
    }

    // Use the checked numeric address for cleartext HTTP so a second DNS lookup cannot change its destination.
    private static func localRequest(url: URL) async throws -> URLRequest {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false), let host = components.host else {
            throw HomeAssistantConnectionError.invalidURL
        }
        let dnsName = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        let address = await Task.detached(priority: .utility) { localAddress(for: dnsName) }.value
        guard let address else { throw HomeAssistantConnectionError.localAddressRequired }
        components.host = address.contains(":") ? "[\(address)]" : address
        guard let localURL = components.url else { throw HomeAssistantConnectionError.invalidURL }
        var request = URLRequest(url: localURL)
        request.setValue(components.port.map { "\(host):\($0)" } ?? host, forHTTPHeaderField: "Host")
        return request
    }

    private static func localAddress(for name: String) -> String? {
        var hints = addrinfo()
        hints.ai_socktype = SOCK_STREAM
        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(name, nil, &hints, &result) == 0, let result else { return nil }
        defer { freeaddrinfo(result) }

        var current: UnsafeMutablePointer<addrinfo>? = result
        var ipv6: String?
        while let item = current?.pointee {
            current = item.ai_next
            var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(item.ai_addr, item.ai_addrlen, &hostname, socklen_t(hostname.count),
                              nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let address = String(decoding: hostname.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            if let ipv4 = IPv4Address(address) {
                let b = Array(ipv4.rawValue)
                if b[0] == 10 || b[0] == 127 || (b[0] == 192 && b[1] == 168) ||
                    (b[0] == 172 && (16...31).contains(b[1])) || (b[0] == 169 && b[1] == 254) {
                    return address
                }
            } else if ipv6 == nil, let parsed = IPv6Address(address) {
                let b = Array(parsed.rawValue)
                if address == "::1" || (b[0] & 0xfe) == 0xfc { ipv6 = address }
            }
        }
        return ipv6
    }
}

private struct AddHomeAssistantEntitiesSheet: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var settings: AppSettings
    @State private var entities: [HomeAssistantEntitySelection] = []
    @State private var selectedIDs: Set<String> = []
    @State private var query = ""
    @State private var loading = true
    @State private var error: String?
    @State private var refresh = 0

    private var availableEntities: [HomeAssistantEntitySelection] {
        let configured = Set(settings.homeAssistantEntities.map(\.id))
        return entities.filter { !configured.contains($0.id) }
    }

    private var visibleEntities: [HomeAssistantEntitySelection] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return availableEntities.filter {
            term.isEmpty || $0.displayName.localizedStandardContains(term) || $0.id.localizedStandardContains(term)
        }
    }

    private var selection: [HomeAssistantEntitySelection] { availableEntities.filter { selectedIDs.contains($0.id) } }
    private var slotsLeft: Int { HomeAssistantEntitySelection.maximumConfiguredCount - settings.homeAssistantEntities.count }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Add Home Assistant Entities").font(.headline)
            TextField("Search lights and switches", text: $query, prompt: Text("Name or entity ID"))
                .disabled(loading || error != nil || availableEntities.isEmpty)
            if loading {
                BusyLabel("Reading lights and switches…")
                Spacer()
            } else if let error {
                StatusLabel(error, .failed)
                Button("Try Again") { refresh += 1 }
                Spacer()
            } else if visibleEntities.isEmpty {
                Text(availableEntities.isEmpty ? "No more lights or switches to add." : "No matching entities.")
                    .foregroundStyle(.secondary)
                Spacer()
            } else {
                List(visibleEntities) { entity in
                    Toggle(isOn: Binding(get: { selectedIDs.contains(entity.id) }, set: { selected in
                        if selected { selectedIDs.insert(entity.id) }
                        else { selectedIDs.remove(entity.id) }
                    })) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(entity.displayName)
                            if entity.displayName != entity.id { Text(entity.id).font(.callout).foregroundStyle(.secondary) }
                        }
                    }
                    .toggleStyle(.checkbox)
                    .disabled(!selectedIDs.contains(entity.id) && selectedIDs.count >= slotsLeft)
                }
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(selection.count > 1 ? "Add \(selection.count)" : "Add") {
                    settings.addHomeAssistantEntities(selection)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(selection.isEmpty || selection.count > slotsLeft || loading)
            }
        }
        .padding(20)
        .frame(width: 490, height: 380)
        .task(id: refresh) { await loadEntities() }
    }

    private func loadEntities() async {
        loading = true
        error = nil
        do {
            let token = settings.homeAssistantToken
            let url = try settings.homeAssistantConnection.connectionURL(token: token)
            let result = try await HomeAssistantDiscovery.entities(baseURL: url, token: token)
            try Task.checkCancellation()
            entities = result.sorted { lhs, rhs in
                let comparison = lhs.displayName.localizedStandardCompare(rhs.displayName)
                return comparison == .orderedSame ? lhs.id < rhs.id : comparison == .orderedAscending
            }
        } catch {
            guard !Task.isCancelled else { return }
            self.error = error.localizedDescription
        }
        loading = false
    }
}

struct HomeAssistantAppSettings: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var settings: AppSettings
    @State private var testTask: Task<Void, Never>?
    @State private var connectionStatus: ConnectionStatus = .idle
    @State private var verificationCode = ""
    @State private var verificationError: String?
    @State private var showingVerification = false
    @State private var showingAddEntity = false
    @State private var applyTask: Task<Void, Never>?
    @State private var applyStatus: ApplyStatus = .idle

    private enum ConnectionStatus {
        case idle, connected, failed(String)
    }

    private enum ApplyStatus {
        case idle, unsaved, saved, failed(String)
    }

    private var configuration: HomeAssistantConnectionSettings { settings.homeAssistantConnection }
    private var hasValidConnection: Bool { (try? configuration.connectionURL(token: settings.homeAssistantToken)) != nil }
    private var canUseCoreBar: Bool {
        model.selectedCoreBar != nil && model.adbStatus.wifi == true && !model.adbStatus.unauthorized
    }

    @ViewBuilder var body: some View {
        connectionSection
        entitiesSection
    }

    private var entitiesSection: some View {
        let entities = settings.homeAssistantEntities
        let maximum = HomeAssistantEntitySelection.maximumConfiguredCount
        return Section {
            ForEach(entities) { entity in
                LabeledContent {
                    RemoveMark(title: entity.displayName) { settings.removeHomeAssistantEntity(id: entity.id) }
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(entity.displayName)
                        if entity.displayName != entity.id { Text(entity.id).font(.callout).foregroundStyle(.secondary) }
                    }
                }
            }
            Button("Add Entities…") { showingAddEntity = true }
                .disabled(!hasValidConnection || entities.count >= maximum)
                .sheet(isPresented: $showingAddEntity) { AddHomeAssistantEntitiesSheet().environmentObject(settings) }
            if entities.count >= maximum {
                StatusLabel("The CoreBar supports up to \(maximum) entities.", .info)
            }
            if model.homeAssistantAppReady { saveRow }
        } header: {
            Text("Entities")
        } footer: {
            Footnote("The CoreBar shows every entity in this list.")
        }
        .onChange(of: entities) { _ in applyStatus = .unsaved }
        .onChange(of: model.selectedSerial) { _ in resetSave() }
        .onDisappear { resetSave() }
    }

    private var connectionSection: some View {
        Section {
            TextField("Home Assistant URL", text: $settings.homeAssistantConnection.baseURL,
                      prompt: Text("https://home.example.com"))
            CredentialRow("Long-lived access token", value: Binding(
                get: { settings.homeAssistantToken },
                set: { value in
                    if !settings.saveHomeAssistantToken(value) {
                        connectionStatus = .failed("Deckhand couldn’t save the access token. Try again.")
                    }
                }), status: credentialStatus)
            if configuration.baseURL.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix("http://") || configuration.allowLocalHTTP {
                Toggle("Allow HTTP on the local network", isOn: $settings.homeAssistantConnection.allowLocalHTTP)
                if configuration.allowLocalHTTP {
                    StatusLabel("HTTP sends the access token in plain text on your network.", .attention)
                }
            }
            HStack {
                Button("Test from This Mac") { testConnection() }
                    .disabled(testTask != nil || settings.homeAssistantConnection.baseURL.isEmpty || settings.homeAssistantToken.isEmpty)
                if testTask != nil { BusyLabel("Connecting…") }
                switch connectionStatus {
                case .connected: StatusLabel("Connected", .ok)
                case .failed, .idle: EmptyView()
                }
            }
            if case .failed(let message) = connectionStatus { StatusLabel(message, .failed) }
        } header: {
            Text("Home Assistant connection")
        } footer: {
            Footnote("Create a long-lived access token in your Home Assistant profile.")
        }
        .onChange(of: configuration.baseURL) { _ in resetConnectionStatus() }
        .onChange(of: configuration.allowLocalHTTP) { _ in resetConnectionStatus() }
        .onChange(of: settings.homeAssistantToken) { _ in resetConnectionStatus() }
        .onDisappear { resetTest() }
    }

    private var saveRow: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Button("Save to CoreBar") { applyConnection() }
                    .primaryInline().disabled(!canSaveToCoreBar)
                if applyTask != nil { BusyLabel("Saving settings…") }
                else if case .saved = applyStatus { StatusLabel("Saved to CoreBar", .ok) }
                else if case .unsaved = applyStatus { StatusLabel("Changes to save", .info) }
            }
            if case .failed(let message) = applyStatus { StatusLabel(message, .failed) }
        }
        .sheet(isPresented: $showingVerification, onDismiss: clearVerification) { verificationSheet }
    }

    private var verificationSheet: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Verify Home Assistant").font(.headline)
            Text("Enter the code shown on the CoreBar to save your Home Assistant settings.")
                .foregroundStyle(.secondary)
            SecureField("Verification code", text: $verificationCode, prompt: Text("12 hexadecimal digits"))
                .monospaced()
                .disabled(applyTask != nil)
            if let verificationError { StatusLabel(verificationError, .failed) }
            HStack {
                if applyTask != nil { BusyLabel("Verifying…") }
                Spacer()
                Button("Cancel") { showingVerification = false }
                    .keyboardShortcut(.cancelAction)
                    .disabled(applyTask != nil)
                Button("Verify and Save") { applyConnection(code: verificationCode) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canVerifyCode)
            }
        }
        .padding(20)
        .frame(width: 400)
        .interactiveDismissDisabled(applyTask != nil)
    }

    private var canSaveToCoreBar: Bool {
        canUseCoreBar && hasValidConnection && applyTask == nil &&
            settings.homeAssistantEntities.count <= HomeAssistantEntitySelection.maximumConfiguredCount
    }

    private var credentialStatus: CredentialStatus {
        if case .connected = connectionStatus { return .working }
        return .unchecked
    }

    private func testConnection() {
        resetTest()
        let token = settings.homeAssistantToken
        let url: URL
        do { url = try settings.homeAssistantConnection.connectionURL(token: token) }
        catch { connectionStatus = .failed(error.localizedDescription); return }
        testTask = Task {
            do {
                _ = try await HomeAssistantDiscovery.entities(baseURL: url, token: token)
                guard !Task.isCancelled else { return }
                connectionStatus = .connected
            } catch {
                guard !Task.isCancelled else { return }
                connectionStatus = .failed(error.localizedDescription)
            }
            testTask = nil
        }
    }

    private func resetTest() {
        testTask?.cancel()
        testTask = nil
        connectionStatus = .idle
    }

    private var canVerifyCode: Bool {
        let normalized = verificationCode.filter { !$0.isWhitespace && $0 != "-" }
        return canSaveToCoreBar && normalized.utf8.count == 12 &&
            normalized.utf8.allSatisfy { (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }
    }

    private func applyConnection(code: String? = nil) {
        guard canSaveToCoreBar else { return }
        let configuration = self.configuration
        let entities = settings.homeAssistantEntities
        let token = settings.homeAssistantToken
        let serial = model.selectedSerial
        applyStatus = .idle
        verificationError = nil
        applyTask = Task {
            defer { if !Task.isCancelled { applyTask = nil } }
            guard !Task.isCancelled, serial == model.selectedSerial else { return }
            do {
                if let code {
                    try await model.verifyHomeAssistantSetupCode(code)
                    try Task.checkCancellation()
                    guard serial == model.selectedSerial else { return }
                    showingVerification = false
                }
                try await model.saveHomeAssistantConnection(configuration: configuration, token: token, entities: entities)
                guard !Task.isCancelled, serial == model.selectedSerial else { return }
                if configuration.baseURL == self.configuration.baseURL, configuration.allowLocalHTTP == self.configuration.allowLocalHTTP,
                   token == settings.homeAssistantToken, entities == settings.homeAssistantEntities {
                    applyStatus = .saved
                } else {
                    applyStatus = .unsaved
                }
            } catch HomeAssistantSetupError.verificationNeeded {
                guard !Task.isCancelled, serial == model.selectedSerial else { return }
                do {
                    try await model.showHomeAssistantSetupCode()
                    guard !Task.isCancelled, serial == model.selectedSerial else { return }
                    clearVerification()
                    showingVerification = true
                } catch {
                    guard !Task.isCancelled, serial == model.selectedSerial else { return }
                    applyStatus = .failed(error.localizedDescription)
                }
            } catch {
                guard !Task.isCancelled, serial == model.selectedSerial else { return }
                if showingVerification { verificationError = error.localizedDescription }
                else { applyStatus = .failed(error.localizedDescription) }
            }
        }
    }

    private func resetConnectionStatus() {
        resetTest()
        applyStatus = .unsaved
    }

    private func resetSave() {
        applyTask?.cancel()
        applyTask = nil
        applyStatus = .idle
        showingVerification = false
        clearVerification()
    }

    private func clearVerification() {
        verificationError = nil
        verificationCode = ""
    }
}
