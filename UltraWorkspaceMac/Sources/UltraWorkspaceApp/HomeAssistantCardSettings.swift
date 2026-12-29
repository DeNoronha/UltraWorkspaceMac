import AppKit
import Foundation
import ImageIO
import Network
import SwiftUI
import UniformTypeIdentifiers

struct HomeAssistantCardConfiguration: Codable, Equatable {
    var baseURL = ""
    var entityID = ""
    var entityName = ""
    var allowLocalHTTP = false
    var iconMode: HomeAssistantCardIconMode = .light
    var onImage = ""
    var offImage = ""

    private enum CodingKeys: String, CodingKey {
        case baseURL, entityID, entityName, allowLocalHTTP, iconMode, onImage, offImage
    }

    private enum DualURLKeys: String, CodingKey { case externalURL, internalURL }

    init() {}

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let dual = try decoder.container(keyedBy: DualURLKeys.self)
        let savedURLs = [
            try values.decodeIfPresent(String.self, forKey: .baseURL),
            try dual.decodeIfPresent(String.self, forKey: .externalURL),
            try dual.decodeIfPresent(String.self, forKey: .internalURL)
        ]
        baseURL = savedURLs.compactMap { saved in
            saved.flatMap { (try? Self.endpoint($0))?.absoluteString }
        }.first ?? ""
        entityID = try values.decodeIfPresent(String.self, forKey: .entityID) ?? ""
        entityName = try values.decodeIfPresent(String.self, forKey: .entityName) ?? ""
        allowLocalHTTP = try values.decodeIfPresent(Bool.self, forKey: .allowLocalHTTP) ?? false
        iconMode = try values.decodeIfPresent(HomeAssistantCardIconMode.self, forKey: .iconMode) ?? .light
        onImage = try values.decodeIfPresent(String.self, forKey: .onImage) ?? ""
        offImage = try values.decodeIfPresent(String.self, forKey: .offImage) ?? ""
    }

    var sanitizedForPersistence: Self {
        var copy = self
        copy.baseURL = (try? Self.endpoint(baseURL))?.absoluteString ?? ""
        return copy
    }

    var displayName: String {
        if !entityName.isEmpty { return entityName }
        return entityID.isEmpty ? "Home Assistant" : entityID
    }

    static func supports(entityID: String) -> Bool {
        entityID.utf8.count <= 255 && entityID.wholeMatch(of: #/(?:light|switch)\.[a-z0-9_]+/#) != nil
    }

    func connection(token: String) throws -> HomeAssistantCardConnection {
        let url = try connectionURL(token: token)
        guard Self.supports(entityID: entityID) else {
            throw HomeAssistantCardSetupError.chooseEntity
        }
        return HomeAssistantCardConnection(baseURL: url, entityID: entityID, allowLocalHTTP: allowLocalHTTP)
    }

    func connectionURL(token: String) throws -> URL {
        let url = try Self.endpoint(baseURL)
        if url.scheme == "http", !allowLocalHTTP { throw HomeAssistantCardSetupError.requiresHTTPOptIn }
        guard (1...4096).contains(token.utf8.count), token.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw HomeAssistantCardSetupError.invalidToken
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
            throw HomeAssistantCardSetupError.invalidURL
        }
        components.scheme = scheme
        guard let url = components.url, url.absoluteString.utf8.count <= 512 else { throw HomeAssistantCardSetupError.invalidURL }
        return url
    }
}

struct HomeAssistantCardConnection {
    let baseURL: URL
    let entityID: String
    let allowLocalHTTP: Bool
}

enum HomeAssistantCardIconMode: String, Codable, CaseIterable, Identifiable {
    case light, `switch`, custom

    var id: Self { self }

    var title: String {
        switch self {
        case .light: "Home Assistant light"
        case .switch: "Home Assistant switch"
        case .custom: "Custom on/off"
        }
    }
}

