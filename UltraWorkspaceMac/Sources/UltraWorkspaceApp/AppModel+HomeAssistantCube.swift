import CryptoKit
import Foundation
import UltraBarKit

@MainActor
struct HomeAssistantCubePublication {
    let configuration: HomeAssistantCardConfiguration
    let token: String
    let unavailable: [UInt8]
    let off: [UInt8]
    let on: [UInt8]

    init?(configuration: HomeAssistantCardConfiguration, token: String) {
        guard let unavailable = HomeAssistantCard.render(configuration: configuration, state: .unavailable),
              let off = HomeAssistantCard.render(configuration: configuration, state: .off),
              let on = HomeAssistantCard.render(configuration: configuration, state: .on) else { return nil }
        self.configuration = configuration
        self.token = token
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
        // Tap reports carry one byte for the widget ID.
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

struct VivoCubeHelperStatus: Sendable {
    var installed: (name: String, code: Int)?
    var runtime: VivoCubeHelperRuntimeStatus?
    var checkedAt: Date?
    var message: String?

    var updateAvailable: Bool { installed.map { $0.code < AppModel.vivoCubeHelperVersionCode } ?? false }
}

struct VivoCubeHelperRuntimeStatus: Decodable, Sendable {
    let launcherConnected: Bool
    let vivoCubeDetected: Bool?
    let homeAssistantConfigured: Bool
    let homeAssistantCubeConfigured: Bool?
    let configuredCubeReachable: Bool?
    let wiredTapListening: Bool?
}

private struct VivoCubeHelperTarget: Equatable {
    let serial: String
    let ip: String

    var keyPreference: String { "VivoCubeHelper.SetupKey.\(serial)" }
}

private enum VivoCubeHelperAction {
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

enum HomeAssistantCubeSetupError: LocalizedError {
    case noBar, targetChanged, noBridge, noHelper, updateHelper, codeMismatch, verificationNeeded, noPairingPin, rejected
    case tooManyEntities, setupTooLarge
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
    nonisolated static let vivoCubeHelperPackage = "nl.denoronha.deckhand.vivocube"
    nonisolated static let vivoCubeHelperAPK = "VivoCubeHelper"
    nonisolated static let vivoCubeHelperVersion = "1.4"
    nonisolated static let vivoCubeHelperVersionCode = 5

    func openHomeAssistantApp() {
        selectedApp = Self.vivoCubeHelperPackage
        nav = .apps
    }

    var homeAssistantAppVersion: String? {
        if vivoCubeHelper.checkedAt != nil { return vivoCubeHelper.installed?.name }
        return barApps.first { $0.packageName == Self.vivoCubeHelperPackage }?.versionName
    }

    var homeAssistantAppNeedsUpdate: Bool {
        if vivoCubeHelper.checkedAt != nil { return vivoCubeHelper.updateAvailable }
        return homeAssistantAppVersion.map { $0.compare(Self.vivoCubeHelperVersion, options: .numeric) == .orderedAscending } ?? false
    }

    var homeAssistantAppReady: Bool {
        homeAssistantAppVersion != nil && !homeAssistantAppNeedsUpdate
    }

    private var vivoCubeHelperTarget: VivoCubeHelperTarget? {
        guard let serial = selectedCoreBar?.serialNo, let ip = address(for: serial), !ip.isEmpty else { return nil }
        return VivoCubeHelperTarget(serial: serial, ip: ip)
    }

    var hasHomeAssistantSetupKey: Bool {
        vivoCubeHelperTarget.flatMap { UserDefaults.standard.data(forKey: $0.keyPreference) } != nil
    }

    func resetVivoCubeHelperStatus() {
        vivoCubeHelperTask?.cancel()
        vivoCubeHelperTask = nil
        vivoCubeHelperBusy = nil
        vivoCubeHelper = VivoCubeHelperStatus()
    }

    func checkVivoCubeHelper() { updateVivoCubeHelper(.refresh) }

    func installHomeAssistantApp() {
        guard vivoCubeHelperTask == nil else { return }
        guard let apk = Self.bundledAPK(Self.vivoCubeHelperAPK) else {
            vivoCubeHelper.message = "The Home Assistant APK is missing from this Deckhand build."
            return
        }
        updateVivoCubeHelper(.install(apk))
    }

    func launchHomeAssistantApp() { updateVivoCubeHelper(.open) }

    func removeHomeAssistantApp() { updateVivoCubeHelper(.remove) }

    private func updateVivoCubeHelper(_ action: VivoCubeHelperAction) {
        guard vivoCubeHelperTask == nil else { return }
        guard let target = vivoCubeHelperTarget else {
            vivoCubeHelper.message = HomeAssistantCubeSetupError.noBar.localizedDescription
            return
        }
        vivoCubeHelperBusy = action.busyLabel
        vivoCubeHelper.message = nil
        vivoCubeHelperTask = Task {
            defer {
                if !Task.isCancelled {
                    vivoCubeHelperBusy = nil
                    vivoCubeHelperTask = nil
                }
            }
            var status = vivoCubeHelper
            status.message = nil
            do {
                let adb = try await homeAssistantBridge(for: target)
                switch action {
                case .install(let apk):
                    let reply = await adb.install(apkPath: apk.path)
                    try checkVivoCubeHelperTarget(target)
                    guard reply.split(whereSeparator: \.isNewline).contains("Success") else {
                        let detail = reply.split(whereSeparator: \.isNewline).last?.trimmingCharacters(in: .whitespaces) ?? ""
                        throw HomeAssistantCubeSetupError.installFailed(String(detail.prefix(240)))
                    }
                case .remove:
                    let reply = await adb.uninstall(package: Self.vivoCubeHelperPackage)
                    try checkVivoCubeHelperTarget(target)
                    guard reply.split(whereSeparator: \.isNewline).contains("Success") else {
                        throw HomeAssistantCubeSetupError.removeFailed
                    }
                    UserDefaults.standard.removeObject(forKey: target.keyPreference)
                case .open:
                    let response = await adb.shell("am start -n \(Self.vivoCubeHelperPackage)/.HomeAssistantActivity")
                    try checkVivoCubeHelperTarget(target)
                    guard response.contains("Starting:"), !response.contains("Error") else {
                        throw HomeAssistantCubeSetupError.openFailed
                    }
                case .refresh: break
                }
                status.installed = await adb.packageVersion(Self.vivoCubeHelperPackage)
                try checkVivoCubeHelperTarget(target)
                if status.installed == nil, await adb.state() != "device" { throw HomeAssistantCubeSetupError.noBridge }
                status.checkedAt = Date()
                status.runtime = nil
                if let bar = selectedCoreBar, let session = session(for: bar) {
                    switch action {
                    case .install, .remove:
                        if let list = await readBarApps(session) {
                            try checkVivoCubeHelperTarget(target)
                            barApps = list
                        }
                    case .refresh, .open: break
                    }
                }
                if status.installed != nil {
                    if case .install = action {
                        let _: HomeAssistantSetupReply = try await homeAssistantRequest(adb, "start", target: target)
                        status.runtime = try await waitForVivoCubeHelper(adb, target: target)
                    } else {
                        status.runtime = try await homeAssistantRequest(adb, "status", target: target)
                    }
                }
            } catch {
                guard !Task.isCancelled, vivoCubeHelperTarget == target else { return }
                status.message = error.localizedDescription
            }
            guard !Task.isCancelled, vivoCubeHelperTarget == target else { return }
            vivoCubeHelper = status
        }
    }

    private func waitForVivoCubeHelper(_ adb: AdbBridge, target: VivoCubeHelperTarget) async throws -> VivoCubeHelperRuntimeStatus {
        var status: VivoCubeHelperRuntimeStatus = try await homeAssistantRequest(adb, "status", target: target)
        for _ in 0..<3 {
            if status.launcherConnected && status.vivoCubeDetected != nil { break }
            try await Task.sleep(for: .milliseconds(500))
            status = try await homeAssistantRequest(adb, "status", target: target)
        }
        return status
    }

    func showHomeAssistantSetupCode() async throws {
        guard let target = vivoCubeHelperTarget else { throw HomeAssistantCubeSetupError.noBar }
        let adb = try await homeAssistantBridge(for: target)
        let response = await adb.shell("am start -n \(Self.vivoCubeHelperPackage)/.HomeAssistantSetupActivity")
        try checkVivoCubeHelperTarget(target)
        guard response.contains("Starting:"), !response.contains("Error") else { throw HomeAssistantCubeSetupError.noHelper }
    }

    func verifyHomeAssistantSetupCode(_ code: String) async throws {
        guard let target = vivoCubeHelperTarget else { throw HomeAssistantCubeSetupError.noBar }
        let adb = try await homeAssistantBridge(for: target)
        let reply: HomeAssistantSetupIdentity = try await homeAssistantRequest(adb, "deviceKey", target: target)
        _ = try P256.KeyAgreement.PublicKey(x963Representation: reply.key)
        let cleaned = code.uppercased().filter { !$0.isWhitespace && $0 != "-" }
        let expected = SHA256.hash(data: reply.key).prefix(6).map { String(format: "%02X", $0) }.joined()
        guard cleaned == expected else { throw HomeAssistantCubeSetupError.codeMismatch }
        UserDefaults.standard.set(reply.key, forKey: target.keyPreference)
    }

    func requireVivoCubeHelperForSend(session: CoreBarSession) async throws {
        guard let target = vivoCubeHelperTarget, target.ip == session.ip else { throw HomeAssistantCubeSetupError.noBar }
        let adb = try await homeAssistantBridge(for: target)
        try await requireHomeAssistantApp(adb, target: target)
        _ = try await verifiedHomeAssistantIdentity(adb, target: target)
    }

    private func requireHomeAssistantApp(_ adb: AdbBridge, target: VivoCubeHelperTarget) async throws {
        let installed = await adb.packageVersion(Self.vivoCubeHelperPackage)
        try checkVivoCubeHelperTarget(target)
        guard let installed else { throw HomeAssistantCubeSetupError.noHelper }
        guard installed.code >= Self.vivoCubeHelperVersionCode else { throw HomeAssistantCubeSetupError.updateHelper }
    }

    func saveHomeAssistantConnection(configuration: HomeAssistantCardConfiguration, token: String,
                                     entities: [HomeAssistantEntitySelection]) async throws {
        guard entities.count <= HomeAssistantEntitySelection.maximumConfiguredCount else {
            throw HomeAssistantCubeSetupError.tooManyEntities
        }
        let url = try configuration.connectionURL(token: token)
        guard let target = vivoCubeHelperTarget else { throw HomeAssistantCubeSetupError.noBar }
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
                                    serial: String, layer: Int?, includeConnection: Bool = true) async throws {
        guard let target = vivoCubeHelperTarget, target.ip == session.ip else { throw HomeAssistantCubeSetupError.noBar }
        let adb = try await homeAssistantBridge(for: target)
        let identity = try await verifiedHomeAssistantIdentity(adb, target: target)
        var payload = HomeAssistantCubeSetup(revision: identity.revision, enabled: layer != nil)
        if let layer {
            guard let publication else { throw HomeAssistantCubeSetupError.rejected }
            guard let pin = session.certPin else { throw HomeAssistantCubeSetupError.noPairingPin }
            let config = publication.configuration
            if includeConnection {
                payload.baseURL = try config.connectionURL(token: publication.token).absoluteString
                payload.token = publication.token
                payload.allowLocalHTTP = config.allowLocalHTTP
            }
            payload.entityID = config.entityID
            payload.entityName = HomeAssistantEntitySelection(name: config.entityName).provisioningName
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
                                        method: String, adb: AdbBridge, target: VivoCubeHelperTarget) async throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        let plaintext = try encoder.encode(payload)
        guard plaintext.count <= 16_384 else { throw HomeAssistantCubeSetupError.setupTooLarge }
        let peer = try P256.KeyAgreement.PublicKey(x963Representation: identity.key)
        let ephemeral = P256.KeyAgreement.PrivateKey()
        let shared = try ephemeral.sharedSecretFromKeyAgreement(with: peer)
        let key = shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: Data(),
                                                sharedInfo: Data("Home Assistant Cube provisioning v1".utf8),
                                                outputByteCount: 32)
        guard let sealed = try AES.GCM.seal(plaintext, using: key).combined else {
            throw HomeAssistantCubeSetupError.rejected
        }
        let envelope = try encoder.encode(HomeAssistantSetupEnvelope(key: ephemeral.publicKey.x963Representation, sealed: sealed))
        let _: HomeAssistantSetupReply = try await homeAssistantRequest(adb, method, target: target,
                                                                        argument: envelope.base64EncodedString())
        checkVivoCubeHelper()
    }

    private func verifiedHomeAssistantIdentity(_ adb: AdbBridge, target: VivoCubeHelperTarget) async throws -> HomeAssistantSetupIdentity {
        guard let trusted = UserDefaults.standard.data(forKey: target.keyPreference) else {
            throw HomeAssistantCubeSetupError.verificationNeeded
        }
        let identity: HomeAssistantSetupIdentity = try await homeAssistantRequest(adb, "deviceKey", target: target)
        guard identity.key == trusted else { throw HomeAssistantCubeSetupError.verificationNeeded }
        return identity
    }

    private func checkVivoCubeHelperTarget(_ target: VivoCubeHelperTarget) throws {
        try Task.checkCancellation()
        guard vivoCubeHelperTarget == target else { throw HomeAssistantCubeSetupError.targetChanged }
    }

    private func homeAssistantBridge(for target: VivoCubeHelperTarget) async throws -> AdbBridge {
        try checkVivoCubeHelperTarget(target)
        guard let adb = AdbBridge.find() else { throw HomeAssistantCubeSetupError.noBridge }
        let bridge = AdbBridge(path: adb, ip: target.ip)
        guard await bridge.connect(), await bridge.state() == "device" else { throw HomeAssistantCubeSetupError.noBridge }
        try checkVivoCubeHelperTarget(target)
        return bridge
    }

    private func homeAssistantRequest<Reply: Decodable>(_ bridge: AdbBridge, _ method: String,
                                                        target: VivoCubeHelperTarget, argument: String? = nil) async throws -> Reply {
        try checkVivoCubeHelperTarget(target)
        var command = "content call --uri content://\(Self.vivoCubeHelperPackage).homeassistant --method \(method)"
        if let argument { command += " --arg '\(argument)'" }
        let output = await bridge.shell(command)
        try checkVivoCubeHelperTarget(target)
        guard let range = output.range(of: #"\bresult=[A-Za-z0-9+/]+={0,2}"#, options: .regularExpression),
              let data = Data(base64Encoded: String(output[range].dropFirst("result=".count))),
              let result = try? JSONDecoder().decode(HomeAssistantSetupReply.self, from: data) else {
            throw HomeAssistantCubeSetupError.noHelper
        }
        guard result.ok else { throw HomeAssistantCubeSetupError.rejected }
        return try JSONDecoder().decode(Reply.self, from: data)
    }

}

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
    var baseURL: String?
    var token: String?
    var entityID: String?
    var entityName: String?
    var allowLocalHTTP: Bool?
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
