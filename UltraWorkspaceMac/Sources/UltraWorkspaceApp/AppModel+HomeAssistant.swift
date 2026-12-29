import CryptoKit
import Foundation
import UltraBarKit

@MainActor
struct HomeAssistantCubePublication {
    let entity: HomeAssistantEntitySelection
    let unavailable: [UInt8]
    let off: [UInt8]
    let on: [UInt8]

    init?(configuration: HomeAssistantCardConfiguration, entity: HomeAssistantEntitySelection) {
        guard let unavailable = HomeAssistantCard.render(configuration: configuration, name: entity.displayName, state: .unavailable),
              let off = HomeAssistantCard.render(configuration: configuration, name: entity.displayName, state: .off),
              let on = HomeAssistantCard.render(configuration: configuration, name: entity.displayName, state: .on) else { return nil }
        self.entity = entity
        self.unavailable = unavailable
        self.off = off
        self.on = on
    }
}

struct HomeAssistantCubeWidgets: Encodable {
    let off: Int
    let on: Int
    let unavailable: Int

    init(layer: Int) {
        off = 110 + (layer - 1) * 3
        on = off + 1
        unavailable = off + 2
    }

    subscript(state: HomeAssistantCardState) -> Int {
        switch state {
        case .off: off
        case .on: on
        case .unavailable: unavailable
        }
    }
}

struct HomeAssistantAppStatus: Sendable {
    var installed: (name: String, code: Int)?
    var checkedAt: Date?
    var message: String?

    var updateAvailable: Bool { installed.map { $0.code < AppModel.homeAssistantAppVersionCode } ?? false }
}

private struct HomeAssistantAppTarget: Equatable {
    let serial: String
    let ip: String

    var keyPreference: String { "VivoCubeHelper.SetupKey.\(serial)" }
}

private enum HomeAssistantAppAction {
    case refresh, install(URL), open, remove

    var busyLabel: String {
        switch self {
        case .refresh: "Checking Home Assistant…"
        case .install: "Installing Home Assistant…"
        case .open: "Opening Home Assistant…"
        case .remove: "Removing Home Assistant…"
        }
    }
}

enum HomeAssistantSetupError: LocalizedError {
    case noBar, targetChanged, noBridge, noHelper, updateHelper, codeMismatch, verificationNeeded, noPairingPin, rejected
    case tooManyEntities, setupTooLarge, connectionNeeded
    case installFailed(String), removeFailed, openFailed

    var errorDescription: String? {
        switch self {
        case .noBar: "Select a paired CoreBar first."
        case .targetChanged: "The selected CoreBar changed. Try again on the current bar."
        case .noBridge: "Connect to the CoreBar in Settings → Debug Bridge."
        case .noHelper: "Install Home Assistant from Apps on this CoreBar."
        case .updateHelper: "Update Home Assistant from Apps on this CoreBar."
        case .codeMismatch: "The code didn't match. Enter the code shown on the CoreBar."
        case .verificationNeeded: "Open Apps → Home Assistant and choose Save to CoreBar to verify the app."
        case .noPairingPin: "Reconnect with Deckhand to verify the CoreBar’s pairing certificate."
        case .rejected: "Home Assistant could not complete the request. Try again."
        case .tooManyEntities: "The CoreBar supports up to \(HomeAssistantEntitySelection.maximumConfiguredCount) Home Assistant entities."
        case .connectionNeeded: "Save your Home Assistant connection in Apps before sending the card."
        case .setupTooLarge: "The Home Assistant settings are too large to send. Remove a few entities and try again."
        case .installFailed(let detail):
            detail.isEmpty ? "The CoreBar could not install Home Assistant." : "Home Assistant installation failed. \(detail)"
        case .removeFailed: "The CoreBar could not remove Home Assistant."
        case .openFailed: "The CoreBar could not open Home Assistant."
        }
    }
}

@MainActor
extension AppModel {
    nonisolated static let homeAssistantAppPackage = "nl.denoronha.deckhand.vivocube"
    nonisolated static let homeAssistantAppAPK = "VivoCubeHelper"
    nonisolated static let homeAssistantBundledVersion = "1.6"
    nonisolated static let homeAssistantAppVersionCode = 7

    func openHomeAssistantApp() {
        selectedApp = Self.homeAssistantAppPackage
        nav = .apps
    }

    var homeAssistantAppVersion: String? {
        if homeAssistantApp.checkedAt != nil { return homeAssistantApp.installed?.name }
        return barApps.first { $0.packageName == Self.homeAssistantAppPackage }?.versionName
    }