enum HomeAssistantCardState: String, Codable {
    case on, off, unavailable

    var title: String { rawValue.capitalized }
}

struct HomeAssistantEntitySelection: Codable, Equatable, Identifiable {
    static let maximumConfiguredCount = 32

    var id = ""
    var name = ""

    var displayName: String { name.isEmpty ? id : name }

    func menuTitle(among entities: [Self]) -> String {
        if displayName != id, entities.contains(where: { $0.id != id && $0.displayName == displayName }) {
            return "\(displayName) (\(id))"
        }
        return displayName
    }

    var provisioningName: String? {
        let normalized = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...128).contains(normalized.utf8.count),
              normalized.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        return normalized
    }
}

private enum HomeAssistantCardSetupError: LocalizedError {
    case invalidURL, requiresHTTPOptIn, invalidToken, chooseEntity, invalidImage
    case localAddressRequired, rejectedToken, invalidResponse, unreachable

    var errorDescription: String? {
        switch self {
        case .invalidURL: "Enter the Home Assistant base URL, such as https://home.example.com."
        case .requiresHTTPOptIn: "Use HTTPS or allow HTTP for this local server."
        case .invalidToken: "Add a Home Assistant long-lived access token."
        case .chooseEntity: "Select a Home Assistant light or switch."
        case .invalidImage: "Choose a readable image under 12 MB."
        case .localAddressRequired: "For HTTP, enter a local Home Assistant address."
        case .rejectedToken: "Home Assistant didn’t accept the token or its permissions."
        case .invalidResponse: "Home Assistant didn’t return its entity list. Check the base URL."
        case .unreachable: "This Mac couldn’t reach Home Assistant. Check the URL, network, and TLS certificate."
        }
    }
}

private enum HomeAssistantCardDiscovery {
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
                throw HomeAssistantCardSetupError.invalidResponse
            }
            if status == 401 || status == 403 { throw HomeAssistantCardSetupError.rejectedToken }
            guard status == 200 else { throw HomeAssistantCardSetupError.invalidResponse }
            var data = Data()
            for try await byte in bytes {
                guard data.count < 8 * 1024 * 1024 else { throw HomeAssistantCardSetupError.invalidResponse }
                data.append(byte)
            }
            guard let decoded = try? JSONDecoder().decode([StateResponse].self, from: data) else {
                throw HomeAssistantCardSetupError.invalidResponse
            }
            states = decoded
        } catch let error as HomeAssistantCardSetupError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw HomeAssistantCardSetupError.unreachable
        }
        return states.compactMap { item in
            guard HomeAssistantCardConfiguration.supports(entityID: item.id) else { return nil }
            let name = item.attributes.friendlyName?.trimmingCharacters(in: .whitespacesAndNewlines)
            return HomeAssistantEntitySelection(id: item.id, name: name ?? "")
        }
    }

    // Use the checked numeric address for cleartext HTTP so a second DNS lookup cannot change its destination.
    private static func localRequest(url: URL) async throws -> URLRequest {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false), let host = components.host else {
            throw HomeAssistantCardSetupError.invalidURL
        }
        let dnsName = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        let address = await Task.detached(priority: .utility) { localAddress(for: dnsName) }.value
        guard let address else { throw HomeAssistantCardSetupError.localAddressRequired }
        components.host = address.contains(":") ? "[\(address)]" : address
        guard let localURL = components.url else { throw HomeAssistantCardSetupError.invalidURL }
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

@MainActor
enum HomeAssistantCard {
    static let size = 240

