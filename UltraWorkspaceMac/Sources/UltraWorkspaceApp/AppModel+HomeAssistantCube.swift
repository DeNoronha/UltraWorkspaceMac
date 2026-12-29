import CryptoKit
import Foundation
import UltraBarKit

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
    let configuredCubeReachable: Bool?
}

private struct VivoCubeHelperTarget: Equatable {
    let serial: String
    let ip: String

    var keyPreference: String { "VivoCubeHelper.SetupKey.\(serial)" }
}

private enum VivoCubeHelperAction {
    case refresh, install(URL), start

    var busyLabel: String {
        switch self {
        case .refresh: "Checking VivoCube Helper…"
        case .install: "Installing VivoCube Helper…"
        case .start: "Starting VivoCube Helper…"
        }
    }
}

private enum HomeAssistantCubeSetupError: LocalizedError {
    case noBar, targetChanged, noBridge, noHelper, codeMismatch, verificationNeeded, noPairingPin, rejected
    case installFailed(String)

    var errorDescription: String? {
        switch self {
        case .noBar: "Select a paired CoreBar first."
        case .targetChanged: "The selected CoreBar changed. Try again on the current bar."
        case .noBridge: "Connect to the CoreBar in Settings → Debug Bridge."
        case .noHelper: "Install or update VivoCube Helper in Bar System, then try again."
        case .codeMismatch: "Enter the setup code shown on the CoreBar."
        case .verificationNeeded: "Verify the setup code under Home Assistant first."
        case .noPairingPin: "Reconnect with Deckhand to verify the CoreBar’s pairing certificate."
        case .rejected: "VivoCube Helper could not complete the request. Try again."
        case .installFailed(let detail):
            detail.isEmpty ? "The CoreBar could not install VivoCube Helper." : "VivoCube Helper installation failed. \(detail)"
        }
    }
}

@MainActor
extension AppModel {
    nonisolated static let vivoCubeHelperPackage = "nl.denoronha.deckhand.vivocube"
    nonisolated static let vivoCubeHelperAPK = "VivoCubeHelper"
    nonisolated static let vivoCubeHelperVersion = "1.0"
    nonisolated static let vivoCubeHelperVersionCode = 1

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

    func installVivoCubeHelper() {
        guard vivoCubeHelperTask == nil else { return }
        guard let apk = Self.bundledAPK(Self.vivoCubeHelperAPK) else {
            vivoCubeHelper.message = "The VivoCube Helper APK is missing from this Deckhand build."
            return
        }
        updateVivoCubeHelper(.install(apk))
    }

    func startVivoCubeHelper() { updateVivoCubeHelper(.start) }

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
            var status = VivoCubeHelperStatus()
            do {
                let adb = try await homeAssistantBridge(for: target)
                if case .install(let apk) = action {
                    let reply = await adb.install(apkPath: apk.path)
                    try checkVivoCubeHelperTarget(target)
                    guard reply.split(whereSeparator: \.isNewline).contains("Success") else {
                        let detail = reply.split(whereSeparator: \.isNewline).last?.trimmingCharacters(in: .whitespaces) ?? ""
                        throw HomeAssistantCubeSetupError.installFailed(String(detail.prefix(240)))
                    }
                }
                status.installed = await adb.packageVersion(Self.vivoCubeHelperPackage)
                try checkVivoCubeHelperTarget(target)
                if status.installed == nil, await adb.state() != "device" { throw HomeAssistantCubeSetupError.noBridge }
                status.checkedAt = Date()
                if status.installed != nil {
                    switch action {
                    case .refresh:
                        status.runtime = try await homeAssistantRequest(adb, "status", target: target)
                    case .install, .start:
                        let _: HomeAssistantSetupReply = try await homeAssistantRequest(adb, "start", target: target)
                        status.runtime = try await waitForVivoCubeHelper(adb, target: target)
                    }
                } else {
                    switch action {
                    case .refresh: break
                    case .install, .start: throw HomeAssistantCubeSetupError.noHelper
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

    func configureHomeAssistantCube(settings: AppSettings, session: CoreBarSession, serial: String, layer: Int?) async throws {
        guard let target = vivoCubeHelperTarget, target.ip == session.ip else { throw HomeAssistantCubeSetupError.noBar }
        guard let trusted = UserDefaults.standard.data(forKey: target.keyPreference) else {
            throw HomeAssistantCubeSetupError.verificationNeeded
        }
        let adb = try await homeAssistantBridge(for: target)
        let identity: HomeAssistantSetupIdentity = try await homeAssistantRequest(adb, "deviceKey", target: target)
        guard identity.key == trusted else { throw HomeAssistantCubeSetupError.verificationNeeded }
        var payload = HomeAssistantCubeSetup(revision: identity.revision, enabled: layer != nil)
        if let layer {
            guard let pin = session.certPin else { throw HomeAssistantCubeSetupError.noPairingPin }
            let token = settings.homeAssistantToken
            let config = try settings.homeAssistantCard.connection(token: token)
            payload.baseURL = config.baseURL.absoluteString
            payload.token = token
            payload.entityID = config.entityID
            payload.allowLocalHTTP = config.allowLocalHTTP
            payload.coreBarPort = Int(session.port)
            payload.coreBarToken = session.token
            payload.coreBarCertPin = pin
            payload.serial = serial
            payload.layer = layer
        }
        let peer = try P256.KeyAgreement.PublicKey(x963Representation: identity.key)
        let ephemeral = P256.KeyAgreement.PrivateKey()
        let shared = try ephemeral.sharedSecretFromKeyAgreement(with: peer)
        let key = shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: Data(),
                                                sharedInfo: Data("Home Assistant Cube provisioning v1".utf8),
                                                outputByteCount: 32)
        let plaintext = try JSONEncoder().encode(payload)
        guard plaintext.count <= 4096, let sealed = try AES.GCM.seal(plaintext, using: key).combined else {
            throw HomeAssistantCubeSetupError.rejected
        }
        let envelope = try JSONEncoder().encode(HomeAssistantSetupEnvelope(key: ephemeral.publicKey.x963Representation, sealed: sealed))
        let _: HomeAssistantSetupReply = try await homeAssistantRequest(adb, "save", target: target,
                                                                        argument: envelope.base64EncodedString())
        checkVivoCubeHelper()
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
    var allowLocalHTTP: Bool?
    var coreBarPort: Int?
    var coreBarToken: String?
    var coreBarCertPin: String?
    var serial: String?
    var layer: Int?
}
