import CryptoKit
import Foundation

enum ServerStatsProvider: String, CaseIterable, Codable, Identifiable {
    case beszel, truenas, glances

    var id: Self { self }

    var label: String {
        switch self {
        case .beszel: "Beszel"
        case .truenas: "TrueNAS"
        case .glances: "Glances"
        }
    }

    var secretLabel: String { self == .truenas ? "API key" : "Password" }
}

struct ServerStatsSource: Codable, Equatable, Identifiable {
    var id = UUID().uuidString.lowercased()
    var name = ""
    var provider = ServerStatsProvider.beszel
    var url = ""
    var username: String?
    var secret: String?
    var hasSecret: Bool?
    var machineId: String?
    var cpuSensor: String?
    var gpuSensor: String?
    var storageIds: [String] = []

    private enum CodingKeys: String, CodingKey {
        case id, name, provider, url, username, secret, hasSecret, machineId, cpuSensor, gpuSensor, storageIds
    }

    func encode(to encoder: any Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(id, forKey: .id)
        try fields.encode(name, forKey: .name)
        try fields.encode(provider, forKey: .provider)
        try fields.encode(url, forKey: .url)
        try fields.encodeIfPresent(username, forKey: .username)
        try fields.encodeIfPresent(secret, forKey: .secret)
        try fields.encodeIfPresent(machineId, forKey: .machineId)
        try fields.encodeIfPresent(cpuSensor, forKey: .cpuSensor)
        try fields.encodeIfPresent(gpuSensor, forKey: .gpuSensor)
        try fields.encode(storageIds, forKey: .storageIds)
    }
}

struct ServerStatsConfiguration: Decodable {
    let revision: Int
    let sources: [ServerStatsSource]
}

struct ServerStatsInspection: Decodable {
    struct Choice: Decodable, Identifiable {
        let id: String
        let name: String
        let kind: String?
        let usedPercent: Double?
        let capacityBytes: Int64?
    }

    struct StorageIssue: Decodable, Identifiable {
        let kind: Kind
        let reason: Reason

        enum Kind: String, Decodable {
            case pool = "Pool"
            case disk = "Disk"
            case mount = "Mount"
        }

        enum Reason: String, Decodable {
            case denied, unavailable
        }

        var id: Kind { kind }

        var message: String {
            if kind == .mount { return "Glances could not list mounts. Test the connection again." }
            let items = kind == .pool ? "pools" : "disks"
            switch reason {
            case .denied:
                let permission = kind == .pool ? "POOL_READ" : "DISK_READ"
                return "TrueNAS denied access to \(items). Check the account’s \(permission) permission."
            case .unavailable:
                return "TrueNAS could not list \(items). Test the connection again."
            }
        }
    }

    let machines: [Choice]
    let storage: [Choice]
    let cpuSensors: [Choice]?
    let gpuSensors: [Choice]?
    let storageIssues: [StorageIssue]?
}

struct ServerStatsDevice: Hashable {
    let serial: String
    let address: String

    private var preferenceKey: String { "ServerStatsDeviceKey.\(serial)" }

    var trustedKey: Data? { UserDefaults.standard.data(forKey: preferenceKey) }

    func trust(_ key: Data) {
        UserDefaults.standard.set(key, forKey: preferenceKey)
    }
}

enum ServerStatsSetupError: LocalizedError {
    case adbUnavailable, barUnavailable, invalidResponse, changedDevice, settingsTooLarge
    case rejected(String)

    var errorDescription: String? {
        switch self {
        case .adbUnavailable: "Install Android platform tools to configure Server Stats."
        case .barUnavailable: "Could not connect to this CoreBar over the debug bridge."
        case .invalidResponse: "Server Stats did not respond. Confirm it is installed and try again."
        case .changedDevice: "The CoreBar setup key changed. Reload and verify the code on the bar."
        case .settingsTooLarge: "The Server Stats settings are too large to send to the CoreBar. Select fewer disks or remove a source, then try again."
        case .rejected(let message): message
        }
    }
}

