import Foundation
import UltraBarKit

/// What Settings → Debug bridge shows: is adb on the Mac, does the bar answer on Wi-Fi, will it after a reboot, is it on USB.
struct AdbStatus: Sendable {
    var adbPath: String?
    var wifi: Bool? = nil          // nil = not checked yet
    var persistent: Bool? = nil
    /// The bar answers on 5555 but has not accepted this Mac yet (its screen shows "Allow debugging?").
    var unauthorized = false
    /// What `adb connect` said when it failed (e.g. "failed to connect to 192.168.1.20:5555: No route to host").
    var connectError: String?
    var usbSerials: [String] = []
    var checkedAt: Date?
    var message: String?
}

extension AppModel {
    /// Refresh the status: adb present, `adb connect ip:5555`, persist property, USB devices.
    func checkAdb(restartServer: Bool = false) {
        guard !adbBusy else { return }
        adbBusy = true
        Task {
            defer { adbBusy = false }
            var st = AdbStatus(adbPath: AdbBridge.find(), checkedAt: Date())
            guard let adb = st.adbPath else { st.message = "adb is not installed on this Mac: brew install --cask android-platform-tools"; adbStatus = st; return }
            if restartServer {
                let bridge = AdbBridge(path: adb, ip: ipForSelected() ?? "")
                guard await bridge.restartServer() else {
                    st.message = "Could not restart the Mac ADB server."
                    adbStatus = st
                    return
                }
            }
            st.usbSerials = await AdbBridge.usbSerials(adb: adb)
            if let ip = ipForSelected() {
                let b = AdbBridge(path: adb, ip: ip)
                let answer = await b.connectAnswer()
                st.wifi = answer.ok
                if !answer.ok { st.connectError = answer.text }
                if restartServer && st.wifi != true {
                    st.message = "The Mac ADB server restarted, but the CoreBar did not reconnect."
                }
                if st.wifi == true {
                    let state = await b.state()
                    st.unauthorized = state.contains("unauthorized")
                    if !st.unauthorized { st.persistent = await b.isPersistent() }
                }
            } else {
                st.message = "No CoreBar selected."
            }
            adbStatus = st
        }
    }

    /// The USB trick: `adb tcpip 5555` on the bar attached over USB, then connect over Wi-Fi.
    func enableWifiAdbOverUSB() {
        guard !adbBusy, let adb = AdbBridge.find() else { return }
        guard let serial = adbStatus.usbSerials.first else { say("Plug the bar into this Mac over USB first (and accept the debugging prompt on the bar)."); return }
        adbBusy = true
        Task {
            defer { adbBusy = false }
            let out = await AdbBridge.enableTcpip(adb: adb, usbSerial: serial)
            if out.contains("restarting in TCP mode") {
                say("WiFi ADB is on until the bar's next reboot. Connecting…")
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                adbBusy = false; checkAdb()
            } else {
                say("adb tcpip failed: \(out.trimmingCharacters(in: .whitespacesAndNewlines))")
            }
        }
    }

    /// Make the bar keep Wi-Fi ADB on across reboots: `persist.adb.tcp.port=5555` plus USB debugging on (verified 2026-11-06).
    func makeWifiAdbPersistent() {
        guard !adbBusy, let adb = AdbBridge.find(), let ip = ipForSelected() else { return }
        adbBusy = true
        Task {
            defer { adbBusy = false }
            let b = AdbBridge(path: adb, ip: ip)
            guard await b.connect() else { say("The bar does not accept the debug bridge. Turn on WiFi ADB in the bar's Developer options first."); return }
            if await b.makePersistent() {
                say("The debug bridge now stays on after a reboot.")
                adbStatus.persistent = true; adbStatus.wifi = true
            } else {
                say("The bar did not accept the settings (persist.adb.tcp.port 5555 and USB debugging on).")
            }
        }
    }
}
