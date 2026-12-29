import Foundation
import UltraBarKit

/// Apps page: the vendor marketplace (install / update) and the apps on the bar (uninstall).
extension AppModel {
    /// The apps on the bar: from the launcher (names, icons, which may have a card), or, when it does not answer the
    /// request, from Android's package manager over the debug bridge (names of Deckhand's own apps, no icons from the
    /// bar). nil when neither can be read: what is shown stays as it was.
    func readBarApps(_ session: CoreBarSession) async -> [CoreBarSession.AppInfo]? {
        do { return try await session.listApps() } catch {
            guard let adb = AdbBridge.find() else { return nil }
            let bridge = AdbBridge(path: adb, ip: session.ip)
            guard await bridge.connect() else { return nil }
            let dump = await bridge.shell("dumpsys package packages | grep -E '^  Package \\[|^    versionName='")
            let system = await bridge.shell("pm list packages -s")
            var labels = Dictionary(uniqueKeysWithValues: Self.barAppPages.map { (BarPages.package(for: $0.page), $0.label) })
            labels[Self.homePackage] = "Deckhand Home"
            for a in storeApps + storeScreensavers { labels[a.package] = a.name }
            let list = CoreBarSession.appsFromPackageManager(dump: dump, system: system, labels: labels)
            guard !list.isEmpty else { return nil }
            WireLog.shared.event("apps: the launcher did not answer APP_LIST (\(FriendlyError.text(error))); \(list.count) apps read over the debug bridge")
            return list
        }
    }

    func refreshAppStore(fetchCatalogue: Bool = true) {
        guard let bar = selectedCoreBar, let session = session(for: bar) else { return }
        Task {
            let list = await readBarApps(session)
            guard selectedSerial == bar.serialNo else { return }
            if let list { barApps = list }
            refreshTurnedOffApps()
            if let config = try? await session.readScreensaver(), selectedSerial == bar.serialNo {
                screensaver = config
            }
        }
        guard fetchCatalogue else { return }
        Task {
            do {
                let apps = try await BarAppStore.fetch()
                guard selectedSerial == bar.serialNo else { return }
                storeApps = apps
                appStoreError = nil
                do {
                    let screensavers = try await BarAppStore.fetch(appType: BarAppStore.screensaversType)
                    guard selectedSerial == bar.serialNo else { return }
                    storeScreensavers = screensavers
                } catch {
                    guard selectedSerial == bar.serialNo else { return }
                    appStoreError = "The screensaver catalogue did not answer: \(error.localizedDescription)"
                }
            } catch {
                guard selectedSerial == bar.serialNo else { return }
                appStoreError = "The marketplace did not answer: \(error.localizedDescription)"
            }
            for entry in storeApps + storeScreensavers {
                guard selectedSerial == bar.serialNo else { return }
                if let status = try? await session.appStatus(package: entry.package), selectedSerial == bar.serialNo {
                    appStatus[entry.package] = status
                }
            }
        }
    }

    /// Install (or update) from the marketplace; the bar fetches the package itself. Polls the status
    /// for up to a minute so the row flips to "Installed" and the Open <app> card appears.
    func installApp(_ package: String, name: String) {
        guard appBusy == nil else { return }
        Task { _ = await self.performInstall(package, name: name) }
    }

    /// Update everything the marketplace has a newer version of, one after another (the bar
    /// installs one app at a time).
    func updateAll(_ items: [(package: String, name: String)]) {
        guard appBusy == nil, !items.isEmpty else { return }
        Task {
            var done = 0
            for it in items { if await self.performInstall(it.package, name: it.name) { done += 1 } }
            say("Bar: \(done) of \(items.count) app\(items.count == 1 ? "" : "s") updated.")
        }
    }

