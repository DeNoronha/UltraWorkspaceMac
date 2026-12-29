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

    var displayName: String {
        if !entityName.isEmpty { return entityName }
        return entityID.isEmpty ? "Home Assistant" : entityID
    }

    static func supports(entityID: String) -> Bool {
        entityID.wholeMatch(of: #/(?:light|switch)\.[a-z0-9_]+/#) != nil
    }

    func connection(token: String) throws -> HomeAssistantCardConnection {
        let url = try connectionURL(token: token)
        guard Self.supports(entityID: entityID) else {
            throw HomeAssistantCardSetupError.chooseEntity
        }
        return HomeAssistantCardConnection(baseURL: url, entityID: entityID, allowLocalHTTP: allowLocalHTTP)
    }

    func connectionURL(token: String) throws -> URL {
        let url = try endpoint()
        if url.scheme == "http", !allowLocalHTTP { throw HomeAssistantCardSetupError.requiresHTTPOptIn }
        guard (1...4096).contains(token.utf8.count), token.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw HomeAssistantCardSetupError.invalidToken
        }
        return url
    }

    func endpoint() throws -> URL {
        let input = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard input.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil,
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
        guard let url = components.url else { throw HomeAssistantCardSetupError.invalidURL }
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

struct HomeAssistantCardEntity: Codable, Identifiable {
    let id: String
    let name: String
    let state: HomeAssistantCardState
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
        let state: String
        let attributes: Attributes
        enum CodingKeys: String, CodingKey { case id = "entity_id", state, attributes }
    }

    private final class RejectRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    static func entities(baseURL: URL, token: String) async throws -> [HomeAssistantCardEntity] {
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
            return HomeAssistantCardEntity(id: item.id, name: name.flatMap { $0.isEmpty ? nil : $0 } ?? item.id,
                                           state: HomeAssistantCardState(rawValue: item.state) ?? .unavailable)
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
        let isOn = state == .on
        let color = isOn ? NSColor(srgbRed: 0.55, green: 0.86, blue: 1, alpha: 1)
            : NSColor(srgbRed: 0.73, green: 0.76, blue: 0.83, alpha: 1)
        let gradient = isOn ? (CardKit.c(0.10, 0.26, 0.39), CardKit.c(0.04, 0.10, 0.17))
            : (CardKit.c(0.16, 0.19, 0.25), CardKit.c(0.08, 0.10, 0.14))
        return CardKit.draw(size: size, accent: gradient, title: nil, icon: nil) { g, width, _ in
            CardKit.text(configuration.displayName, 21, .semibold, .white,
                         CGRect(x: 15, y: 187, width: width - 30, height: 28), align: .center)
            let iconBox = CGRect(x: 65, y: 61, width: 110, height: 110)
            if let image = icon(configuration: configuration, state: state) {
                let scale = min(iconBox.width / image.size.width, iconBox.height / image.size.height)
                let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
                image.draw(in: CGRect(x: iconBox.midX - size.width / 2, y: iconBox.midY - size.height / 2,
                                      width: size.width, height: size.height))
            } else if state == .unavailable {
                CardKit.symbol("exclamationmark.circle", color: color, rect: iconBox.insetBy(dx: 15, dy: 15))
            }
            CardKit.pill(g, state.title, color: color,
                         rect: CGRect(x: (width - 108) / 2, y: 21, width: 108, height: 28), fontSize: 15)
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
        let fill = on ? "#8CDBFF" : "#B9C2D4"
        let svg = """
        <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24"><path fill="\(fill)" d="\(path)"/></svg>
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

struct HomeAssistantCardSettings: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var settings: AppSettings
    @State private var entities: [HomeAssistantCardEntity] = []
    @State private var query = ""
    @State private var testTask: Task<Void, Never>?
    @State private var tested = false
    @State private var connectionError: String?
    @State private var iconError: String?
    @State private var setupCode = ""
    @State private var setupTask: Task<Void, Never>?
    @State private var setupError: String?
    @State private var showingCode = false
    @State private var setupVerified = false

    private var configuration: HomeAssistantCardConfiguration { settings.homeAssistantCard }

    @ViewBuilder var body: some View {
        connectionSection
        entitySection
        iconSection
        coreBarSection
    }

    private var connectionSection: some View {
        Section {
            TextField("Home Assistant URL", text: $settings.homeAssistantCard.baseURL,
                      prompt: Text("https://home.example.com"))
            Toggle("Allow HTTP on the local network", isOn: $settings.homeAssistantCard.allowLocalHTTP)
            if configuration.allowLocalHTTP {
                StatusLabel("HTTP sends the access token in plain text on your network.", .attention)
            }
            CredentialRow("Long-lived access token", value: Binding(
                get: { settings.homeAssistantToken },
                set: { value in
                    if !settings.saveHomeAssistantToken(value) {
                        connectionError = "Deckhand couldn’t save the access token. Try again."
                    }
                }), status: tested ? .working : .unchecked)
            HStack {
                Button("Test from This Mac") { testConnection() }
                    .disabled(testTask != nil || configuration.baseURL.isEmpty || settings.homeAssistantToken.isEmpty)
                if testTask != nil { BusyLabel("Reading lights and switches…") }
                Spacer(minLength: 0)
            }
            if let connectionError { StatusLabel(connectionError, .failed) }
            else if tested { StatusLabel("This Mac connected to Home Assistant.", .ok) }
        } header: {
            Text("Connection")
        } footer: {
            Footnote("Create a long-lived access token in your Home Assistant profile. The test reads entity states from this Mac. The CoreBar connects separately after you send the card.")
        }
        .onChange(of: configuration.baseURL) { _ in resetTest(clearEntity: true) }
        .onChange(of: configuration.allowLocalHTTP) { _ in resetTest() }
        .onChange(of: settings.homeAssistantToken) { _ in resetTest() }
        .onDisappear { testTask?.cancel(); testTask = nil }
    }

    private var entitySection: some View {
        Section("Entity") {
            if !entities.isEmpty {
                TextField("Find a light or switch", text: $query, prompt: Text("Name or entity ID"))
                Picker("Light or switch", selection: Binding(get: { configuration.entityID }, set: selectEntity)) {
                    Text("Choose an entity").tag("")
                    if !configuration.entityID.isEmpty, !visibleEntities.contains(where: { $0.id == configuration.entityID }) {
                        Text(configuration.displayName).tag(configuration.entityID)
                    }
                    ForEach(visibleEntities) { entity in
                        Text("\(entity.name) (\(entity.id))").tag(entity.id)
                    }
                }
                if visibleEntities.isEmpty { Text("No matching entities.").foregroundStyle(.secondary) }
            } else if !configuration.entityID.isEmpty {
                LabeledContent("Light or switch", value: configuration.displayName)
            } else {
                Text(tested ? "No lights or switches found." : "Test the connection to find your lights and switches.")
                    .foregroundStyle(.secondary)
            }
            if let current = entities.first(where: { $0.id == configuration.entityID }) {
                LabeledContent("Last read state", value: current.state.title)
            } else if tested, !configuration.entityID.isEmpty {
                StatusLabel("Home Assistant no longer lists this entity. Choose another one.", .attention)
            }
        }
    }

    private var iconSection: some View {
        Section("Icon") {
            Picker("Style", selection: $settings.homeAssistantCard.iconMode) {
                ForEach(HomeAssistantCardIconMode.allCases) { mode in Text(mode.title).tag(mode) }
            }
            if configuration.iconMode == .custom {
                customIconRow(state: .on, name: configuration.onImage, keyPath: \.onImage)
                customIconRow(state: .off, name: configuration.offImage, keyPath: \.offImage)
                if let iconError { StatusLabel(iconError, .failed) }
            }
            HStack(spacing: 14) {
                preview(state: .on)
                preview(state: .off)
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Cube previews, 240 by 240 pixels")
        }
    }

    private var coreBarSection: some View {
        let helper = model.vivoCubeHelper
        let helperMissing = helper.checkedAt != nil && helper.installed == nil
        let verified = setupVerified || model.hasHomeAssistantSetupKey
        return Section {
            if helperMissing {
                StatusLabel("Install VivoCube Helper in Bar System first.", .attention)
            } else if verified {
                StatusLabel("VivoCube Helper verified on this CoreBar.", .ok)
            } else if !model.link.isConnected {
                StatusLabel("Connect Deckhand to your CoreBar to verify its setup code.", .info)
            }
            HStack {
                Button("Show Setup Code on CoreBar") { handleSetupCode(verify: false) }
                    .disabled(!model.link.isConnected || helperMissing || setupTask != nil)
                if !verified || helperMissing {
                    Button("Open Bar System") { model.nav = .barSystem }
                }
            }
            if showingCode {
                LabeledContent("CoreBar setup code") {
                    HStack {
                        SecureField("CoreBar setup code", text: $setupCode, prompt: Text("12 hexadecimal digits"))
                            .labelsHidden()
                            .onSubmit { if canVerifyCode { handleSetupCode(verify: true) } }
                        Button("Verify") { handleSetupCode(verify: true) }.disabled(!canVerifyCode)
                    }
                }
            }
            if setupTask != nil { BusyLabel("Contacting CoreBar…") }
            if let setupError { StatusLabel(setupError, .failed) }
        } header: {
            Text("CoreBar setup")
        } footer: {
            Footnote("Install VivoCube Helper in Bar System and verify the setup code it shows on the CoreBar. Then send your cards from the VivoCube page.")
        }
        .onChange(of: model.selectedSerial) { _ in resetSetupCode() }
        .onDisappear { resetSetupCode() }
    }

    private var canVerifyCode: Bool {
        let normalized = setupCode.filter { !$0.isWhitespace && $0 != "-" }
        return model.link.isConnected && setupTask == nil && normalized.utf8.count == 12 &&
            normalized.utf8.allSatisfy { (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }
    }

    private func handleSetupCode(verify: Bool) {
        setupError = nil
        let code = setupCode
        setupCode = ""
        setupTask = Task {
            do {
                if verify { try await model.verifyHomeAssistantSetupCode(code) }
                else { try await model.showHomeAssistantSetupCode() }
                guard !Task.isCancelled else { return }
                showingCode = !verify
                if verify { setupVerified = true }
            } catch {
                guard !Task.isCancelled else { return }
                setupError = error.localizedDescription
            }
            setupTask = nil
        }
    }

    private func resetSetupCode() {
        setupTask?.cancel()
        setupTask = nil
        setupError = nil
        setupCode = ""
        showingCode = false
        setupVerified = false
    }

    private var visibleEntities: [HomeAssistantCardEntity] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return entities.filter { entity in
            term.isEmpty || entity.name.localizedStandardContains(term) || entity.id.localizedStandardContains(term)
        }
    }

    private func preview(state: HomeAssistantCardState) -> some View {
        VStack(spacing: 5) {
            ZStack {
                RoundedRectangle(cornerRadius: 8).fill(.black)
                if let rgba = HomeAssistantCard.render(configuration: configuration, state: state),
                   let png = AppModel.pngData(fromRGBA: rgba, width: HomeAssistantCard.size, height: HomeAssistantCard.size),
                   let image = NSImage(data: png) {
                    Image(nsImage: image).resizable().interpolation(.high)
                }
            }
            .frame(width: 120, height: 120)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .accessibilityHidden(true)
            Text(state.title).font(.caption).foregroundStyle(.secondary)
        }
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

    private func testConnection() {
        resetTest()
        let candidate = configuration
        let token = settings.homeAssistantToken
        let url: URL
        do { url = try candidate.connectionURL(token: token) }
        catch { connectionError = error.localizedDescription; return }
        testTask = Task {
            do {
                let result = try await HomeAssistantCardDiscovery.entities(baseURL: url, token: token)
                guard !Task.isCancelled else { return }
                entities = result.sorted { lhs, rhs in
                        let comparison = lhs.name.localizedStandardCompare(rhs.name)
                        return comparison == .orderedSame ? lhs.id < rhs.id : comparison == .orderedAscending
                    }
                tested = true
                if let selected = entities.first(where: { $0.id == configuration.entityID }) {
                    settings.homeAssistantCard.entityName = selected.name
                }
            } catch {
                guard !Task.isCancelled else { return }
                connectionError = error.localizedDescription
            }
            testTask = nil
        }
    }

    private func resetTest(clearEntity: Bool = false) {
        testTask?.cancel()
        testTask = nil
        connectionError = nil
        tested = false
        entities = []
        query = ""
        if clearEntity { selectEntity("") }
    }

    private func selectEntity(_ id: String) {
        var updated = configuration
        updated.entityID = id
        updated.entityName = entities.first(where: { $0.id == id })?.name ?? ""
        settings.homeAssistantCard = updated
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
