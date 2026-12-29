import CryptoKit
import Foundation
import UltraBarKit

private enum HomeAssistantCubeSetupError: LocalizedError {
    case noBar, noBridge, noHelper, codeMismatch, verificationNeeded, noPairingPin, rejected

    var errorDescription: String? {
        switch self {
        case .noBar: "Select a paired CoreBar first."
        case .noBridge: "Connect to the CoreBar in Settings → Debug Bridge."
        case .noHelper: "Install the Deckhand Home preview on the CoreBar and try again."
        case .codeMismatch: "Enter the setup code shown on the CoreBar."
        case .verificationNeeded: "Verify the setup code under Home Assistant first."
        case .noPairingPin: "Reconnect with Deckhand to verify the CoreBar’s pairing certificate."
        case .rejected: "The CoreBar could not save the Home Assistant configuration. Try again."
        }
    }
}

@MainActor
extension AppModel {
    private var homeAssistantKeyPreference: String? {
        selectedCoreBar.map { "HomeAssistantCube.SetupKey.\($0.serialNo)" }
    }

    var hasHomeAssistantSetupKey: Bool {
        homeAssistantKeyPreference.flatMap { UserDefaults.standard.data(forKey: $0) } != nil
    }

    func showHomeAssistantSetupCode() async throws {
        let adb = try await homeAssistantBridge()
        let response = await adb.shell("am start -n nl.denoronha.deckhand.home/.HomeAssistantSetupActivity")
        guard response.contains("Starting:"), !response.contains("Error") else { throw HomeAssistantCubeSetupError.noHelper }
    }

    func verifyHomeAssistantSetupCode(_ code: String) async throws {
        guard let preference = homeAssistantKeyPreference else { throw HomeAssistantCubeSetupError.noBar }
        let adb = try await homeAssistantBridge()
        let reply: HomeAssistantSetupIdentity = try await homeAssistantRequest(adb, "deviceKey")
        _ = try P256.KeyAgreement.PublicKey(x963Representation: reply.key)
        let cleaned = code.uppercased().filter { !$0.isWhitespace && $0 != "-" }
        let expected = SHA256.hash(data: reply.key).prefix(6).map { String(format: "%02X", $0) }.joined()
        guard cleaned == expected, homeAssistantKeyPreference == preference else { throw HomeAssistantCubeSetupError.codeMismatch }
        UserDefaults.standard.set(reply.key, forKey: preference)
    }

    func configureHomeAssistantCube(settings: AppSettings, session: CoreBarSession, serial: String, layer: Int?) async throws {
        guard let preference = homeAssistantKeyPreference,
              let trusted = UserDefaults.standard.data(forKey: preference) else {
            throw HomeAssistantCubeSetupError.verificationNeeded
        }
        let adb = try await homeAssistantBridge()
        guard adb.ip == session.ip else { throw HomeAssistantCubeSetupError.noBar }
        let identity: HomeAssistantSetupIdentity = try await homeAssistantRequest(adb, "deviceKey")
        guard identity.key == trusted else { throw HomeAssistantCubeSetupError.verificationNeeded }
        try Task.checkCancellation()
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
        let _: HomeAssistantSetupReply = try await homeAssistantRequest(adb, "save", argument: envelope.base64EncodedString())
    }

    private func homeAssistantBridge() async throws -> AdbBridge {
        guard let ip = ipForSelected() else { throw HomeAssistantCubeSetupError.noBar }
        guard let adb = AdbBridge.find() else { throw HomeAssistantCubeSetupError.noBridge }
        let bridge = AdbBridge(path: adb, ip: ip)
        guard await bridge.connect() else { throw HomeAssistantCubeSetupError.noBridge }
        return bridge
    }

    private func homeAssistantRequest<Reply: Decodable>(_ bridge: AdbBridge, _ method: String,
                                                        argument: String? = nil) async throws -> Reply {
        try Task.checkCancellation()
        var command = "content call --uri content://nl.denoronha.deckhand.home.homeassistant --method \(method)"
        if let argument { command += " --arg '\(argument)'" }
        let output = await bridge.shell(command)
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