    var homeAssistantAppNeedsUpdate: Bool {
        if homeAssistantApp.checkedAt != nil { return homeAssistantApp.updateAvailable }
        return homeAssistantAppVersion.map { $0.compare(Self.homeAssistantBundledVersion, options: .numeric) == .orderedAscending } ?? false
    }

    var homeAssistantAppReady: Bool {
        if let installed = homeAssistantApp.installed { return installed.code >= 5 }
        return homeAssistantAppVersion.map { $0.compare("1.4", options: .numeric) != .orderedAscending } ?? false
    }

    private var homeAssistantAppTarget: HomeAssistantAppTarget? {
        guard let serial = selectedCoreBar?.serialNo, let ip = address(for: serial), !ip.isEmpty else { return nil }
        return HomeAssistantAppTarget(serial: serial, ip: ip)
    }

    var hasHomeAssistantSetupKey: Bool {
        homeAssistantAppTarget.flatMap { UserDefaults.standard.data(forKey: $0.keyPreference) } != nil
    }

    func resetHomeAssistantAppStatus() {
        homeAssistantAppTask?.cancel()
        homeAssistantAppTask = nil
        homeAssistantAppBusy = nil
        homeAssistantApp = HomeAssistantAppStatus()
    }

    func checkHomeAssistantApp() { updateHomeAssistantApp(.refresh) }

    func installHomeAssistantApp() {
        guard homeAssistantAppTask == nil else { return }
        guard let apk = Self.bundledAPK(Self.homeAssistantAppAPK) else {
            homeAssistantApp.message = "The Home Assistant APK is missing from this Deckhand build."
            return
        }
        updateHomeAssistantApp(.install(apk))
    }

    func launchHomeAssistantApp() { updateHomeAssistantApp(.open) }

    func removeHomeAssistantApp() { updateHomeAssistantApp(.remove) }

    private func updateHomeAssistantApp(_ action: HomeAssistantAppAction) {
        guard homeAssistantAppTask == nil else { return }
        guard let target = homeAssistantAppTarget else {
            homeAssistantApp.message = HomeAssistantSetupError.noBar.localizedDescription
            return
        }
        homeAssistantAppBusy = action.busyLabel
        homeAssistantApp.message = nil
        homeAssistantAppTask = Task {
            defer {
                if !Task.isCancelled {
                    homeAssistantAppBusy = nil
                    homeAssistantAppTask = nil
                }
            }
            var status = homeAssistantApp
            status.message = nil
            do {
                let adb = try await homeAssistantBridge(for: target)
                switch action {
                case .install(let apk):
                    let reply = await adb.install(apkPath: apk.path)
                    try checkHomeAssistantAppTarget(target)
                    guard reply.split(whereSeparator: \.isNewline).contains("Success") else {
                        let detail = reply.split(whereSeparator: \.isNewline).last?.trimmingCharacters(in: .whitespaces) ?? ""
                        throw HomeAssistantSetupError.installFailed(String(detail.prefix(240)))
                    }
                case .remove:
                    let reply = await adb.uninstall(package: Self.homeAssistantAppPackage)
                    try checkHomeAssistantAppTarget(target)
                    guard reply.split(whereSeparator: \.isNewline).contains("Success") else {
                        throw HomeAssistantSetupError.removeFailed
                    }
                    UserDefaults.standard.removeObject(forKey: target.keyPreference)
                case .open:
                    let response = await adb.shell("am start -n \(Self.homeAssistantAppPackage)/.HomeAssistantActivity")
                    try checkHomeAssistantAppTarget(target)
                    guard response.contains("Starting:"), !response.contains("Error") else {
                        throw HomeAssistantSetupError.openFailed
                    }
                case .refresh: break
                }
                status.installed = await adb.packageVersion(Self.homeAssistantAppPackage)
                try checkHomeAssistantAppTarget(target)
                if status.installed == nil, await adb.state() != "device" { throw HomeAssistantSetupError.noBridge }
                status.checkedAt = Date()
                if let bar = selectedCoreBar, let session = session(for: bar) {
                    switch action {
                    case .install, .remove:
                        if let list = await readBarApps(session) {
                            try checkHomeAssistantAppTarget(target)
                            barApps = list
                        }
                    case .refresh, .open: break
                    }
                }
                if case .install = action, status.installed != nil {
                    let _: HomeAssistantSetupReply = try await homeAssistantRequest(adb, "start", target: target)
                }
            } catch {
                guard !Task.isCancelled, homeAssistantAppTarget == target else { return }
                status.message = error.localizedDescription
            }
            guard !Task.isCancelled, homeAssistantAppTarget == target else { return }
            homeAssistantApp = status
        }
    }