    /// Installed marketplace apps and screensavers for which the catalogue has a higher versionCode.
    var marketUpdates: [(package: String, name: String)] {
        barApps.compactMap { a in marketUpdate(for: a.packageName).map { _ in (a.packageName, a.appName) } }
    }
    /// The catalogue entry when the bar's copy is older than the marketplace lists — unless an earlier update
    /// showed that the entry's file is the old version anyway (see `staleCatalogue`).
    func marketUpdate(for package: String) -> BarAppStore.StoreApp? {
        guard let s = (storeApps + storeScreensavers).first(where: { $0.package == package }) else { return nil }
        let code = appStatus[package]?.versionCode ?? 0
        guard code > 0, s.versionCode > code, staleCatalogue[package] != s.versionCode else { return nil }
        return s
    }
    /// "marketplace lists 1.0.1, its file is 1.0.0" for an entry the vendor has not fixed yet.
    func staleCatalogueNote(_ package: String) -> String? {
        guard let s = (storeApps + storeScreensavers).first(where: { $0.package == package }), staleCatalogue[package] == s.versionCode,
              let st = appStatus[package] else { return nil }
        return "marketplace lists \(s.versionName), its file is \(st.versionName)"
    }
    /// Deckhand apps on the bar older than the APKs shipped with this build.
    var deckhandUpdates: [String] { Self.barAppPages.map(\.page).filter { barAppNeedsUpdate($0) } }
    /// Marketplace updates split by page: apps (with Deckhand's own) on Apps, screensavers on Screensavers, so each
    /// page's Update All counts and updates only what it lists.
    var appMarketUpdates: [(package: String, name: String)] {
        marketUpdates.filter { u in !(barApps.first { $0.packageName == u.package }?.isScreensaver ?? false) }
    }
    var screensaverUpdates: [(package: String, name: String)] {
        marketUpdates.filter { u in barApps.first { $0.packageName == u.package }?.isScreensaver ?? false }
    }
    var appUpdateCount: Int { appMarketUpdates.count + deckhandUpdates.count }
    /// Marketplace app updates (the bar does them) and Deckhand's own (over ADB), one after another.
    func updateApps() { updateAll(appMarketUpdates); updateBarApps(deckhandUpdates) }
    func updateScreensavers() { updateAll(screensaverUpdates) }

    /// One install/update; polls the status for up to a minute. Returns true when the bar reports it installed.
    @discardableResult
    func performInstall(_ package: String, name: String) async -> Bool {
        guard let bar = selectedCoreBar, let session = session(for: bar) else { return false }
        appBusy = package
        defer { appBusy = nil }
        do {
            let isScreensaver = storeScreensavers.contains { $0.package == package } && !storeApps.contains { $0.package == package }
            _ = try await session.installApp(package: package, appType: isScreensaver ? BarAppStore.screensaversType : BarAppStore.appsType)
            say("Bar: installing \(name)…")
            let store = (storeApps + storeScreensavers).first { $0.package == package }
            let want = store?.versionCode ?? 0, before = appStatus[package]?.versionCode ?? 0
            for _ in 0..<20 {
                try await Task.sleep(nanoseconds: 3_000_000_000)
                if let st = try? await session.appStatus(package: package) {
                    appStatus[package] = st
                    if st.installed, st.versionCode >= want { break }
                }
            }
            if let st = appStatus[package], st.installed, st.versionCode >= want {
                say("Bar: \(name) installed (\(st.versionName)).")
                if let list = await readBarApps(session) { barApps = list }
                return true
            }
            if let st = appStatus[package], let store, st.installed, st.versionCode == before, before > 0 {
                // The bar downloaded and installed the file, and it is the version that was already there: the
                // vendor's catalogue entry claims a newer version than the file it points to. Stop offering it.
                staleCatalogue[package] = want
                appStoreError = "\(name): the marketplace lists \(store.versionName), but the file it serves is still \(st.versionName), so the bar installed that again. There is nothing newer to get until the vendor fixes the entry."
            } else {
                appStoreError = "\(name) did not report as installed within a minute. The bar installs one app at a time and needs internet access for the download."
            }
        } catch { appStoreError = "Install failed: \(FriendlyError.text(error))" }
        return false
    }

    func uninstallApp(_ package: String, name: String) {
        guard let bar = selectedCoreBar, let session = session(for: bar), appBusy == nil else { return }
        appBusy = package
        Task {
            defer { self.appBusy = nil }
            do {
                let ok = try await session.uninstallApp(package: package)
                if let st = try? await session.appStatus(package: package) { self.appStatus[package] = st }
                if let list = await readBarApps(session) { self.barApps = list }
                say(ok ? "Bar: \(name) removed." : "Bar: could not remove \(name).")
                if ok { self.appStoreError = nil } else { self.appStoreError = "The bar refused to remove \(name)." }
            } catch { self.appStoreError = "Uninstall failed: \(FriendlyError.text(error))" }
        }
    }
}

// MARK: Turning firmware apps off (2026-11-06)

/// Firmware apps cannot be removed, but Android can turn them off (`pm disable-user`): they disappear from the bar
/// until they are turned on again, and nothing of them runs. The launcher, the module hub, the keyboard, Android's own
/// packages and Deckhand's apps are never offered, so the bar cannot be broken this way.
@MainActor
extension AppModel {
    private static let turnedOffNamesKey = "turnedOffAppNames"

