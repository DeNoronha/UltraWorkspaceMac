import Foundation

/// High-level operations against one paired CoreBar, identified by IP + token.
/// Each call opens a fresh TLS connection (matching the reference client), so
/// operations are independent and safe to run sequentially.
public struct CoreBarSession: Sendable {
    public let ip: String
    public let token: String
    public let certPin: String?
    public let port: UInt16

    public init(ip: String, token: String, certPin: String?, port: UInt16 = Proto.controlPort) {
        self.ip = ip
        self.token = token
        self.certPin = certPin
        self.port = port
    }

    private func authedClient() async throws -> CoreBarClient {
        let client = CoreBarClient(host: ip, pinnedCertSHA256: certPin, port: port)
        try await client.connect()
        guard try await client.authenticate(token: token) else {
            await client.close()
            throw UltraBarError.authRejected
        }
        return client
    }

    /// Verify the stored token still authenticates. Returns the presented cert
    /// hash so the caller can pin it on first use.
    public func checkToken(timeout: TimeInterval = 8) async -> (accepted: Bool, presentedCert: String?, mismatch: Bool) {
        let client = CoreBarClient(host: ip, pinnedCertSHA256: certPin, port: port)
        do {
            try await client.connect()
            let ok = try await client.authenticate(token: token)
            let cert = await client.presentedCertSHA256
            await client.close()
            return (ok, cert, false)
        } catch UltraBarError.certPinMismatch {
            let cert = await client.presentedCertSHA256
            await client.close()
            return (false, cert, true)
        } catch {
            let cert = await client.presentedCertSHA256
            await client.close()
            return (false, cert, false)
        }
    }

    /// List the physical modules attached to the CoreBar. Tries the gateway
    /// config first (GET_COREBAR_CONFIG / 30740 — returns null on tested
    /// firmware, kept for firmwares that do answer), then a live bus scan
    /// (30100 → pushed 30102), then GET_DEVICE (1300) for logical devices.
    public func listModules() async throws -> [AttachedModule] {
        let client = try await authedClient()
        defer { Task { await client.close() } }
        let emptyObj = try JSONSerialization.data(withJSONObject: [String: Any]())
        // GET_COREBAR_CONFIG expects a ReadWriteRequest naming what to read.
        let gwReq = try JSONSerialization.data(withJSONObject: ["type": "GATEWAY_CONFIG"])

        var modules: [AttachedModule] = []
        if let line = try await client.request(act: Proto.actGetCoreBarConfig, dataJSON: gwReq, timeout: 15),
           let reply = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
           let data = reply["data"] as? [String: Any] {
            for key in ["canGateway", "meshGateway"] {
                if let gw = data[key] as? [String: Any], let eps = gw["endpoints"] as? [[String: Any]] {
                    modules.append(contentsOf: eps.map { Self.endpoint($0) })
                }
            }
            if let eps = data["endpoints"] as? [[String: Any]] {
                modules.append(contentsOf: eps.map { Self.endpoint($0) })
            }
        }
        if !modules.isEmpty { return modules }

        // Live bus scan: the gateway config is empty until a PC app writes it,
        // so trigger a QuantumLink discovery on both buses (CAN = magnetic,
        // mesh = wireless) and collect the pushed endpoints (act 30102, one per
        // found module).
        let canData = try JSONSerialization.data(withJSONObject: "can", options: [.fragmentsAllowed])
        let meshData = try JSONSerialization.data(withJSONObject: "mesh", options: [.fragmentsAllowed])
        try await client.fire(act: Proto.actModuleStartDiscovery, dataJSON: canData)
        try await client.fire(act: Proto.actModuleStartDiscovery, dataJSON: meshData)
        let found = await client.collect(act: Proto.actModuleDiscoveryReplay, duration: 16)
        var bySerial: [String: AttachedModule] = [:]
        for line in found {
            if let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
               let d = obj["data"] as? [String: Any] {
                let m = Self.endpoint(d)
                if !m.serial.isEmpty { bySerial[m.serial] = m }
            }
        }
        if !bySerial.isEmpty { return Array(bySerial.values) }

        // Fallback: GET_DEVICE (logical/integration devices).
        if let line = try await client.request(act: Proto.actGetDevice, dataJSON: emptyObj, timeout: 15),
           let reply = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
           let arr = reply["data"] as? [[String: Any]] {
            return arr.map { d in
                let serial = (d["serialNo"] as? String) ?? (d["id"] as? String) ?? ""
                return AttachedModule(deviceId: (d["id"] as? String) ?? serial,
                                      name: (d["name"] as? String) ?? "",
                                      type: (d["deviceType"] as? String) ?? "UNKNOWN",
                                      online: (d["online"] as? Bool) ?? true, serial: serial)
            }
        }
        return []
    }