    func showHomeAssistantSetupCode() async throws {
        guard let target = homeAssistantAppTarget else { throw HomeAssistantSetupError.noBar }
        let adb = try await homeAssistantBridge(for: target)
        let response = await adb.shell("am start -n \(Self.homeAssistantAppPackage)/.HomeAssistantSetupActivity")
        try checkHomeAssistantAppTarget(target)
        guard response.contains("Starting:"), !response.contains("Error") else { throw HomeAssistantSetupError.noHelper }
    }

    func verifyHomeAssistantSetupCode(_ code: String) async throws {
        guard let target = homeAssistantAppTarget else { throw HomeAssistantSetupError.noBar }
        let adb = try await homeAssistantBridge(for: target)
        let reply: HomeAssistantSetupIdentity = try await homeAssistantRequest(adb, "deviceKey", target: target)
        _ = try P256.KeyAgreement.PublicKey(x963Representation: reply.key)
        let cleaned = code.uppercased().filter { !$0.isWhitespace && $0 != "-" }
        let expected = SHA256.hash(data: reply.key).prefix(6).map { String(format: "%02X", $0) }.joined()
        guard cleaned == expected else { throw HomeAssistantSetupError.codeMismatch }
        UserDefaults.standard.set(reply.key, forKey: target.keyPreference)
    }

    func requireHomeAssistantForCubeSend(session: CoreBarSession) async throws {
        guard let target = homeAssistantAppTarget, target.ip == session.ip else { throw HomeAssistantSetupError.noBar }
        let adb = try await homeAssistantBridge(for: target)
        try await requireHomeAssistantApp(adb, target: target, minimumVersionCode: Self.homeAssistantAppVersionCode)
        _ = try await verifiedHomeAssistantIdentity(adb, target: target)
        let status: HomeAssistantRuntimeStatus = try await homeAssistantRequest(adb, "status", target: target)
        guard status.homeAssistantConfigured else { throw HomeAssistantSetupError.connectionNeeded }
    }

    private func requireHomeAssistantApp(_ adb: AdbBridge, target: HomeAssistantAppTarget, minimumVersionCode: Int = 5) async throws {
        let installed = await adb.packageVersion(Self.homeAssistantAppPackage)
        try checkHomeAssistantAppTarget(target)
        guard let installed else { throw HomeAssistantSetupError.noHelper }
        guard installed.code >= minimumVersionCode else { throw HomeAssistantSetupError.updateHelper }
    }

    func saveHomeAssistantConnection(configuration: HomeAssistantConnectionSettings, token: String,
                                     entities: [HomeAssistantEntitySelection]) async throws {
        guard entities.count <= HomeAssistantEntitySelection.maximumConfiguredCount else {
            throw HomeAssistantSetupError.tooManyEntities
        }
        let url = try configuration.connectionURL(token: token)
        guard let target = homeAssistantAppTarget else { throw HomeAssistantSetupError.noBar }
        let adb = try await homeAssistantBridge(for: target)
        try await requireHomeAssistantApp(adb, target: target)
        let identity = try await verifiedHomeAssistantIdentity(adb, target: target)
        let payload = HomeAssistantConnectionSetup(revision: identity.revision, baseURL: url.absoluteString, token: token,
                                                   allowLocalHTTP: configuration.allowLocalHTTP,
                                                   entities: entities.map {
                                                       .init(entityID: $0.id, entityName: $0.provisioningName)
                                                   })
        try await sendHomeAssistantSetup(payload, identity: identity, method: "saveConnection", adb: adb, target: target)
    }

    func configureHomeAssistantCube(_ publication: HomeAssistantCubePublication?, session: CoreBarSession,
                                    serial: String, layer: Int?) async throws {
        guard let target = homeAssistantAppTarget, target.ip == session.ip else { throw HomeAssistantSetupError.noBar }
        let adb = try await homeAssistantBridge(for: target)
        let identity = try await verifiedHomeAssistantIdentity(adb, target: target)
        var payload = HomeAssistantCubeSetup(revision: identity.revision, enabled: layer != nil)
        if let layer {
            guard let publication else { throw HomeAssistantSetupError.rejected }
            guard let pin = session.certPin else { throw HomeAssistantSetupError.noPairingPin }
            payload.entityID = publication.entity.id
            payload.entityName = publication.entity.provisioningName
            payload.coreBarPort = Int(session.port)
            payload.coreBarToken = session.token
            payload.coreBarCertPin = pin
            payload.serial = serial
            payload.layer = layer
            payload.widgets = HomeAssistantCubeWidgets(layer: layer)
            payload.wiredNode = modules.first { $0.serial == serial && $0.isVivoCube }?.wiredNode
        }
        try await sendHomeAssistantSetup(payload, identity: identity, method: "save", adb: adb, target: target)
    }