    static func render(configuration: HomeAssistantCardConfiguration, state: HomeAssistantCardState) -> [UInt8]? {
        let accent: NSColor = switch state {
        case .on: .systemTeal
        case .off: .white.withAlphaComponent(0.65)
        case .unavailable: .systemOrange
        }
        return CardKit.draw(size: size, accent: (CardKit.c(0.10, 0.22, 0.42), CardKit.c(0.04, 0.08, 0.16)),
                            title: configuration.displayName, icon: "house") { _, width, height in
            let iconBox = CGRect(x: width * 0.37, y: height * 0.52, width: width * 0.26, height: width * 0.26)
            if state == .unavailable {
                CardKit.symbol("exclamationmark.circle", color: accent, rect: iconBox)
            } else if let icon = icon(configuration: configuration, state: state) {
                let scale = min(iconBox.width / icon.size.width, iconBox.height / icon.size.height)
                let w = icon.size.width * scale
                let h = icon.size.height * scale
                let rect = CGRect(x: iconBox.midX - w / 2, y: iconBox.midY - h / 2, width: w, height: h)
                if configuration.iconMode == .custom { icon.draw(in: rect) }
                else { CardKit.tintedImage(icon, color: accent, rect: rect) }
            }
            CardKit.centered(state.title, width * 0.13, .bold, .white, W: width, centerY: height * 0.34)
        }
    }

    private static func icon(configuration: HomeAssistantCardConfiguration, state: HomeAssistantCardState) -> NSImage? {
        guard state != .unavailable else { return nil }
        let on = state == .on
        let path: String
        switch configuration.iconMode {
        case .light: path = on ? lightOn : lightOff
        case .switch: path = on ? switchOn : switchOff
        case .custom: return HomeAssistantCardAssets.image(named: on ? configuration.onImage : configuration.offImage)
        }
        let svg = """
        <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24"><path d="\(path)"/></svg>
        """
        return NSImage(data: Data(svg.utf8))
    }

    // Material Design Icons v7.4.47. See docs/licenses/home-assistant-mdi.txt for source and license.
    private static let lightOn = "M12,2A7,7 0 0,0 5,9C5,11.38 6.19,13.47 8,14.74V17A1,1 0 0,0 9,18H15A1,1 0 0,0 16,17V14.74C17.81,13.47 19,11.38 19,9A7,7 0 0,0 12,2M9,21A1,1 0 0,0 10,22H14A1,1 0 0,0 15,21V20H9V21Z"
    private static let lightOff = "M12,2C9.76,2 7.78,3.05 6.5,4.68L16.31,14.5C17.94,13.21 19,11.24 19,9A7,7 0 0,0 12,2M3.28,4L2,5.27L5.04,8.3C5,8.53 5,8.76 5,9C5,11.38 6.19,13.47 8,14.74V17A1,1 0 0,0 9,18H14.73L18.73,22L20,20.72L3.28,4M9,20V21A1,1 0 0,0 10,22H14A1,1 0 0,0 15,21V20H9Z"
    private static let switchOn = "M18.4 1.6C18 1.2 17.5 1 17 1H7C6.5 1 6 1.2 5.6 1.6C5.2 2 5 2.5 5 3V21C5 21.5 5.2 22 5.6 22.4C6 22.8 6.5 23 7 23H17C17.5 23 18 22.8 18.4 22.4C18.8 22 19 21.5 19 21V3C19 2.5 18.8 2 18.4 1.6M16 7C16 7.6 15.6 8 15 8H9C8.4 8 8 7.6 8 7V5C8 4.4 8.4 4 9 4H15C15.6 4 16 4.4 16 5V7Z"
    private static let switchOff = "M5.6 1.6C6 1.2 6.5 1 7 1H17C17.5 1 18 1.2 18.4 1.6C18.8 2 19 2.5 19 3V21C19 21.5 18.8 22 18.4 22.4C18 22.8 17.5 23 17 23H7C6.5 23 6 22.8 5.6 22.4C5.2 22 5 21.5 5 21V3C5 2.5 5.2 2 5.6 1.6M8 3C7.4 3 7 3.4 7 4V20C7 20.6 7.4 21 8 21H16C16.6 21 17 20.6 17 20V4C17 3.4 16.6 3 16 3H8M8 17C8 16.4 8.4 16 9 16H15C15.6 16 16 16.4 16 17V19C16 19.6 15.6 20 15 20H9C8.4 20 8 19.6 8 19V17Z"
}

