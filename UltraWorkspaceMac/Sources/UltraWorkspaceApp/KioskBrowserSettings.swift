import Foundation
import SwiftUI

struct KioskBrowserConfiguration: Codable, Equatable {
    static let defaultZoom = 100
    static let zoomRange = 50...200

    var url: String
    var restrictNavigation: Bool
    var allowedUrls: [String]
    var css: String
    var zoomPercent: Int

    init(url: String, restrictNavigation: Bool, allowedUrls: [String], css: String, zoomPercent: Int) {
        self.url = url
        self.restrictNavigation = restrictNavigation
        self.allowedUrls = allowedUrls
        self.css = css
        self.zoomPercent = zoomPercent
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        url = try values.decode(String.self, forKey: .url)
        restrictNavigation = try values.decode(Bool.self, forKey: .restrictNavigation)
        allowedUrls = try values.decode([String].self, forKey: .allowedUrls)
        css = try values.decode(String.self, forKey: .css)
        zoomPercent = try values.decodeIfPresent(Int.self, forKey: .zoomPercent) ?? Self.defaultZoom
    }
}

struct KioskBrowserDraft: Equatable {
    var url: String
    var restrictNavigation: Bool
    var allowedURLs: String
    var css: String
    var zoomPercent: Int

    init(_ config: KioskBrowserConfiguration? = nil) {
        url = config?.url ?? ""
        restrictNavigation = config?.restrictNavigation ?? false
        allowedURLs = config?.allowedUrls.joined(separator: "\n") ?? ""
        css = config?.css ?? ""
        zoomPercent = config?.zoomPercent ?? KioskBrowserConfiguration.defaultZoom
    }

    func configuration() throws -> KioskBrowserConfiguration {
        let start = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.isWebURL(start) else { throw KioskBrowserError.invalidStartURL }
        let allowed = allowedURLs.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        for (index, entry) in allowed.enumerated() {
            guard Self.isWebURL(entry) else { throw KioskBrowserError.invalidAllowedURL(index + 1) }
        }
        guard KioskBrowserConfiguration.zoomRange.contains(zoomPercent) else { throw KioskBrowserError.invalidZoom }
        return KioskBrowserConfiguration(url: start, restrictNavigation: restrictNavigation, allowedUrls: allowed,
                                         css: css, zoomPercent: zoomPercent)
    }

    private static func isWebURL(_ value: String) -> Bool {
        let forbidden = CharacterSet.whitespacesAndNewlines.union(.controlCharacters)
        guard value.rangeOfCharacter(from: forbidden) == nil, !value.contains("\\"),
              let components = URLComponents(string: value),
              let scheme = components.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil else { return false }
        return components.port.map { (1...65535).contains($0) } ?? true
    }
}

enum KioskBrowserError: LocalizedError {
    case invalidStartURL
    case invalidAllowedURL(Int)
    case invalidZoom
    case settingsTooLarge
    case missingDebugBridge
    case cannotConnect
    case unavailable
    case rejected(String)

    var errorDescription: String? {
        switch self {
        case .invalidStartURL:
            return "Enter an HTTP or HTTPS start URL without a username or password."
        case .invalidAllowedURL(let entry):
            return "Allowed URL \(entry) must be an HTTP or HTTPS URL without a username or password."
        case .invalidZoom:
            return "Page zoom must be between 50% and 200%."
        case .settingsTooLarge:
            return "Kiosk settings exceed 48 KiB. Shorten the CSS or the list of allowed URLs."
        case .missingDebugBridge:
            return "Install Android platform tools to configure Kiosk Browser."
        case .cannotConnect:
            return "Could not connect to this CoreBar over the debug bridge."
        case .unavailable:
            return "Kiosk Browser settings are unavailable. Install or update the app on this CoreBar, then reload."
        case .rejected(let message):
            return message
        }
    }
}

struct KioskBrowserSnapshot: Decodable {
    let revision: Int
    let config: KioskBrowserConfiguration?
}

struct KioskBrowserDevice: Hashable {
    let serial: String
    let address: String

    private struct Save: Encodable {
        let revision: Int
        let config: KioskBrowserConfiguration
    }

    private struct Response: Decodable {
        let ok: Bool
        let revision: Int?
        let config: KioskBrowserConfiguration?
        let error: String?
    }

    static let maximumRequestBytes = 48 * 1024
    private static let command = "content call --uri content://nl.denoronha.deckhand.kiosk --method "

    func load() async throws -> KioskBrowserSnapshot {
        try await call(Self.command + "list")
    }

    func save(_ config: KioskBrowserConfiguration, revision: Int) async throws -> KioskBrowserSnapshot {
        let request = try Self.saveCommand(config, revision: revision)
        let saved = try await call(request)
        guard saved.config != nil, saved.revision > revision else { throw KioskBrowserError.unavailable }
        return saved
    }

