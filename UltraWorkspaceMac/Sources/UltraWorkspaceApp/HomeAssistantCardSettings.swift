import AppKit
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

struct HomeAssistantCardConfiguration: Codable, Equatable {
    var entityID = ""
    var iconMode: HomeAssistantCardIconMode = .light
    var onImage = ""
    var offImage = ""

    init() {}

    init(legacy: LegacyHomeAssistantSettings) {
        entityID = legacy.entityID ?? ""
        iconMode = legacy.iconMode.flatMap(HomeAssistantCardIconMode.init(rawValue:)) ?? .light
        onImage = legacy.onImage ?? ""
        offImage = legacy.offImage ?? ""
    }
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

@MainActor
enum HomeAssistantCard {
    static let size = 240

    static func render(configuration: HomeAssistantCardConfiguration, name: String, state: HomeAssistantCardState) -> [UInt8]? {
        let accent: NSColor = switch state {
        case .on: .systemTeal
        case .off: .white.withAlphaComponent(0.65)
        case .unavailable: .systemOrange
        }
        return CardKit.draw(size: size, accent: (CardKit.c(0.10, 0.22, 0.42), CardKit.c(0.04, 0.08, 0.16)),
                            title: name, icon: "house") { _, width, height in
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
    private struct InvalidImage: Error {}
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
            throw InvalidImage()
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
    @State private var iconError: String?

    private var configuration: HomeAssistantCardConfiguration { settings.homeAssistantCard }
    private var bridgeReady: Bool { model.adbStatus.wifi == true && !model.adbStatus.unauthorized }

    private var appStatus: (String, StatusKind) {
        guard model.selectedCoreBar != nil else { return ("No CoreBar selected", .info) }
        let status = model.homeAssistantApp
        if let version = model.homeAssistantAppVersion {
            return model.homeAssistantAppNeedsUpdate ? ("Update available", .update) : ("Installed \(version)", .ok)
        }
        if status.checkedAt != nil { return ("Not installed", .attention) }
        return ("Install status unavailable", .info)
    }

    var body: some View {
        let entities = settings.homeAssistantEntities
        return Section {
            Picker("Entity", selection: Binding(
                get: { settings.homeAssistantCardEntity?.id ?? "" },
                set: { settings.homeAssistantCard.entityID = $0 })) {
                    Text("Choose an entity").tag("")
                    ForEach(entities) { entity in Text(entity.displayName == entity.id ? entity.id : "\(entity.displayName) (\(entity.id))").tag(entity.id) }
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
                    if model.homeAssistantAppBusy != nil && model.homeAssistantApp.checkedAt == nil {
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
        if model.selectedCoreBar != nil { model.checkHomeAssistantApp() }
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