    private func sendHomeAssistantSetup(_ payload: some Encodable, identity: HomeAssistantSetupIdentity,
                                        method: String, adb: AdbBridge, target: HomeAssistantAppTarget) async throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        let plaintext = try encoder.encode(payload)
        guard plaintext.count <= 16_384 else { throw HomeAssistantSetupError.setupTooLarge }
        let peer = try P256.KeyAgreement.PublicKey(x963Representation: identity.key)
        let ephemeral = P256.KeyAgreement.PrivateKey()
        let shared = try ephemeral.sharedSecretFromKeyAgreement(with: peer)
        let key = shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: Data(),
                                                sharedInfo: Data("Home Assistant Cube provisioning v1".utf8),
                                                outputByteCount: 32)
        guard let sealed = try AES.GCM.seal(plaintext, using: key).combined else {
            throw HomeAssistantSetupError.rejected
        }
        let envelope = try encoder.encode(HomeAssistantSetupEnvelope(key: ephemeral.publicKey.x963Representation, sealed: sealed))
        let _: HomeAssistantSetupReply = try await homeAssistantRequest(adb, method, target: target,
                                                                        argument: envelope.base64EncodedString())
    }

    private func verifiedHomeAssistantIdentity(_ adb: AdbBridge, target: HomeAssistantAppTarget) async throws -> HomeAssistantSetupIdentity {
        guard let trusted = UserDefaults.standard.data(forKey: target.keyPreference) else {
            throw HomeAssistantSetupError.verificationNeeded
        }
        let identity: HomeAssistantSetupIdentity = try await homeAssistantRequest(adb, "deviceKey", target: target)
        guard identity.key == trusted else { throw HomeAssistantSetupError.verificationNeeded }
        return identity
    }

    private func checkHomeAssistantAppTarget(_ target: HomeAssistantAppTarget) throws {
        try Task.checkCancellation()
        guard homeAssistantAppTarget == target else { throw HomeAssistantSetupError.targetChanged }
    }

    private func homeAssistantBridge(for target: HomeAssistantAppTarget) async throws -> AdbBridge {
        try checkHomeAssistantAppTarget(target)
        guard let adb = AdbBridge.find() else { throw HomeAssistantSetupError.noBridge }
        let bridge = AdbBridge(path: adb, ip: target.ip)
        guard await bridge.connect(), await bridge.state() == "device" else { throw HomeAssistantSetupError.noBridge }
        try checkHomeAssistantAppTarget(target)
        return bridge
    }

    private func homeAssistantRequest<Reply: Decodable>(_ bridge: AdbBridge, _ method: String,
                                                        target: HomeAssistantAppTarget, argument: String? = nil) async throws -> Reply {
        try checkHomeAssistantAppTarget(target)
        var command = "content call --uri content://\(Self.homeAssistantAppPackage).homeassistant --method \(method)"
        if let argument { command += " --arg '\(argument)'" }
        let output = await bridge.shell(command)
        try checkHomeAssistantAppTarget(target)
        guard let range = output.range(of: #"\bresult=[A-Za-z0-9+/]+={0,2}"#, options: .regularExpression),
              let data = Data(base64Encoded: String(output[range].dropFirst("result=".count))),
              let result = try? JSONDecoder().decode(HomeAssistantSetupReply.self, from: data) else {
            throw HomeAssistantSetupError.noHelper
        }
        guard result.ok else { throw HomeAssistantSetupError.rejected }
        return try JSONDecoder().decode(Reply.self, from: data)
    }

}

private struct HomeAssistantRuntimeStatus: Decodable { let homeAssistantConfigured: Bool }

private struct HomeAssistantSetupReply: Decodable { let ok: Bool }
private struct HomeAssistantSetupIdentity: Decodable {
    let key: Data
    let revision: String
}
private struct HomeAssistantSetupEnvelope: Encodable {
    let key: Data
    let sealed: Data
}

private struct HomeAssistantCubeSetup: Encodable {
    let revision: String
    let enabled: Bool
    var entityID: String?
    var entityName: String?
    var coreBarPort: Int?
    var coreBarToken: String?
    var coreBarCertPin: String?
    var serial: String?
    var layer: Int?
    var widgets: HomeAssistantCubeWidgets?
    var wiredNode: Int?
}

private struct HomeAssistantConnectionSetup: Encodable {
    struct Entity: Encodable {
        let entityID: String
        let entityName: String?
    }

    let revision: String
    let baseURL: String
    let token: String
    let allowLocalHTTP: Bool
    let entities: [Entity]
}