    static func saveCommand(_ config: KioskBrowserConfiguration, revision: Int) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        let data = try encoder.encode(Save(revision: revision, config: config))
        guard data.count <= maximumRequestBytes else { throw KioskBrowserError.settingsTooLarge }
        return command + "save --arg " + data.base64EncodedString()
    }

    private func call(_ command: String) async throws -> KioskBrowserSnapshot {
        try Task.checkCancellation()
        guard let adb = AdbBridge.find() else { throw KioskBrowserError.missingDebugBridge }
        let bridge = AdbBridge(path: adb, ip: address)
        guard await bridge.connect() else { throw KioskBrowserError.cannotConnect }
        try Task.checkCancellation()
        let response = await bridge.shell(command)
        try Task.checkCancellation()
        return try Self.decodeResponse(response)
    }

    static func decodeResponse(_ output: String) throws -> KioskBrowserSnapshot {
        guard let range = output.range(of: #"\bdata=[A-Za-z0-9+/]+={0,2}(?=[,}\s]|$)"#, options: .regularExpression),
              let data = Data(base64Encoded: String(output[range].dropFirst("data=".count))),
              let response = try? JSONDecoder().decode(Response.self, from: data) else {
            throw KioskBrowserError.unavailable
        }
        guard response.ok else {
            throw KioskBrowserError.rejected(response.error ?? "The CoreBar could not apply the kiosk settings.")
        }
        guard let revision = response.revision, revision >= 0 else { throw KioskBrowserError.unavailable }
        return KioskBrowserSnapshot(revision: revision, config: response.config)
    }
}

struct KioskBrowserSettings: View {
    let device: KioskBrowserDevice
    let installing: Bool

    @State private var draft = KioskBrowserDraft()
    @State private var saved: KioskBrowserSnapshot?
    @State private var request: Task<Void, Never>?
    @State private var busy = false
    @State private var status: String?
    @State private var error: String?
    @State private var confirmReload = false

    private var changed: Bool { saved.map { draft != KioskBrowserDraft($0.config) } ?? false }

    var body: some View {
        Section {
            if saved != nil {
                fields
                    .disabled(busy || installing)
            }
            HStack {
                Button(saved == nil ? "Load from CoreBar" : "Reload from CoreBar") {
                    if changed { confirmReload = true } else { load() }
                }
                Spacer()
                if saved != nil {
                    Button("Save to CoreBar", action: save)
                        .disabled(!changed)
                }
            }
            .disabled(busy || installing)
            if busy { BusyLabel("Contacting the CoreBar…") }
            if let error { StatusLabel(error, .failed) }
            else if let status { StatusLabel(status, .ok) }
        } header: {
            Text("Kiosk settings")
        } footer: {
            Footnote("The CoreBar keeps these settings and opens the page directly after Deckhand quits.")
        }
        .task(id: installing) {
            if !installing && !changed { load(replacingCurrent: true) }
        }
        .onDisappear {
            request?.cancel()
            request = nil
            busy = false
        }
        .confirmationDialog("Discard unsaved kiosk settings?", isPresented: $confirmReload) {
            Button("Discard Changes", role: .destructive) { load() }
        }
    }

    private var fields: some View {
        Group {
            TextField("Start URL", text: $draft.url, prompt: Text("https://dashboard.example.com"))
            Toggle("Restrict navigation", isOn: $draft.restrictNavigation)
            if draft.restrictNavigation || !draft.allowedURLs.isEmpty {
                editor("Allowed URLs", text: $draft.allowedURLs, minimumHeight: 68,
                       help: "Enter one exact page URL per line. URL fragments after # are ignored. The start URL is always allowed.")
            }
            Stepper(value: $draft.zoomPercent, in: KioskBrowserConfiguration.zoomRange, step: 5) {
                LabeledContent("Page zoom", value: "\(draft.zoomPercent)%")
            }
            editor("Custom CSS", text: $draft.css, minimumHeight: 100,
                   help: "Optional styles applied to pages in the kiosk.")
        }
    }

    private func editor(_ title: String, text: Binding<String>, minimumHeight: CGFloat, help: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
            TextEditor(text: text)
                .font(.system(.body, design: .monospaced))
                .frame(minHeight: minimumHeight)
                .accessibilityLabel(title)
            Footnote(help)
        }
    }

    private func load(replacingCurrent: Bool = false) {
        perform(replacingCurrent: replacingCurrent) { try await device.load() }
    }

    private func save() {
        guard let saved, !busy, !installing else { return }
        do {
            let configuration = try draft.configuration()
            perform(success: "Saved on the CoreBar.") { try await device.save(configuration, revision: saved.revision) }
        } catch {
            self.error = error.localizedDescription
            status = nil
        }
    }

    private func perform(replacingCurrent: Bool = false, success: String? = nil,
                         _ operation: @escaping @MainActor () async throws -> KioskBrowserSnapshot) {
        guard replacingCurrent || !busy else { return }
        if replacingCurrent { request?.cancel() }
        busy = true
        status = nil
        error = nil
        request = Task {
            do {
                let snapshot = try await operation()
                guard !Task.isCancelled else { return }
                saved = snapshot
                draft = KioskBrowserDraft(snapshot.config)
                status = success
            } catch {
                guard !Task.isCancelled else { return }
                self.error = error.localizedDescription
            }
            busy = false
            request = nil
        }
    }
}