struct ServerStatsProvisioning {
    let device: ServerStatsDevice
    private static let maximumEnvelopeBytes = 96_000

    static func code(for key: Data) -> String {
        SHA256.hash(data: key).prefix(6).map { String(format: "%02X", $0) }.joined()
    }

    func deviceKey() async throws -> Data {
        struct Reply: Decodable { let key: Data }
        let reply: Reply = try await request("deviceKey")
        guard (try? P256.KeyAgreement.PublicKey(x963Representation: reply.key)) != nil else {
            throw ServerStatsSetupError.invalidResponse
        }
        return reply.key
    }

    func list() async throws -> ServerStatsConfiguration {
        _ = try await verifiedKey()
        return try await request("list")
    }

    func inspect(_ source: ServerStatsSource) async throws -> ServerStatsInspection {
        struct Inspection: Encodable { let source: ServerStatsSource }
        let argument = try await seal(Inspection(source: source))
        return try await request("inspect", argument: argument, timeout: 45)
    }

    func save(_ sources: [ServerStatsSource], revision: Int) async throws -> ServerStatsConfiguration {
        struct Save: Encodable {
            let sources: [ServerStatsSource]
            let revision: Int
        }
        let argument = try await seal(Save(sources: sources, revision: revision))
        return try await request("save", argument: argument)
    }

    private func verifiedKey() async throws -> Data {
        let key = try await deviceKey()
        guard key == device.trustedKey else { throw ServerStatsSetupError.changedDevice }
        return key
    }

    private struct Envelope: Encodable {
        let key: Data
        let sealed: Data
    }

    private func seal(_ payload: some Encodable) async throws -> String {
        let peer = try await verifiedKey()
        let publicKey = try P256.KeyAgreement.PublicKey(x963Representation: peer)
        let privateKey = P256.KeyAgreement.PrivateKey()
        let shared = try privateKey.sharedSecretFromKeyAgreement(with: publicKey)
        let key = shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: Data(),
                                               sharedInfo: Data("Server Stats provisioning v1".utf8),
                                               outputByteCount: 32)
        let data = try JSONEncoder().encode(payload)
        guard let sealed = try AES.GCM.seal(data, using: key).combined else {
            throw ServerStatsSetupError.invalidResponse
        }
        return try JSONEncoder().encode(Envelope(key: privateKey.publicKey.x963Representation, sealed: sealed)).base64EncodedString()
    }

    private struct Result: Decodable {
        let ok: Bool
        let error: String?
    }

    private func request<Reply: Decodable>(_ method: String, argument: String? = nil,
                                           timeout: TimeInterval = 10) async throws -> Reply {
        try Task.checkCancellation()
        if let argument, argument.utf8.count > Self.maximumEnvelopeBytes {
            throw ServerStatsSetupError.settingsTooLarge
        }
        guard let path = AdbBridge.find() else { throw ServerStatsSetupError.adbUnavailable }
        let bridge = AdbBridge(path: path, ip: device.address)
        guard await bridge.connect() else { throw ServerStatsSetupError.barUnavailable }
        try Task.checkCancellation()
        let command = "content call --uri content://nl.denoronha.deckhand.serverstats --method \(method)"
        let output = await bridge.shell(command + (argument.map { " --arg \($0)" } ?? ""), timeout: timeout)
        try Task.checkCancellation()
        guard let range = output.range(of: #"\bdata=[A-Za-z0-9+/]+={0,2}"#, options: .regularExpression),
              let data = Data(base64Encoded: String(output[range].dropFirst("data=".count))),
              let result = try? JSONDecoder().decode(Result.self, from: data) else {
            throw ServerStatsSetupError.invalidResponse
        }
        guard result.ok else {
            throw ServerStatsSetupError.rejected(result.error ?? "The CoreBar could not complete the request.")
        }
        guard let reply = try? JSONDecoder().decode(Reply.self, from: data) else {
            throw ServerStatsSetupError.invalidResponse
        }
        return reply
    }
}