    /// Provision the CoreBar: scan the buses and write the discovered modules
    /// into the gateway config (SET_GATEWAY_CONFIG / 30300) so they become
    /// controllable. Returns the merged module list, the endpoints blob to cache,
    /// and a diagnostic line. This changes device configuration (full replace).
    public func provision(scanSeconds: TimeInterval = 16, priorEndpoints: Data? = nil) async throws -> (modules: [AttachedModule], endpointsJSON: Data, diagnostic: String) {
        let client = try await authedClient()
        defer { Task { await client.close() } }
        let canData = try JSONSerialization.data(withJSONObject: "can", options: [.fragmentsAllowed])
        let meshData = try JSONSerialization.data(withJSONObject: "mesh", options: [.fragmentsAllowed])
        // Re-trigger discovery several times across the window: a module that is
        // asleep (often the DotKey) may only answer a later round.
        var found: [Data] = []
        let rounds = max(1, Int(scanSeconds / 5))
        for _ in 0..<rounds {
            try await client.fire(act: Proto.actModuleStartDiscovery, dataJSON: canData)
            try await client.fire(act: Proto.actModuleStartDiscovery, dataJSON: meshData)
            found += await client.collect(act: Proto.actModuleDiscoveryReplay, duration: 5)
        }

        // Start from the previously-written endpoints so a module that is asleep
        // during this scan (common for the DotKey) is not dropped from the config.
        // A freshly discovered endpoint overrides its remembered copy.
        var bySerial: [String: [String: Any]] = [:]
        if let priorEndpoints,
           let arr = try? JSONSerialization.jsonObject(with: priorEndpoints) as? [[String: Any]] {
            for d in arr {
                let s = Self.serialOf(d); if !s.isEmpty { bySerial[s] = d }
            }
        }
        let remembered = bySerial.count
        var freshCount = 0
        for line in found {
            guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  let d = obj["data"] as? [String: Any] else { continue }
            let serial = Self.serialOf(d)
            guard !serial.isEmpty else { continue }
            bySerial[serial] = d
            freshCount += 1
        }
        guard !bySerial.isEmpty else {
            return ([], Data("[]".utf8), "no modules found (are they awake? tap the CoreBar screen)")
        }

        // SET_GATEWAY_CONFIG (30300) takes the CoreBarConfiguration as the body
        // directly (SET_COREBAR_CONFIG/30741 wraps it in a ReadWriteRequest and
        // the device throws ClassCastException).
        // The launcher keys module ids ("uid") from the gateway config: profile
        // module bindings, SenseCube card topics and VIVO_CUBE_TOGGLE all look the
        // module up by uid. Discovery pushes omit it, so default uid = serial (the
        // vendor client writes the same) and give unnamed modules a readable name.
        let all: [[String: Any]] = bySerial.values.map { ep in
            var e = ep
            let serial = Self.serialOf(e)
            if (e["uid"] as? String)?.isEmpty ?? true { e["uid"] = serial }
            if (e["name"] as? String)?.isEmpty ?? true { e["name"] = Self.productType(e["productId"]) }
            return e
        }
        let canEps = all.filter { ($0["interfaceType"] as? String) != "mesh" }
        let meshEps = all.filter { ($0["interfaceType"] as? String) == "mesh" }
        let config: [String: Any] = [
            "canGateway": ["endpoints": canEps],
            "meshGateway": ["endpoints": meshEps],
        ]
        let reqData = try JSONSerialization.data(withJSONObject: config)
        var replyStr = "<no reply>"
        if let line = try await client.request(act: Proto.actSetGatewayConfig, dataJSON: reqData, timeout: 15) {
            replyStr = String(data: line, encoding: .utf8) ?? "<non-utf8>"
        }
        let endpointsJSON = (try? JSONSerialization.data(withJSONObject: all)) ?? Data("[]".utf8)
        let modules = all.map { Self.endpoint($0) }
        return (modules, endpointsJSON, "wrote \(modules.count) modules (\(freshCount) awake now, \(remembered) remembered) · setReply=\(replyStr.prefix(140))")
    }

    private static func serialOf(_ d: [String: Any]) -> String {
        (d["serialNumber"] as? String) ?? (d["serialNo"] as? String) ?? (d["uid"] as? String) ?? ""
    }

