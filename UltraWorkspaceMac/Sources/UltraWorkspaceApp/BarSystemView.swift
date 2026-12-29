import SwiftUI
import UltraBarKit

/// Bar System: tasks on the bar's Android system that you run and watch — its software, its home screen and the
/// launcher's pages, keeping its screen on, restarting its launcher. They were sections of the old Settings page; they are not preferences of the
/// Mac app. All of them go through the debug bridge (Settings → Debug Bridge).
struct BarSystemView: View {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var settings: AppSettings
    @State private var confirmSoftwareUpdate = false
    @State private var confirmLauncher = false

    private var adbOK: Bool { model.adbStatus.wifi == true && !model.adbStatus.unauthorized }

    var body: some View {
        Form {
            if !adbOK {
                Section {
                    HStack {
                        StatusLabel(model.adbStatus.checkedAt == nil ? "Checking the debug bridge…" : "These tasks need the debug bridge.", model.adbStatus.checkedAt == nil ? .info : .attention)
                        Spacer()
                        Button("Debug Bridge Settings…") { SettingsWindow.open(.debugBridge) }
                    }
                }
            }
            software
            home
            vivoCubeHelper
            screen
            launcher
        }
        .formStyle(.grouped)
        .navigationSubtitle("Software, home screen, helper apps and display")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button { refresh() } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                    .keyboardShortcut("r", modifiers: .command)
                    .disabled(model.barSoftwareBusy != nil || model.barHomeBusy != nil || model.vivoCubeHelperBusy != nil)
                    .help("Refresh bar software, home screen, launcher pages and VivoCube Helper (⌘R)")
            }
        }
        .onAppear {
            if model.adbStatus.checkedAt == nil { model.checkAdb() }
            if model.corebarPages.isEmpty { model.refreshPages() }   // as the CoreBar page does
            if adbOK { model.checkVivoCubeHelper() }
        }
        .onChange(of: adbOK) { connected in
            if connected { model.checkVivoCubeHelper() }
        }
        .onChange(of: model.selectedSerial) { serial in
            if serial != nil { model.checkVivoCubeHelper() }
        }
        .alert("Restart the bar's launcher?", isPresented: $confirmLauncher) {
            Button("Restart", role: .destructive) { Task { await model.restartBarLauncher(reason: "requested in Bar System") } }
            Button("Cancel", role: .cancel) {}
        } message: { Text("The bar's screen reloads for a few seconds; the cube and the other modules stay as they are.") }
    }

    private func refresh() {
        model.checkAdb()
        model.checkBarSoftware()
        model.refreshPages()
        if adbOK { model.checkBarHome() }
        if model.selectedSerial != nil { model.checkVivoCubeHelper() }
    }

    // MARK: Software

    private var software: some View {
        let sw = model.barSoftware
        return Section {
            SoftwareRow(title: "Launcher", installed: sw.launcher, latest: sw.release?.launcher, update: sw.launcherUpdate != nil)
            SoftwareRow(title: "Bridge", installed: sw.bridge, latest: sw.release?.bridge, update: sw.bridgeUpdate != nil)
            if let r = sw.release {
                LabeledContent("Latest release") {
                    HStack(spacing: 6) {
                        Text(r.tag + (r.published.map { " · " + $0.formatted(date: .abbreviated, time: .omitted) } ?? "")).foregroundStyle(.secondary)
                        Link("GitHub", destination: VendorRelease.pageURL)
                    }
                }
            }
            if let m = sw.message { StatusLabel(m, .attention) }
            HStack {
                Button(sw.updates.isEmpty ? "Update Bar Software…" : "Update Bar Software (\(sw.updates.count))…") { confirmSoftwareUpdate = true }
                    .primaryInline(!sw.updates.isEmpty)
                    .disabled(sw.updates.isEmpty || !adbOK || model.barSoftwareBusy != nil)
                    .help(sw.updates.isEmpty ? "Nothing newer than what the bar has" : "Install " + sw.updates.map(\.name).joined(separator: " and ") + " on the bar")
                if let b = model.barSoftwareBusy { BusyLabel(b) }
            }
            .confirmationDialog("Update the bar's software?", isPresented: $confirmSoftwareUpdate, titleVisibility: .visible) {
                Button("Install " + sw.updates.map(\.name).joined(separator: " and ")) { model.updateBarSoftware() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Deckhand downloads \(sw.updates.map { "\($0.name) (\($0.size / 1_000_000) MB)" }.joined(separator: " and ")) from Sanytron's GitHub release, checks the package and installs it. A new launcher restarts the bar's screen for a few seconds; keep the bar powered. Your pages and pairing stay.")
            }
        } header: {
            Text("Bar software")
        } footer: {
            Footnote("The launcher and bridge as published by Sanytron. The vendor's desktop app is not needed.")
        }
    }

    // MARK: Home screen and pages

    /// What the bar's screen starts in (Deckhand Home or the bar's own launcher) and the launcher's pages (Standard
    /// Mode, Deckhand, any made in the official app), in one section. The pages were a section of the CoreBar page
    /// until 2026-11-15; that page keeps only its card list, preview and Publish.
    private var home: some View {
        let h = model.barHome
        let needsInstall = h.installed == nil || h.updateAvailable
        return Section {
            LabeledContent("Home screen now") {
                Text(h.deckhandIsHome ? "Deckhand Home" : h.vendorIsHome ? "The bar's own launcher" : h.current == nil ? "Not read yet" : "Another app").foregroundStyle(.secondary)
                    .help(h.current ?? "")
            }
            LabeledContent("Deckhand Home") {
                if let i = h.installed { Text("\(i.name)" + (h.updateAvailable ? " · \(AppModel.homeVersion) available" : "")).foregroundStyle(.secondary) }
                else { Text(h.checkedAt != nil ? "Not installed" : "Not read yet").foregroundStyle(.secondary) }
            }
            if let m = h.message { StatusLabel(m, .attention) }
            HStack {
                Button(h.installed == nil ? "Install Deckhand Home" : h.updateAvailable ? "Update to \(AppModel.homeVersion)" : "Reinstall") { model.installBarHome() }
                    .primaryInline(needsInstall)
                    .disabled(model.barHomeBusy != nil || !adbOK)
                if h.deckhandIsHome {
                    Button("Use the Bar's Own Home") { model.setBarHome(deckhand: false) }
                        .disabled(model.barHomeBusy != nil || !adbOK)
                } else {
                    Button("Use Deckhand Home") { model.setBarHome(deckhand: true) }
                        .disabled(model.barHomeBusy != nil || !adbOK || h.installed == nil)
                }
                if let b = model.barHomeBusy { BusyLabel(b) }
            }
            if model.corebarPages.isEmpty {
                LabeledContent("Launcher pages") { Text(model.link.isConnected ? "Not read yet" : "Connect to the bar to read them").foregroundStyle(.secondary) }
            }
            ForEach(model.corebarPages, id: \.id) { p in
                LabeledContent {
                    if model.currentPageId == p.id {
                        Text("Showing").foregroundStyle(.secondary)
                    } else {
                        Button("Show") { model.switchPage(id: p.id) }
                            .help("Switch the bar's launcher to the \(p.name) page").accessibilityLabel("Show the \(p.name) page")
                    }
                } label: {
                    Text(p.name)
                    Text([AppModel.defaultPageId, AppModel.deckhandPageId].contains(p.id) ? "Page of the bar's own launcher" : "Made in the official app")
                }
            }
        } header: {
            Text("Home screen and pages")
        } footer: {
            Footnote("Deckhand Home shows the clock and one tile per app; the bar's own launcher keeps running, one tap away, with its pages. Publish on the CoreBar page rewrites those pages: after a Deploy from the official app, publish again. Refresh (⌘R) reads all of this off the bar.")
        }
    }

    private var vivoCubeHelper: some View {
        let helper = model.vivoCubeHelper
        let busy = model.vivoCubeHelperBusy != nil
        let installAvailable = model.selectedCoreBar != nil && adbOK && !busy
        let bundled = AppModel.bundledAPK(AppModel.vivoCubeHelperAPK) != nil
        let newerVersionInstalled = (helper.installed?.code ?? 0) > AppModel.vivoCubeHelperVersionCode
        let cubeListedInDeckhand = model.modules.contains(where: \.isVivoCube)
        let installLabel = helper.installed == nil ? "Install VivoCube Helper"
            : helper.updateAvailable ? "Update to \(AppModel.vivoCubeHelperVersion)" : "Reinstall"
        return Section {
            LabeledContent("Installed version") {
                HStack(spacing: 8) {
                    Text(helper.installed?.name ?? (helper.checkedAt != nil ? "Not installed" : "Not read yet"))
                        .foregroundStyle(.secondary)
                    if helper.updateAvailable { Tag("Update \(AppModel.vivoCubeHelperVersion)", .update) }
                }
            }
            LabeledContent("VivoCube in Deckhand’s module list") {
                if cubeListedInDeckhand {
                    StatusLabel("Listed", .ok)
                } else {
                    Text(model.modules.isEmpty ? "No module records" : "No VivoCube listed").foregroundStyle(.secondary)
                }
            }
            if helper.installed != nil {
                LabeledContent("Launcher link") {
                    if let runtime = helper.runtime {
                        StatusLabel(runtime.launcherConnected ? "Connected" : "Disconnected",
                                    runtime.launcherConnected ? .ok : .attention)
                    } else {
                        Text("Not read yet").foregroundStyle(.secondary)
                    }
                }
                LabeledContent("VivoCube in launcher") {
                    if let detected = helper.runtime?.vivoCubeDetected {
                        StatusLabel(detected ? "Reported online" : "No online VivoCube reported", detected ? .ok : .info)
                    } else {
                        Text("Waiting for report").foregroundStyle(.secondary)
                    }
                }
                if let configured = helper.runtime?.homeAssistantConfigured {
                    LabeledContent("Home Assistant", value: configured ? "Configured" : "Needs setup")
                }
                if let reachable = helper.runtime?.configuredCubeReachable {
                    LabeledContent("Configured cube") {
                        StatusLabel(reachable ? "Reachable from helper" : "Helper could not reach it",
                                    reachable ? .ok : .attention)
                    }
                }
            }
            HStack {
                if !newerVersionInstalled {
                    Button(installLabel) { model.installVivoCubeHelper() }
                        .primaryInline(helper.installed == nil || helper.updateAvailable)
                        .disabled(!installAvailable || !bundled)
                }
                if helper.installed != nil, helper.runtime?.launcherConnected != true {
                    Button("Start Helper") { model.startVivoCubeHelper() }
                        .disabled(!installAvailable)
                }
                Button("Refresh") { model.checkVivoCubeHelper() }
                    .disabled(model.selectedCoreBar == nil || busy)
                    .accessibilityLabel("Refresh VivoCube Helper status")
                if let label = model.vivoCubeHelperBusy { BusyLabel(label) }
            }
            if let message = helper.message { StatusLabel(message, .attention) }
            else if !bundled { StatusLabel("The VivoCube Helper APK is missing from this Deckhand build.", .info) }
        } header: {
            Text("VivoCube Helper")
        } footer: {
            Footnote("Runs the card’s Home Assistant connection on the CoreBar, including while Deckhand is closed.")
        }
    }

    // MARK: Screen

    private var screen: some View {
        Section {
            Toggle("Keep the screen on while someone is at the desk", isOn: $settings.presenceWake)
                .onChange(of: settings.presenceWake) { on in on ? model.startPresence(settings: settings) : model.stopPresence(settings: settings) }
            Stepper(value: $settings.presenceSleepMinutes, in: 1...120) {
                LabeledContent("Turn off after nobody for", value: "\(settings.presenceSleepMinutes) min")
            }
            .disabled(!settings.presenceWake)
            LabeledContent("Status") {
                VStack(alignment: .trailing, spacing: 2) {
                    Text(model.presenceStatus).multilineTextAlignment(.trailing)
                    if let on = model.barScreenOn { Text("Bar screen: \(on ? "on" : "off")").foregroundStyle(.secondary) }
                    // lastPresenceAt is not published (it changes with every presence line): read it every 5 s.
                    TimelineView(.periodic(from: .now, by: 5)) { _ in
                        if let t = model.lastPresenceAt { Text("Last movement \(Self.ago(t))").foregroundStyle(.secondary) }
                    }
                }.font(.callout)
            }
        } header: {
            Text("Screen")
        } footer: {
            Footnote("Uses the SenseCube's presence sensor. Without it, the bar's own screen timeout decides.")
        }
    }

    // MARK: Launcher

    private var launcher: some View {
        Section {
            Button("Restart Bar Launcher…") { confirmLauncher = true }.disabled(!adbOK)
        } header: {
            Text("Launcher")
        } footer: {
            Footnote("Fixes uploads to the cube that fail after about 100 sends, a leak in the bar's firmware. Deckhand also does this by itself when it can.")
        }
    }

    /// "42 s ago", "3 min ago".
    private static func ago(_ t: Date) -> String {
        let s = Int(Date().timeIntervalSince(t))
        return s < 120 ? "\(s) s ago" : "\(s / 60) min ago"
    }
}

/// One row of Bar software: what is on the bar, and whether the vendor's release is newer.
private struct SoftwareRow: View {
    let title: String, installed: (name: String, code: Int)?, latest: VendorRelease.Asset?, update: Bool
    var body: some View {
        LabeledContent(title) {
            HStack(spacing: 8) {
                Text(verbatim: installed.map { "\($0.name) (\(String($0.code)))" } ?? "Not read yet").foregroundStyle(.secondary)
                if let latest {
                    if update { Tag("Update \(latest.versionName)", .update) }
                    else if installed != nil { Tag("Up to date", .ok) }
                }
            }
        }
    }
}