@MainActor
enum HomeAssistantCardAssets {
    private static var folder: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("UltraWorkspaceMac", isDirectory: true)
            .appendingPathComponent("HomeAssistantIcons", isDirectory: true)
    }

    private static func url(named name: String) -> URL? {
        guard name.hasSuffix(".png"), UUID(uuidString: String(name.dropLast(4))) != nil else { return nil }
        return folder.appendingPathComponent(name)
    }

    static func hasImage(named name: String) -> Bool { image(named: name) != nil }

    static func image(named name: String) -> NSImage? {
        guard let url = url(named: name), let image = NSImage(contentsOf: url), image.isValid,
              image.size.width > 0, image.size.height > 0 else { return nil }
        return image
    }

    static func importImage(from sourceURL: URL) throws -> String {
        let values = try sourceURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values.isRegularFile == true, let size = values.fileSize, (1...12_000_000).contains(size),
              let source = CGImageSourceCreateWithURL(sourceURL as CFURL, nil),
              let bitmap = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 480,
              ] as CFDictionary),
              let png = NSBitmapImageRep(cgImage: bitmap).representation(using: .png, properties: [:]) else {
            throw HomeAssistantCardSetupError.invalidImage
        }
        let name = UUID().uuidString + ".png"
        let directory = folder
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try png.write(to: directory.appendingPathComponent(name), options: .atomic)
        return name
    }

    static func removeImage(named name: String) {
        guard let url = url(named: name) else { return }
        try? FileManager.default.removeItem(at: url)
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
            let url = try settings.homeAssistantCard.connectionURL(token: token)
            let result = try await HomeAssistantCardDiscovery.entities(baseURL: url, token: token)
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

struct HomeAssistantCardSettings: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var settings: AppSettings
    @State private var iconError: String?

    private var configuration: HomeAssistantCardConfiguration { settings.homeAssistantCard }
    private var bridgeReady: Bool { model.adbStatus.wifi == true && !model.adbStatus.unauthorized }

    private var appStatus: (String, StatusKind) {
        guard model.selectedCoreBar != nil else { return ("No CoreBar selected", .info) }
        let status = model.vivoCubeHelper
        if let installed = status.installed {
            return status.updateAvailable ? ("Update available", .update) : ("Installed \(installed.name)", .ok)
        }
        if status.checkedAt != nil { return ("Not installed", .attention) }
        return ("Install status unavailable", .info)
    }

    var body: some View {
        let entities = settings.homeAssistantEntities
        return Section {
            Picker("Entity", selection: Binding(
                get: { entities.contains { $0.id == configuration.entityID } ? configuration.entityID : "" },
                set: selectEntity)) {
                    Text("Choose an entity").tag("")
                    ForEach(entities) { entity in Text(entity.menuTitle(among: entities)).tag(entity.id) }
                }
                .disabled(entities.isEmpty)
            Picker("Icon", selection: $settings.homeAssistantCard.iconMode) {
                ForEach(HomeAssistantCardIconMode.allCases) { mode in Text(mode.title).tag(mode) }
            }
            if configuration.iconMode == .custom {
                customIconRow(state: .on, name: configuration.onImage, keyPath: \.onImage)
                customIconRow(state: .off, name: configuration.offImage, keyPath: \.offImage)
                if let iconError { StatusLabel(iconError, .failed) }
            }
            LabeledContent("CoreBar app") {
                HStack {
                    if model.vivoCubeHelperBusy != nil && model.vivoCubeHelper.checkedAt == nil {
                        BusyLabel("Checking…")
                    } else {
                        StatusLabel(appStatus.0, appStatus.1)
                    }
                    Button("Open Home Assistant in Apps") { model.openHomeAssistantApp() }
                }
            }
        } header: {
            Text("Home Assistant")
        } footer: {
            if entities.isEmpty { Footnote("Add a light or switch to Home Assistant in Apps.") }
        }
        .task(id: model.selectedSerial) { refreshAppStatus() }
        .onChange(of: bridgeReady) { ready in
            if ready { refreshAppStatus() }
        }
    }

    private func refreshAppStatus() {
        if model.selectedCoreBar != nil { model.checkVivoCubeHelper() }
    }

    private func selectEntity(_ id: String) {
        if !id.isEmpty, !settings.homeAssistantEntities.contains(where: { $0.id == id }) { return }
        var updated = configuration
        updated.entityID = id
        updated.entityName = settings.homeAssistantEntities.first { $0.id == id }?.name ?? ""
        settings.homeAssistantCard = updated
    }

    private func customIconRow(state: HomeAssistantCardState, name: String,
                               keyPath: WritableKeyPath<HomeAssistantCardConfiguration, String>) -> some View {
        LabeledContent("\(state.title) image") {
            let exists = HomeAssistantCardAssets.hasImage(named: name)
            HStack {
                Text(exists ? "Added" : "Choose an image").foregroundStyle(.secondary)
                Button(exists ? "Change…" : "Choose…") { chooseImage(state, keyPath: keyPath) }
                    .accessibilityLabel("\(exists ? "Change" : "Choose") \(state.title.lowercased()) image")
            }
        }
    }

    private func chooseImage(_ state: HomeAssistantCardState,
                             keyPath: WritableKeyPath<HomeAssistantCardConfiguration, String>) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = false
        panel.message = "Choose an image for the \(state.title.lowercased()) state."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let name = try HomeAssistantCardAssets.importImage(from: url)
            let oldName = configuration[keyPath: keyPath]
            settings.homeAssistantCard[keyPath: keyPath] = name
            HomeAssistantCardAssets.removeImage(named: oldName)
            iconError = nil
        } catch {
            iconError = "The image couldn’t be copied. Choose a readable image under 12 MB."
        }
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

    private var configuration: HomeAssistantCardConfiguration { settings.homeAssistantCard }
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
            Footnote("The CoreBar shows every entity in this list. Choose one for the VivoCube in Cube Cards.")
        }
        .onChange(of: entities) { _ in applyStatus = .unsaved }
        .onChange(of: model.selectedSerial) { _ in resetSave() }
        .onDisappear { resetSave() }
    }

    private var connectionSection: some View {
        Section {
            TextField("Home Assistant URL", text: $settings.homeAssistantCard.baseURL,
                      prompt: Text("https://home.example.com"))
            CredentialRow("Long-lived access token", value: Binding(
                get: { settings.homeAssistantToken },
                set: { value in
                    if !settings.saveHomeAssistantToken(value) {
                        connectionStatus = .failed("Deckhand couldn’t save the access token. Try again.")
                    }
                }), status: credentialStatus)
            if configuration.baseURL.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix("http://") || configuration.allowLocalHTTP {
                Toggle("Allow HTTP on the local network", isOn: $settings.homeAssistantCard.allowLocalHTTP)
                if configuration.allowLocalHTTP {
                    StatusLabel("HTTP sends the access token in plain text on your network.", .attention)
                }
            }
            HStack {
                Button("Test from This Mac") { testConnection() }
                    .disabled(testTask != nil || settings.homeAssistantCard.baseURL.isEmpty || settings.homeAssistantToken.isEmpty)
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
        do { url = try settings.homeAssistantCard.connectionURL(token: token) }
        catch { connectionStatus = .failed(error.localizedDescription); return }
        testTask = Task {
            do {
                _ = try await HomeAssistantCardDiscovery.entities(baseURL: url, token: token)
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
            } catch HomeAssistantCubeSetupError.verificationNeeded {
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