    /// Decode a cached endpoints blob (as produced by `provision`) into modules,
    /// so the app can show the last-known modules instantly, without a bus scan.
    public static func modulesFromEndpoints(_ data: Data) -> [AttachedModule] {
        guard let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return [] }
        return arr.map { endpoint($0) }
    }

    private static func endpoint(_ e: [String: Any]) -> AttachedModule {
        let serial = (e["serialNumber"] as? String) ?? (e["serialNo"] as? String) ?? (e["uid"] as? String) ?? ""
        let node = (e["netId"] as? Int).flatMap { (1...1022).contains($0) ? $0 : nil }
        return AttachedModule(
            deviceId: (e["uid"] as? String) ?? serial,
            name: (e["name"] as? String) ?? "",
            type: productType(e["productId"]),
            online: (e["online"] as? Bool) ?? true,
            serial: serial,
            wiredNode: (e["interfaceType"] as? String)?.lowercased() == "can" ? node : nil
        )
    }

    /// Map a QLinkProductId (int or name) to our normalized type string.
    private static func productType(_ v: Any?) -> String {
        if let s = v as? String, !s.isEmpty { return s.uppercased() }
        let n: Int? = (v as? Int) ?? (v as? NSNumber)?.intValue
        switch n {
        case 268435456: return "EXT_SCREEN"
        case 268435457: return "DOT_KEY"
        case 268435458: return "KNOB_KEY"
        case 268435459: return "VIVO_CUBE"
        case 268435460: return "SENSE_CUBE"
        case 268435461: return "PC_BOOT"
        case -1: return "GATEWAY"
        default: return "UNKNOWN"
        }
    }

    /// Diagnostic: send an act with empty `{}` data and return the raw reply line
    /// (as text). Used to inspect what a given firmware actually returns.
    public func rawRequest(act: Int, data: [String: Any] = [:], timeout: TimeInterval = 15) async throws -> String {
        let client = try await authedClient()
        defer { Task { await client.close() } }
        let json = try JSONSerialization.data(withJSONObject: data)
        guard let line = try await client.request(act: act, dataJSON: json, timeout: timeout) else {
            return "<no reply to act \(act)>"
        }
        return String(data: line, encoding: .utf8) ?? "<non-utf8 reply>"
    }

    public func readProperty(serial: String, deviceId: Int = Proto.deviceMain, propertyId: Int, timeout: TimeInterval = 8) async -> Int64? {
        do {
            let client = try await authedClient()
            defer { Task { await client.close() } }
            let data: [String: Any] = [
                "serialNo": serial, "deviceId": deviceId,
                "propertyId": propertyId, "extra": NSNull(),
            ]
            let json = try JSONSerialization.data(withJSONObject: data)
            guard let line = try await client.request(act: Proto.actReadProp, dataJSON: json, timeout: timeout),
                  let reply = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  code(reply) == 200,
                  let d = reply["data"] as? [String: Any],
                  let result = d["result"] else { return nil }
            return int64(result)
        } catch { return nil }
    }

    /// Raw property read: returns `data.result` as-is (string/number) or nil.
    public func readPropertyRaw(serial: String, deviceId: Int = Proto.deviceMain, propertyId: Int, timeout: TimeInterval = 8) async -> Any? {
        do {
            let client = try await authedClient()
            defer { Task { await client.close() } }
            let json = try JSONSerialization.data(withJSONObject: ["serialNo": serial, "deviceId": deviceId, "propertyId": propertyId, "extra": NSNull()])
            guard let line = try await client.request(act: Proto.actReadProp, dataJSON: json, timeout: timeout),
                  let reply = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  code(reply) == 200, let d = reply["data"] as? [String: Any] else { return nil }
            return d["result"]
        } catch { return nil }
    }

    // MARK: VivoCube Wi-Fi (property 7)
    //
    // The module downloads its packages itself. Out of the box it is joined to the
    // CoreBar's own hotspot ("AndroidAP_xxxx"), which Android may switch off when
    // idle → "hotspotIp ip address is empty" on upload. Joining the module to the
    // house Wi-Fi (what the vendor client does) makes the CoreBar hand out its LAN
    // address instead. Wire format (CONFIRMED by reading a real cube):
    // hex( [len][ssid bytes][len][password bytes] ).

    public struct ModuleWiFi: Sendable, Equatable {
        public var ssid: String
        public var password: String
        public init(ssid: String, password: String) { self.ssid = ssid; self.password = password }
        public var isCoreBarHotspot: Bool { ssid.hasPrefix("AndroidAP") }
    }

    public static func encodeWiFi(_ w: ModuleWiFi) -> String {
        func field(_ s: String) -> [UInt8] { let b = Array(s.utf8.prefix(255)); return [UInt8(b.count)] + b }
        return (field(w.ssid) + field(w.password)).map { String(format: "%02X", $0) }.joined()
    }

    public static func decodeWiFi(_ hex: String) -> ModuleWiFi? {
        var bytes: [UInt8] = []
        var idx = hex.startIndex
        while idx < hex.endIndex {
            guard let next = hex.index(idx, offsetBy: 2, limitedBy: hex.endIndex), let b = UInt8(hex[idx..<next], radix: 16) else { return nil }
            bytes.append(b); idx = next
        }
        var fields: [String] = []
        var i = 0
        while i < bytes.count {
            let n = Int(bytes[i]); i += 1
            guard i + n <= bytes.count else { return nil }
            fields.append(String(decoding: bytes[i..<i + n], as: UTF8.self)); i += n
        }
        guard fields.count >= 1 else { return nil }
        return ModuleWiFi(ssid: fields[0], password: fields.count > 1 ? fields[1] : "")
    }

    public func readModuleWiFi(serial: String) async -> ModuleWiFi? {
        guard let raw = await readPropertyRaw(serial: serial, propertyId: Proto.Property.wifiConfig) as? String else { return nil }
        return Self.decodeWiFi(raw)
    }

    /// Write the module's Wi-Fi credentials (property 7). The module reconnects
    /// on its own; give it ~20 s before the next upload.
    @discardableResult
    public func writeModuleWiFi(serial: String, _ w: ModuleWiFi) async -> Int? {
        await writeProperty(serial: serial, propertyId: Proto.Property.wifiConfig, value: Self.encodeWiFi(w))
    }

    @discardableResult
    public func writeProperty(serial: String, propertyId: Int, value: Any, timeout: TimeInterval = 8) async -> Int? {
        do {
            let client = try await authedClient()
            defer { Task { await client.close() } }
            let data: [String: Any] = [
                "serialNo": serial, "deviceId": Proto.deviceMain,
                "propertyId": propertyId, "value": value,
            ]
            let json = try JSONSerialization.data(withJSONObject: data)
            guard let line = try await client.request(act: Proto.actWriteProp, dataJSON: json, timeout: timeout),
                  let reply = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { return nil }
            return code(reply)
        } catch { return nil }
    }

    /// SenseCube ambient readings. Temp/humidity/light are pollable over the
    /// protocol (raw ints in `result`); the app does the scaling. Presence,
    /// audio and vibration are event-only and not exposed here.
    public struct SenseReading: Sendable {
        public var temperatureC: Double?   // °C
        public var humidity: Double?       // %RH
        public var lux: Int?               // illuminance
        public init(temperatureC: Double?, humidity: Double?, lux: Int?) {
            self.temperatureC = temperatureC; self.humidity = humidity; self.lux = lux
        }
    }

    public func readSenseCube(serial: String) async -> SenseReading {
        let t = await readProperty(serial: serial, deviceId: 11, propertyId: 1)
        let h = await readProperty(serial: serial, deviceId: 12, propertyId: 1)
        let l = await readProperty(serial: serial, deviceId: 10, propertyId: 1)
        return SenseReading(temperatureC: t.map { Double($0) / 10.0 },
                            humidity: h.map { Double($0) / 10.0 },
                            lux: l.map { Int($0) })
    }

    public func setScreen(serial: String, on: Bool) async -> Int? {
        await writeProperty(serial: serial, propertyId: Proto.Property.screen, value: on ? 1 : 0)
    }

    // MARK: VivoCube layers (property 9 = (layer << 16) | widgetId)
    //
    // The official client deploys ALL layers once (≤ 6, one Button widget each)
    // and then switches what is shown by writing property 9; it never
    // re-uploads to rotate. The CoreBar caches properties 4 (screen) and 9 and
    // re-applies them to the module on every status round, so a cached
    // layer/widget that is missing from the current package leaves the screen
    // black until property 9 points at an existing one again.

    public static func layerWidgetValue(layer: Int, widget: Int) -> Int { (layer << 16) | (widget & 0xFFFF) }

    /// Show `layer`/`widget` on a VivoCube (no upload).
    @discardableResult
    public func setLayer(serial: String, layer: Int, widget: Int) async -> Int? {
        await writeProperty(serial: serial, propertyId: Proto.Property.layerWidget,
                            value: Self.layerWidgetValue(layer: layer, widget: widget))
    }

    /// Which layer/widget the CoreBar currently has cached for this module.
    public func readLayerWidget(serial: String) async -> (layer: Int, widget: Int)? {
        guard let v = await readProperty(serial: serial, propertyId: Proto.Property.layerWidget) else { return nil }
        return (Int(v >> 16), Int(v & 0xFFFF))
    }

    /// Recover a black VivoCube: screen on + layer 1 / widget 101 (the ids every
    /// Deckhand package uses for its first layer).
    @discardableResult
    public func recoverDisplay(serial: String) async -> Bool {
        let a = await setScreen(serial: serial, on: true)
        let b = await setLayer(serial: serial, layer: 1, widget: 101)
        return a == 200 && b == 200
    }

    public func reboot(serial: String) async {
        _ = await writeProperty(serial: serial, propertyId: Proto.Property.reboot, value: true, timeout: 0.3)
    }

    /// One `/upload` POST, no retries: the raw (accepted, reply text) pair.
    public func uploadOnce(serial: String, tgz: Data) async -> (accepted: Bool, text: String) {
        (try? await postUpload(serial: serial, tgz: tgz)) ?? (false, "no HTTP reply")
    }

    /// VivoCube Wi-Fi state (property 6). Values and names are the vendor client's
    /// (`readWifiState` strings); CONFIRMED on hardware 2026-11-03: a package was
    /// applied ("updating config" on the cube) only with state 1, never with 3.
    public enum CubeWiFiState: Int, Sendable {
        case notConfigured = 0, connected = 1, notConnected = 2, connecting = 3
        public static func isConnected(_ raw: Int?) -> Bool { raw == CubeWiFiState.connected.rawValue }
        /// Short English label for the UI ("connected", "still connecting", …).
        public static func label(_ raw: Int?) -> String {
            switch raw.flatMap(CubeWiFiState.init(rawValue:)) {
            case .connected: return "connected"
            case .connecting: return "still connecting"
            case .notConnected: return "not connected"
            case .notConfigured: return "not configured"
            case nil: return raw.map { "unknown state \($0)" } ?? "not read yet"
            }
        }
    }

    /// What one `/upload` POST came back with, parsed once so `upload` can decide
    /// per case whether waiting can help.
    public enum UploadReply: Equatable, Sendable {
        case accepted
        /// "hotspotIp ip address is empty": the bar's link to the module had no address yet
        /// (right after a (re)boot or while the module re-joins). Clears by itself.
        case hotspotNoIp
        /// "module not found": the module is not in the gateway config; provisioning fixes it.
        case moduleNotFound
        /// "reply error:4" / "reply error:2": the cube is not on Wi-Fi. Waiting cannot clear it;
        /// the user has to (re)send the cube's Wi-Fi settings.
        case cubeOffline(code: Int)
        /// A bare `{"state":-1}` (no `msg`): the launcher's upload handler threw before it talked to the
        /// module. CONFIRMED on hardware 2026-11-04 from the bar's log: `ConnectivityManager$TooManyRequestsException`
        /// in `UploadServiceIns.getServerIp` — the launcher registers a network callback per upload and never
        /// releases it, and Android allows 100 per app. From then on every `/upload` fails the same way until
        /// the launcher process is restarted (`am force-stop com.ultrabar.launch` + start, or a reboot).
        /// `/upload/zip` does not go through that code and keeps working.
        case launcherExhausted
        /// `{"msg":"module offline","state":-1}`: the launcher thinks the module is gone. Either it really is (cube
        /// detached, battery flat) or the launcher holds a stale module object while the cube still answers on the
        /// bus — seen on hardware 2026-11-04 after a reboot and 2026-11-13 after six days of uptime (the cube's
        /// 0x056 ping replies kept coming; a launcher restart made the next upload `state:200`). The app tells the
        /// two apart over ADB (`AppModel.cubeAnswersOnBus`) and restarts the launcher only in the second case.
        case moduleOffline
        /// Anything else (module busy, module timeout, HTTP 5xx, empty body…).
        case other(String)

        public init(accepted: Bool, text: String) {
            if accepted { self = .accepted; return }
            if text.contains("\"state\":-1"), !text.contains("\"msg\"") { self = .launcherExhausted; return }
            if text.contains("hotspotIp") { self = .hotspotNoIp; return }
            if text.contains("module not found") { self = .moduleNotFound; return }
            if text.contains("module offline") { self = .moduleOffline; return }
            if let r = text.range(of: "reply error:"),
               let n = Int(text[r.upperBound...].prefix(while: { $0.isNumber })), n == 4 || n == 2 {
                self = .cubeOffline(code: n); return
            }
            self = .other(text)
        }
    }

    /// Error text for `UploadReply.launcherExhausted`; the app matches on it to restart the launcher.
    public static let launcherExhaustedText = "the bar's launcher is out of upload slots"
    /// Error text for `UploadReply.moduleOffline`; the app matches on it to check the bus and maybe restart the launcher.
    public static let moduleOfflineText = "the bar's launcher reports the module offline"

    /// Upload a layer package (tgz) to a module over HTTP. Retries only what can clear on
    /// its own: a module link without an IP (3 × 6 s) and an unregistered module (provision
    /// once). A cube that is off Wi-Fi, or any other rejection, fails immediately — the app
    /// shows the reply text (`FriendlyError` reads "reply error:4" from it). Cancelling the
    /// calling task stops the retries at the next sleep.
    public func upload(serial: String, tgz: Data) async throws -> Bool {
        var (accepted, text) = try await postUpload(serial: serial, tgz: tgz)
        var reply = UploadReply(accepted: accepted, text: text)
        var attempt = 0
        while reply == .hotspotNoIp, attempt < 3 {
            attempt += 1
            WireLog.shared.event("upload: module link not ready (hotspot has no IP) — retry \(attempt)/3 in 6 s")
            try await Task.sleep(nanoseconds: 6_000_000_000)
            (accepted, text) = try await postUpload(serial: serial, tgz: tgz)
            reply = UploadReply(accepted: accepted, text: text)
        }
        if reply == .moduleNotFound {
            WireLog.shared.event("upload: module not registered — provisioning then retrying")
            _ = try? await provision(scanSeconds: 14)
            try await Task.sleep(nanoseconds: 1_500_000_000)
            (accepted, text) = try await postUpload(serial: serial, tgz: tgz)
            reply = UploadReply(accepted: accepted, text: text)
        }
        try Task.checkCancellation()
        switch reply {
        case .accepted:
            return true
        case .hotspotNoIp:
            throw UltraBarError.uploadRejected("the CoreBar's link to the module is not up yet (its module hotspot has no IP address). Wait a minute, or detach and re-attach the VivoCube, then publish again")
        case .cubeOffline(let code):
            WireLog.shared.event("upload: cube is off Wi-Fi (reply error:\(code)) — not retrying")
            throw UltraBarError.uploadRejected(text)
        case .launcherExhausted:
            WireLog.shared.event("upload: bare state:-1 — the launcher is out of upload slots (network-callback leak); it needs a restart")
            throw UltraBarError.uploadRejected(Self.launcherExhaustedText)
        case .moduleOffline:
            WireLog.shared.event("upload: the launcher reports the module offline")
            throw UltraBarError.uploadRejected(Self.moduleOfflineText)
        case .moduleNotFound, .other:
            throw UltraBarError.uploadRejected(text)
        }
    }

    // MARK: CoreBar big screen (1424×280)
    //
    // The CoreBar's own screen takes ordinary image files (jpg/png), not the
    // RGB565 tgz used by modules. Assets are delivered as a .zip that the device
    // unzips into its external files dir under `subDir`; images can then be
    // referenced by the relative path "<subDir>/<file>". `isFull = true` wipes
    // the subdir first. Route: POST :8080/upload/zip?subDir=<x>&isFull=<bool>.

    @discardableResult
    public func uploadScreenZip(_ zip: Data, subDir: String, isFull: Bool = false) async throws -> (accepted: Bool, text: String) {
        let q = "subDir=\(subDir.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? subDir)&isFull=\(isFull)"
        guard let url = URL(string: "http://\(ip):\(Proto.uploadPort)/upload/zip?\(q)") else {
            throw UltraBarError.protocolError("bad upload URL")
        }
        let boundary = "ubw-\(UUID().uuidString)"
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        var body = Data()
        body.append("--\(boundary)\r\n".data(using: .utf8)!)
        body.append("Content-Disposition: form-data; name=\"file\"; filename=\"assets.zip\"\r\n".data(using: .utf8)!)
        body.append("Content-Type: application/zip\r\n\r\n".data(using: .utf8)!)
        body.append(zip)
        body.append("\r\n--\(boundary)--\r\n".data(using: .utf8)!)
        req.httpBody = body

        WireLog.shared.http("POST \(url.absoluteString) (\(zip.count) B zip)")
        let (data, resp) = try await URLSession.shared.data(for: req)
        let text = String(data: data, encoding: .utf8) ?? ""
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        WireLog.shared.http("← \(status) \(text.prefix(200))")
        let accepted = (200..<300).contains(status)
        return (accepted, text.isEmpty ? "HTTP \(status)" : text)
    }

    /// Non-destructive: show a full-screen image on the CoreBar screen right now
    /// (PREVIEW_SCREENSAVER / act 30742). One-shot; does NOT change saved config
    /// or any profile/page.
    ///
    /// `url` MUST be an http(s) URL: the firmware's `FullScreenMediaDialog`
    /// fetches images with `HttpURLConnection(new URL(url))` and silently
    /// dismisses on anything else. The handler never calls `reply`, so the
    /// device does not acknowledge this act — we fire it and wait only briefly
    /// for an (optional) error frame. Use `PreviewServer` to host the image.
    @discardableResult
    public func previewScreen(url: String, isVideo: Bool = false) async throws -> String {
        guard url.lowercased().hasPrefix("http://") || url.lowercased().hasPrefix("https://") else {
            throw UltraBarError.protocolError("preview url must be http(s): the CoreBar fetches it over HTTP")
        }
        let client = try await authedClient()
        defer { Task { await client.close() } }
        let payload: [String: Any] = ["url": url, "mediaType": isVideo ? "VIDEO" : "IMAGE"]
        let json = try JSONSerialization.data(withJSONObject: payload)
        if let line = try await client.request(act: Proto.actPreviewScreensaver, dataJSON: json, timeout: 1.5) {
            return String(data: line, encoding: .utf8) ?? "<non-utf8>"
        }
        return "sent (the CoreBar does not acknowledge 30742; watch the screen)"
    }

    // MARK: CoreBar pages (profiles)
    //
    // The vendor client never reads profiles back; it owns them and full-replaces
    // with BATCH_SAVE_PROFILE (1108). The only read is SCENE_DEPENDS_PROFILE
    // (30710), which lists ids + names. A missing/empty array wipes the home
    // screen, so callers must always send the complete list.

    /// An app installed on the bar (GET_APP_LIST 1000 with data "ALL"). `allowProfile` = may be a
    /// page card (`{type:"APPS", param:{package}}`); `port`/`sessionToken` = it has a web UI at
    /// `http://<bar>:<port>?sessionToken=…`.
    public struct AppInfo: Sendable, Hashable {
        public let packageName: String, appName: String, versionName: String
        public let systemApp: Bool, allowProfile: Bool, isScreensaver: Bool
        public let port: Int?, sessionToken: String?, iconUrl: String?
        public init(packageName: String, appName: String, versionName: String, systemApp: Bool = false, allowProfile: Bool = true,
                    isScreensaver: Bool = false, port: Int? = nil, sessionToken: String? = nil, iconUrl: String? = nil) {
            self.packageName = packageName; self.appName = appName; self.versionName = versionName
            self.systemApp = systemApp; self.allowProfile = allowProfile; self.isScreensaver = isScreensaver
            self.port = port; self.sessionToken = sessionToken; self.iconUrl = iconUrl
        }
    }

    /// The bar's apps as Android's package manager lists them, for when the launcher does not answer APP_LIST (30740):
    /// launcher 1.0.10 answered "act error" to it on 2026-12-12. `dump` is `dumpsys package packages` reduced to its
    /// `Package [name]` and `versionName=` lines, `system` is `pm list packages -s`. Kept: every app that was installed
    /// later, and the firmware's own `com.ultrabar.*` apps except the launcher, the bridge and the keyboard. Names
    /// come from `labels` (package to name) or from the package name; a package named `….screensaver` is a screensaver.
    public static func appsFromPackageManager(dump: String, system: String, labels: [String: String] = [:]) -> [AppInfo] {
        let systemSet = Set(system.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "package:", with: "") })
        let hidden: Set<String> = ["com.ultrabar.launch", "com.ultrabar.hub", "com.ultrabar.inputmethod"]
        var out: [AppInfo] = [], current: String?
        for raw in dump.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("Package ["), let end = line.firstIndex(of: "]") {
                current = String(line[line.index(line.startIndex, offsetBy: 9)..<end])
            } else if line.hasPrefix("versionName="), let pkg = current {
                current = nil
                let sys = systemSet.contains(pkg)
                guard !hidden.contains(pkg), !sys || pkg.hasPrefix("com.ultrabar.") else { continue }
                let last = pkg.split(separator: ".").last.map(String.init) ?? pkg
                let saver = last == "screensaver"
                let fallback = saver ? (pkg.split(separator: ".").dropLast().last.map(String.init) ?? pkg) : last
                out.append(AppInfo(packageName: pkg, appName: labels[pkg] ?? fallback.prefix(1).uppercased() + fallback.dropFirst(),
                                   versionName: String(line.dropFirst("versionName=".count)), systemApp: sys, allowProfile: !saver, isScreensaver: saver))
            }
        }
        return out.sorted { $0.appName.localizedCaseInsensitiveCompare($1.appName) == .orderedAscending }
    }

    /// Installed apps. Uses GET_COREBAR_CONFIG (30740) `{type:"APP_LIST", value:"ALL"}` — the launcher's
    /// `AppListRead`, which returns the full `AppDetail` *including screensavers*; GET_APP_LIST (1000)
    /// leaves the screensavers out (and on launcher 1.0.3 returned only name + package).
    public func listApps() async throws -> [AppInfo] {
        let client = try await authedClient()
        defer { Task { await client.close() } }
        let req = try JSONSerialization.data(withJSONObject: ["type": "APP_LIST", "value": "ALL"])
        guard let line = try await client.request(act: 30740, dataJSON: req, timeout: 10),
              let reply = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else {
            throw UltraBarError.protocolError("no reply to GET_COREBAR_CONFIG APP_LIST (30740)")
        }
        guard code(reply) == 200 else { throw UltraBarError.protocolError("30740 APP_LIST failed: \(String(data: line, encoding: .utf8) ?? "")") }
        let arr = (reply["data"] as? [[String: Any]]) ?? []
        func b(_ d: [String: Any], _ k: String) -> Bool { (d[k] as? Bool) ?? ((d[k] as? NSNumber)?.boolValue ?? false) }
        return arr.compactMap { d in
            guard let pkg = (d["packageName"] as? String) ?? (d["application"] as? String) else { return nil }
            let cfg = d["config"] as? [String: Any] ?? [:]
            let port = (cfg["port"] as? Int) ?? (d["port"] as? Int)
            // The icon URL is loaded by the app's image views: only a web URL, never file:// or another scheme the bar picks.
            let icon = ((d["iconUrl"] as? String) ?? (d["icon"] as? String)).flatMap { u -> String? in
                let l = u.lowercased(); return l.hasPrefix("http://") || l.hasPrefix("https://") ? u : nil
            }
            return AppInfo(packageName: pkg, appName: (d["appName"] as? String) ?? pkg,
                           versionName: (d["versionName"] as? String) ?? "",
                           // fastjson names Java `isXxx` booleans without the prefix: `screensaver`, `config`.
                           systemApp: b(d, "systemApp"), allowProfile: b(d, "allowProfile"), isScreensaver: b(d, "isScreensaver") || b(d, "screensaver"),
                           port: (port ?? 0) > 0 ? port : nil,
                           sessionToken: (cfg["sessionToken"] as? String) ?? (d["sessionToken"] as? String),
                           iconUrl: icon)
        }
    }

    public struct PageInfo: Sendable, Hashable { public let id: String; public let name: String }

    /// List the page (profile) ids and names currently on the CoreBar.
    public func listPages() async throws -> [PageInfo] {
        let client = try await authedClient()
        defer { Task { await client.close() } }
        let json = try JSONSerialization.data(withJSONObject: [String: Any]())
        guard let line = try await client.request(act: Proto.actSceneDependsProfile, dataJSON: json, timeout: 10),
              let reply = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else {
            throw UltraBarError.protocolError("no reply to SCENE_DEPENDS_PROFILE (30710)")
        }
        guard code(reply) == 200 else { throw UltraBarError.protocolError("30710 failed: \(String(data: line, encoding: .utf8) ?? "")") }
        let arr = (reply["data"] as? [[String: Any]]) ?? []
        return arr.compactMap { d in
            guard let id = (d["value"] as? String) ?? (d["id"] as? String) else { return nil }
            return PageInfo(id: id, name: (d["label"] as? String) ?? (d["name"] as? String) ?? id)
        }
    }

    /// DESTRUCTIVE: replace ALL pages on the CoreBar with `profiles` (ProfileDTO
    /// dictionaries). Refuses an empty list (that would wipe the home screen).
    @discardableResult
    public func savePages(_ profiles: [[String: Any]]) async throws -> String {
        guard !profiles.isEmpty else { throw UltraBarError.protocolError("refusing to save an empty page list (it would wipe the CoreBar home screen)") }
        for p in profiles {
            guard let id = p["id"] as? String, !id.isEmpty, id != "null" else { throw UltraBarError.protocolError("every page needs a non-empty id") }
            guard p["widget"] is [Any] else { throw UltraBarError.protocolError("page \(id) needs a widget array (may be empty)") }
        }
        let client = try await authedClient()
        defer { Task { await client.close() } }
        let json = try JSONSerialization.data(withJSONObject: profiles)
        guard let line = try await client.request(act: Proto.actBatchSaveProfile, dataJSON: json, timeout: 12) else {
            throw UltraBarError.protocolError("no reply to BATCH_SAVE_PROFILE (1108)")
        }
        let text = String(data: line, encoding: .utf8) ?? "<non-utf8>"
        if let reply = try? JSONSerialization.jsonObject(with: line) as? [String: Any], code(reply) != 200 {
            throw UltraBarError.protocolError("1108 rejected: \(text.prefix(200))")
        }
        return text
    }

    /// Switch the CoreBar to page `id` (TRIGGER_PROFILE_CHANGE 1103). Also exits the screensaver.
    @discardableResult
    public func switchPage(id: String) async throws -> String {
        let client = try await authedClient()
        defer { Task { await client.close() } }
        let json = try JSONSerialization.data(withJSONObject: id, options: [.fragmentsAllowed])
        guard let line = try await client.request(act: Proto.actTriggerProfileChange, dataJSON: json, timeout: 10) else {
            throw UltraBarError.protocolError("no reply to TRIGGER_PROFILE_CHANGE (1103)")
        }
        let text = String(data: line, encoding: .utf8) ?? "<non-utf8>"
        if let reply = try? JSONSerialization.jsonObject(with: line) as? [String: Any], code(reply) != 200 {
            throw UltraBarError.protocolError("1103 rejected: \(text.prefix(200))")
        }
        return text
    }

    /// Configure the CoreBar's built-in WEATHER card. The firmware ships with a
    /// placeholder AccuWeather key ("YOUR_REAL_API_KEY"), so the card shows "--"
    /// until a real key is set via INTEGRATED_CONFIG_SET (1010) for the virtual
    /// package "com.ultrabar.weather" (`{apiKey, metric}`; language follows the
    /// device). The key is stored on the device.
    @discardableResult
    public func setWeatherAPIKey(_ apiKey: String, metric: Bool) async throws -> String {
        let trimmed = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw UltraBarError.protocolError("empty AccuWeather API key") }
        let client = try await authedClient()
        defer { Task { await client.close() } }
        let payload: [String: Any] = ["packageName": "com.ultrabar.weather", "config": ["apiKey": trimmed, "metric": metric]]
        let json = try JSONSerialization.data(withJSONObject: payload)
        guard let line = try await client.request(act: Proto.actIntegratedConfigSet, dataJSON: json, timeout: 10) else {
            throw UltraBarError.protocolError("no reply to INTEGRATED_CONFIG_SET (1010)")
        }
        let text = String(data: line, encoding: .utf8) ?? "<non-utf8>"
        if let reply = try? JSONSerialization.jsonObject(with: line) as? [String: Any], code(reply) != 200 {
            throw UltraBarError.protocolError("weather config rejected: \(text.prefix(160))")
        }
        return text
    }

    /// Upload one image into the CoreBar's `deckhand/` asset folder (never without a subDir:
    /// an empty subDir with the device's default isFull=true wipes every app's files).
    public func uploadPageAsset(_ image: Data, name: String) async throws {
        let zip = ZipWriter.archive([ZipWriter.Entry(name: name, data: image)])
        let (ok, text) = try await uploadScreenZip(zip, subDir: "deckhand", isFull: false)
        guard ok else { throw UltraBarError.uploadRejected(text) }
    }

    /// Last `/upload` reply text (for diagnostics). Session structs are values, so
    /// this lives in a shared box.
    public var lastUploadReply: String { get { UploadDiag.shared.last } nonmutating set { UploadDiag.shared.last = newValue } }
    public final class UploadDiag: @unchecked Sendable {
        public static let shared = UploadDiag()
        private let lock = NSLock()
        private var _last = ""; private var _at: Date?
        public var last: String { get { lock.withLock { _last } } set { lock.withLock { _last = newValue; _at = Date() } } }
        public var at: Date? { lock.withLock { _at } }
    }

    private func postUpload(serial: String, tgz: Data) async throws -> (accepted: Bool, text: String) {
        let boundary = "ubw-\(UUID().uuidString)"
        guard let url = URL(string: "http://\(ip):\(Proto.uploadPort)/upload?serialNo=\(serial.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? serial)") else {
            throw UltraBarError.protocolError("bad upload URL")
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        var body = Data()
        body.append("--\(boundary)\r\n".data(using: .utf8)!)
        // The serial comes from a discovery reply; only plain characters may reach the multipart header.
        let fileName = serial.filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
        body.append("Content-Disposition: form-data; name=\"file\"; filename=\"\(fileName).tgz\"\r\n".data(using: .utf8)!)
        body.append("Content-Type: application/gzip\r\n\r\n".data(using: .utf8)!)
        body.append(tgz)
        body.append("\r\n--\(boundary)--\r\n".data(using: .utf8)!)
        req.httpBody = body

        WireLog.shared.http("POST \(url.absoluteString) (\(tgz.count) B tgz)")
        let (data, resp) = try await URLSession.shared.data(for: req)
        let text = String(data: data, encoding: .utf8) ?? ""
        WireLog.shared.http("← \((resp as? HTTPURLResponse)?.statusCode ?? 0) \(text.prefix(200))")
        let httpOK = (resp as? HTTPURLResponse).map { (200..<300).contains($0.statusCode) } ?? false
        let accepted = httpOK && text.contains("\"state\":200") && text.contains("\"msg\":\"ok\"")
        UploadDiag.shared.last = accepted ? "accepted (\(Date().formatted(date: .omitted, time: .standard)))" : "\(text.prefix(120)) (\(Date().formatted(date: .omitted, time: .standard)))"
        return (accepted, text.isEmpty ? "HTTP \((resp as? HTTPURLResponse)?.statusCode ?? 0)" : text)
    }

    // helpers
    private func code(_ obj: [String: Any]) -> Int? {
        if let v = obj["code"] as? Int { return v }
        if let n = obj["code"] as? NSNumber { return n.intValue }
        return nil
    }
    private func int64(_ v: Any) -> Int64? {
        if let i = v as? Int64 { return i }
        if let i = v as? Int { return Int64(i) }
        if let n = v as? NSNumber { return n.int64Value }
        if let s = v as? String, let i = Int64(s) { return i }
        return nil
    }
}