    static func canTurnOff(_ package: String) -> Bool {
        let keep: Set<String> = ["com.ultrabar.launch", "com.ultrabar.hub", "com.ultrabar.inputmethod"]
        // Android's own packages stay off limits (Settings is the way to Developer options), except a few plain apps
        // that the bar ships with an icon and nothing depends on.
        let plainAndroidApps: Set<String> = ["com.android.soundrecorder", "com.android.wallpaper", "com.android.music", "com.android.gallery3d", "com.android.deskclock", "com.android.calendar", "com.android.email", "com.android.browser", "com.android.camera2"]
        if plainAndroidApps.contains(package) { return true }
        return !keep.contains(package) && !package.hasPrefix(BarPages.packagePrefix)
            && !package.hasPrefix("android") && !package.hasPrefix("com.android.") && !package.hasPrefix("com.google.")
            && package.range(of: #"^[A-Za-z0-9_.]+$"#, options: .regularExpression) != nil
    }

    /// Names for apps the launcher does not list (Android 10 has no shell command for an app's label). Read from the
    /// APKs on a CB01 bar, 2026-11-13; anything else gets a name made from its package.
    static let firmwareAppNames: [String: String] = [
        "com.android.soundrecorder": "Sound Recorder", "com.android.wallpaper": "Wallpapers",
        "com.softwinner.fireplayer": "Videos", "com.softwinner.update": "Local Update",
        "com.tcw.tcwaging": "TCWAging (factory burn-in test)", "ultrabar.tester": "UBX质检软件 (factory quality check)",
    ]
    static func firmwareAppName(_ package: String) -> String {
        if let n = firmwareAppNames[package] { return n }
        let last = package.split(separator: ".").last.map(String.init) ?? package
        return last.prefix(1).uppercased() + last.dropFirst()
    }

    /// The name an app had when it was turned off (the bar no longer lists it while it is off).
    func turnedOffName(_ package: String) -> String? {
        (UserDefaults.standard.dictionary(forKey: Self.turnedOffNamesKey) as? [String: String])?[package] ?? Self.firmwareAppNames[package]
    }

    /// Read which packages Android has turned off (`pm list packages -d`).
    func refreshTurnedOffApps() {
        guard let serial = selectedSerial, let adb = AdbBridge.find(), let ip = ipForSelected() else { return }
        Task {
            let bridge = AdbBridge(path: adb, ip: ip)
            guard await bridge.connect() else { return }
            let out = await bridge.shell("pm list packages -d")
            guard selectedSerial == serial else { return }
            turnedOffApps = Set(out.split(separator: "\n").compactMap { l in
                l.hasPrefix("package:") ? String(l.dropFirst(8)).trimmingCharacters(in: .whitespaces) : nil
            }.filter(Self.canTurnOff))
            // Every app with an icon in the bar's app list; the ones the launcher does not report are added by name.
            let launchable = await bridge.shell("cmd package query-activities --brief -a android.intent.action.MAIN -c android.intent.category.LAUNCHER")
            guard selectedSerial == serial else { return }
            let listed = Set(barApps.map(\.packageName))
            var unlisted: [String: String] = [:]
            for l in launchable.split(whereSeparator: \.isNewline) {
                let t = l.trimmingCharacters(in: .whitespaces)
                guard let slash = t.firstIndex(of: "/") else { continue }
                let p = String(t[..<slash])
                if !listed.contains(p), Self.canTurnOff(p) { unlisted[p] = Self.firmwareAppName(p) }
            }
            unlistedBarApps = unlisted
        }
    }

    func setAppTurnedOn(_ package: String, name: String, _ on: Bool) {
        guard Self.canTurnOff(package), appBusy == nil, let adb = AdbBridge.find(), let ip = ipForSelected() else { return }
        appBusy = package
        Task {
            defer { appBusy = nil }
            let bridge = AdbBridge(path: adb, ip: ip)
            guard await bridge.connect() else { say("The bar does not accept the debug bridge. See Settings → Debug Bridge."); return }
            let out = await bridge.shell(on ? "pm enable \(package)" : "pm disable-user --user 0 \(package)")
            var names = (UserDefaults.standard.dictionary(forKey: Self.turnedOffNamesKey) as? [String: String]) ?? [:]
            if on { names[package] = nil } else { names[package] = name }
            UserDefaults.standard.set(names, forKey: Self.turnedOffNamesKey)
            if out.contains(on ? "enabled" : "disabled") {
                if on { turnedOffApps.remove(package) } else { turnedOffApps.insert(package) }
                say(on ? "\(name) is turned on again." : "\(name) is turned off on the bar.")
            } else {
                say("The bar did not \(on ? "turn on" : "turn off") \(name): \(out.trimmingCharacters(in: .whitespacesAndNewlines))")
            }
            if let session = selectedCoreBar.flatMap(session(for:)), let list = await readBarApps(session) { barApps = list }
            refreshTurnedOffApps()
        }
    }
}
