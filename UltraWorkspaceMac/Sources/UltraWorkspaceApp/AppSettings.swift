import Foundation
import CoreLocation
import Security
import UltraBarKit

/// App-wide preferences, persisted to Application Support. These feed the
/// weather feature (location + units) and the per-device widget rotations.
@MainActor
final class AppSettings: ObservableObject {
    enum LocationMode: String, Codable, CaseIterable { case auto, manual }
    enum Units: String, Codable, CaseIterable { case metric, imperial }

    @Published var locationMode: LocationMode = .auto { didSet { save() } }
    @Published var manualCity: String = "" { didSet { save() } }
    @Published var manualLat: String = "" { didSet { save() } }
    @Published var manualLon: String = "" { didSet { save() } }
    @Published var units: Units = .metric { didSet { save() } }
    @Published var clock24h: Bool = true { didSet { save() } }

    // VivoCube cards + switching interval.
    @Published var vivoThemes: [String] = [Theme.weather.rawValue] { didSet { save() } }
    @Published var vivoSeconds: Int = 30 { didSet { save() } }
    /// Device-native cards on the Deckhand page (CoreBar renders these itself).
    @Published var coreCards: [String] = AppSettings.defaultCoreCards { didSet { save() } }
    /// Whether the Deckhand page has been published (enables the daily cover refresh).
    @Published var deckhandPagePublished: Bool = false { didSet { save() } }
    /// AccuWeather API key for the CoreBar's OWN weather card (stored on the device via 1010). Kept in the secret store
    /// (Keychain, `api:accuweather`), not in settings.json; only if that write fails does it stay in the file.
    @Published var accuWeatherKey: String = "" {
        didSet {
            guard accuWeatherKey != oldValue else { return }
            let failed = Store.shared.setSecret(accuWeatherKey.trimmingCharacters(in: .whitespacesAndNewlines), for: .api("accuweather")) != errSecSuccess
            if failed || accuKeyInFile { accuKeyInFile = failed; save() }
        }
    }
    /// True while the key could not be put in the secret store and is therefore still written to settings.json.
    private var accuKeyInFile = false
    /// VivoCube rotation was running when the app last quit → resume at launch.
    @Published var vivoRotationOn: Bool = false { didSet { save() } }
    /// Layers in the last VivoCube package that the module accepted (for "next" stepping).
    @Published var vivoLayerCount: Int = 1 { didSet { save() } }
    /// How the cube moves between its cards.
    enum SwitchMode: String, Codable, CaseIterable { case stay, timed, button }
    @Published var vivoSwitchMode: SwitchMode = .timed { didSet { save() } }
    /// Image file for the "Picture" card (copied into Application Support).
    @Published var vivoPicturePath: String = "" { didSet { save() } }
    @Published var homeAssistantConnection = HomeAssistantConnectionSettings() { didSet { save() } }
    private var legacyHomeAssistantSettings: LegacyHomeAssistantSettings?
    @Published var homeAssistantCard = HomeAssistantCardConfiguration() { didSet { save() } }
    @Published private(set) var homeAssistantEntities: [HomeAssistantEntitySelection] = []
    @Published private(set) var homeAssistantToken = ""

    var homeAssistantCardEntity: HomeAssistantEntitySelection? {
        homeAssistantEntities.first { $0.id == homeAssistantCard.entityID }
    }

    var homeAssistantCardReady: Bool {
        guard homeAssistantCardEntity != nil else { return false }
        return homeAssistantCard.iconMode != .custom || (
            HomeAssistantCardAssets.hasImage(named: homeAssistantCard.onImage) &&
            HomeAssistantCardAssets.hasImage(named: homeAssistantCard.offImage)
        )
    }

    func addHomeAssistantEntities(_ selections: [HomeAssistantEntitySelection]) {
        let entities = Self.uniqueHomeAssistantEntities(homeAssistantEntities + selections)
        guard entities.count <= HomeAssistantEntitySelection.maximumConfiguredCount, entities != homeAssistantEntities else { return }
        homeAssistantEntities = entities
        save()
    }

    func removeHomeAssistantEntity(id: String) {
        guard let index = homeAssistantEntities.firstIndex(where: { $0.id == id }) else { return }
        homeAssistantEntities.remove(at: index)
        if homeAssistantCard.entityID == id {
            var card = homeAssistantCard
            card.entityID = ""
            homeAssistantCard = card
        } else {
            save()
        }
    }

    private static func uniqueHomeAssistantEntities(_ selections: [HomeAssistantEntitySelection]) -> [HomeAssistantEntitySelection] {
        var entities: [HomeAssistantEntitySelection] = []
        for selection in selections where HomeAssistantEntitySelection.supports(id: selection.id) {
            let name = selection.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let entity = HomeAssistantEntitySelection(id: selection.id, name: name == selection.id ? "" : name)
            if let index = entities.firstIndex(where: { $0.id == entity.id }) {
                if entities[index].name.isEmpty && !entity.name.isEmpty { entities[index] = entity }
            } else {
                entities.append(entity)
            }
        }
        return entities
    }

    func saveHomeAssistantToken(_ value: String) -> Bool {
        let account = SecretAccount.api("home-assistant-cube")
        guard Store.shared.setSecret(value.isEmpty ? nil : value, for: account) == errSecSuccess else { return false }
        homeAssistantToken = value
        return true
    }

    // MARK: Card preferences (2026-11-03)
    enum DateStyle: String, Codable, CaseIterable { case long, short, numeric }
    @Published var dateStyle: DateStyle = .long { didSet { save() } }
    @Published var dateShowWeekday: Bool = true { didSet { save() } }
    @Published var dateShowYear: Bool = true { didSet { save() } }
    /// CoinGecko coin ids for the five crypto cards (empty slot = card shows "choose a coin").
    @Published var cryptoCoins: [String] = ["ethereum", "ripple", "", "", ""] { didSet { save() } }
    @Published var cryptoCurrency: String = "eur" { didSet { save() } }
    /// Calendar identifiers to show; empty = all calendars.
    @Published var calendarIDs: [String] = [] { didSet { save() } }
    enum ClaudePlan: String, Codable, CaseIterable { case pro, max5, max20, api
        var title: String { switch self { case .pro: return "Pro"; case .max5: return "Max 5×"; case .max20: return "Max 20×"; case .api: return "API / Console" } }
    }
    @Published var claudePlan: ClaudePlan = .max5 { didSet { save() } }
    /// Your own daily token budget (for the % on the card); 0 = no percentage.
    @Published var claudeDailyBudget: Int = 0 { didSet { save() } }
    @Published var claudeNotifyWaiting: Bool = true { didSet { save() } }
    /// Presence-aware bar screen over ADB: on while the SenseCube sees someone, off after `presenceSleepMinutes`.
    @Published var presenceWake: Bool = false { didSet { save() } }
    @Published var presenceSleepMinutes: Int = 10 { didSet { save() } }
    /// Bar hardening: only this Mac may open TCP connections to the bar (AppModel+Hardening).
    @Published var barFirewall: Bool = false { didSet { save() } }
    // Bar apps (2026-11-04): Flights radius, Headlines source. The Linear key lives in the secret store (Keychain).
    @Published var flightsRadiusKm: Int = 3 { didSet { save() } }
    @Published var newsSource: String = "cnn" { didSet { save() } }
    /// Earth bar app: the smallest earthquake it shows, 2.5 or 4.5 (the two USGS day feeds).
    @Published var earthMinMag: Double = 2.5 { didSet { save() } }
    /// Earth bar app: "home" keeps your location in the middle of the globe, "turn" lets it turn.
    @Published var earthCenter: String = "home" { didSet { save() } }
    /// SEO bar app: the site it watches (Apps → SEO).
    @Published var seoURL: String = "" { didSet { save() } }
    /// Portfolio bar app: the currency it values the Kraken account in, and the smallest holding it lists.
    @Published var portfolioCurrency: String = "EUR" { didSet { save() } }
    @Published var portfolioMinValue: Double = 10 { didSet { save() } }
    /// Cloud Status bar app: the services it shows, in order (ids from `CloudStatus.known`, at most twelve).
    @Published var statusServices: [String] = CloudStatus.defaults { didSet { save() } }
    /// GitHub Actions bar app: how many days of runs it shows, and whether forks count.
    @Published var actionsDays: Int = 7 { didSet { save() } }
    @Published var actionsForks: Bool = false { didSet { save() } }
    /// Jira Board bar app: the Atlassian site (host only), the board's id (0 = none chosen) and whether only the user's cards show.
    @Published var jiraSite: String = "" { didSet { save() } }
    @Published var jiraBoard: Int = 0 { didSet { save() } }
    @Published var jiraOnlyMine: Bool = false { didSet { save() } }
    /// Books bar app: hide the amounts on the bar until it is tapped.
    @Published var booksHide: Bool = false { didSet { save() } }
    /// Traffic bar app: the minutes of traffic it adds up (1, 10 or 60).
    @Published var trafficWindow: Int = 10 { didSet { save() } }
    /// Connection bar app: the ASUS router's address (empty: the default gateway) and whether to use its HTTPS port.
    @Published var routerAddress: String = "" { didSet { save() } }
    @Published var routerHTTPS: Bool = false { didSet { save() } }
    /// Chess bar app: the Chess.com username (as typed; ChessFeed cleans it) and whether the puzzle of the day is shown.
    @Published var chessUser: String = "" { didSet { save() } }
    @Published var chessPuzzle: Bool = true { didSet { save() } }
    /// Teams bar app: the speed-dial contacts (at most eight), the calendars its meetings come from (empty: all), and
    /// whether meetings without a join link show too.
    @Published var teamsContacts: [TeamsContact] = [] { didSet { save() } }
    @Published var teamsCalendars: [String] = [] { didSet { save() } }
    @Published var teamsAllMeetings: Bool = true { didSet { save() } }
    /// Walk bar app: the dog's name, hours between walks, a walk's usual length in minutes, the active hours (no
    /// reminders outside them), whether the rain is shown, and the calendars that say when the user is busy (empty: all).
    @Published var walkDog: String = "" { didSet { save() } }
    @Published var walkHours: Double = 4 { didSet { save() } }
    @Published var walkMinutes: Int = 30 { didSet { save() } }
    @Published var walkFrom: Int = 7 { didSet { save() } }
    @Published var walkTo: Int = 22 { didSet { save() } }
    @Published var walkWeather: Bool = true { didSet { save() } }
    @Published var walkCalendars: [String] = [] { didSet { save() } }
    /// CoreBar → Cycle through apps: Deckhand opens the next bar app every `barCycleMinutes` (AppModel+Cycle).
    @Published var barCycle: Bool = false { didSet { save() } }
    @Published var barCycleMinutes: Int = 3 { didSet { save() } }
    /// The bar apps (page ids) in the cycle; empty = every Deckhand app on the bar.
    @Published var barCyclePages: [String] = [] { didSet { save() } }
    /// Apps → Screensaver: the pages Deckhand Screensaver shows (empty = `AppModel.screensaverDefaultPages`) and the
    /// seconds each stays.
    @Published var screensaverPages: [String] = [] { didSet { save() } }
    @Published var screensaverSeconds: Int = 60 { didSet { save() } }
    /// Audiobooks: draw the book's cover as the app's card on the CoreBar page (each new picture is an upload to the bar).
    @Published var audiobooksCover: Bool = false { didSet { save() } }
    static let defaultCoreCards = ["TIME", "WORLD_TIME", "CPU", "MEMORY"]
    /// The 1424-px strip shows this many single cards without scrolling (the clock card takes two slots) — counted on the bar 2026-11-04.
    static let coreCardsThatFit = 5
    struct CoreCard: Identifiable {
        let id: String; let title: String; let needsMac: Bool; let icon: String; let note: String
        /// The bar's own icon for an app card (from its app list); nil for Deckhand's fixed cards.
        var imageURL: URL? = nil
    }
    static let allCoreCards: [CoreCard] = [
        CoreCard(id: "TIME", title: "Clock", needsMac: false, icon: "clock", note: "The bar's clock card with Deckhand's picture (weather & date, free, updated hourly while Deckhand runs)."),
        CoreCard(id: "WEATHER", title: "Weather (bar's own)", needsMac: false, icon: "cloud.sun", note: "Drawn by the bar from AccuWeather — needs a key (14-day trial, paid afterwards)."),
        CoreCard(id: "WORLD_TIME", title: "World clock", needsMac: false, icon: "globe", note: "The bar's own world-clock card, set to this Mac's time zone."),
        CoreCard(id: "SENSE_TEMP", title: "Temperature", needsMac: false, icon: "thermometer.medium", note: "From the SenseCube."),
        CoreCard(id: "SENSE_HUM", title: "Humidity", needsMac: false, icon: "humidity", note: "From the SenseCube."),
        CoreCard(id: "SENSE_LUX", title: "Light", needsMac: false, icon: "sun.max", note: "From the SenseCube (illuminance in lux)."),
        CoreCard(id: "SENSE_PRESENCE", title: "Presence", needsMac: false, icon: "person.wave.2", note: "From the SenseCube's radar — only the bar can show it; the Mac cannot read it."),
        CoreCard(id: "SENSE_SOUND", title: "Sound level", needsMac: false, icon: "waveform", note: "From the SenseCube's microphone (dB) — only the bar can show it; the Mac cannot read it."),
        CoreCard(id: "CPU", title: "Mac CPU", needsMac: true, icon: "cpu", note: ""),
        CoreCard(id: "MEMORY", title: "Mac memory", needsMac: true, icon: "memorychip", note: ""),
        CoreCard(id: "STORAGE", title: "Mac storage", needsMac: true, icon: "internaldrive", note: ""),
        CoreCard(id: "NETWORK", title: "Mac network", needsMac: true, icon: "network", note: ""),
        CoreCard(id: "NEXT_LAYER", title: "Button: next cube card", needsMac: true, icon: "forward.end", note: "Tapping it on the bar tells Deckhand to show the cube's next card."),
        CoreCard(id: "MUSIC", title: "Button: play / pause", needsMac: true, icon: "playpause", note: "Controls Music on this Mac."),
    ]
    static func coreCard(_ id: String) -> CoreCard? { allCoreCards.first { $0.id == id } }

    private let url: URL

    private struct Persisted: Codable {
        var locationMode: LocationMode = .auto
        var manualCity = ""
        var manualLat = ""
        var manualLon = ""
        var units: Units = .metric
        var clock24h = true
        // Legacy single list (pre per-device). Migrated into vivoThemes on load.
        var enabledThemes: [String]? = nil
        var rotateSeconds: Int? = nil
        var vivoThemes: [String]? = nil
        var vivoSeconds: Int? = nil
        // Retired (CoreBar-screen rotation, 2026-11-03); kept so old settings.json still decodes.
        var coreThemes: [String]? = nil
        var coreSeconds: Int? = nil
        var coreCards: [String]? = nil
        var deckhandPagePublished: Bool? = nil
        var accuWeatherKey: String? = nil
        var vivoRotationOn: Bool? = nil
        var vivoLayerCount: Int? = nil
        var vivoSwitchMode: SwitchMode? = nil
        var vivoPicturePath: String? = nil
        var homeAssistantConnection: HomeAssistantConnectionSettings? = nil
        var homeAssistantCard: LegacyHomeAssistantSettings? = nil
        var homeAssistantCubeCard: HomeAssistantCardConfiguration? = nil
        var homeAssistantDashboardEntity: HomeAssistantEntitySelection? = nil
        var homeAssistantEntities: [HomeAssistantEntitySelection]? = nil
        // Retired cube cards (world clock / clock, 2026-11-03); kept so old settings.json still decodes.
        var worldClockZones: [String]? = nil
        var clockStyle: String? = nil
        var clockSeconds: Bool? = nil
        var dateStyle: DateStyle? = nil
        var dateShowWeekday: Bool? = nil
        var dateShowYear: Bool? = nil
        var cryptoCoins: [String]? = nil
        var cryptoCurrency: String? = nil
        var calendarIDs: [String]? = nil
        var claudePlan: ClaudePlan? = nil
        var claudeDailyBudget: Int? = nil
        var claudeNotifyWaiting: Bool? = nil
        var presenceWake: Bool? = nil
        var presenceSleepMinutes: Int? = nil
        var barFirewall: Bool? = nil
        var flightsRadiusKm: Int? = nil
        var newsSource: String? = nil
        var earthMinMag: Double? = nil
        var earthCenter: String? = nil
        var seoURL: String? = nil
        var portfolioCurrency: String? = nil
        var portfolioMinValue: Double? = nil
        var statusServices: [String]? = nil
        var actionsDays: Int? = nil
        var actionsForks: Bool? = nil
        var jiraSite: String? = nil
        var jiraBoard: Int? = nil
        var jiraOnlyMine: Bool? = nil
        var booksHide: Bool? = nil
        var trafficWindow: Int? = nil
        var routerAddress: String? = nil
        var routerHTTPS: Bool? = nil
        var chessUser: String? = nil
        var chessPuzzle: Bool? = nil
        var teamsContacts: [TeamsContact]? = nil
        var teamsCalendars: [String]? = nil
        var teamsAllMeetings: Bool? = nil
        var walkDog: String? = nil
        var walkHours: Double? = nil
        var walkMinutes: Int? = nil
        var walkFrom: Int? = nil
        var walkTo: Int? = nil
        var walkWeather: Bool? = nil
        var walkCalendars: [String]? = nil
        var barCycle: Bool? = nil
        var barCycleMinutes: Int? = nil
        var barCyclePages: [String]? = nil
        var screensaverPages: [String]? = nil
        var screensaverSeconds: Int? = nil
        var audiobooksCover: Bool? = nil
    }

    // MARK: VivoCube cards (ordered, max 6)

    var vivoCards: [Theme] { vivoThemes.compactMap { Theme(rawValue: $0) }.filter { !$0.isHiddenCryptoSlot && !$0.isLiveFeed } }
    /// Coins configured for the Crypto card (non-empty slots, in order).
    var cryptoCoinsConfigured: [String] { cryptoCoins.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty } }
    /// The cards actually sent to the cube: the list with "Crypto" expanded to one card per coin (max 6 in total).
    var cubePackageCards: [Theme] {
        var out: [Theme] = []
        let slots: [Theme] = [.crypto, .crypto2, .crypto3, .crypto4, .crypto5]
        for t in vivoCards {
            if t == .crypto { out += slots.prefix(max(1, cryptoCoinsConfigured.count)) } else { out.append(t) }
        }
        return Array(out.prefix(AppModel.maxVivoLayers))
    }
    var vivoSlotsLeft: Int { max(0, AppModel.maxVivoLayers - cubePackageCards.count) }
    /// Human title for a package card ("Crypto: ETH / EUR" for coin slots).
    func cardTitle(_ t: Theme) -> String {
        if let slot = t.cryptoSlot {
            let coins = cryptoCoinsConfigured
            return slot < coins.count ? "Crypto: \(CryptoStats.symbol(for: coins[slot])) / \(cryptoCurrency.uppercased())" : "Crypto"
        }
        return t.title
    }
    func addVivoCard(_ t: Theme) {
        guard !vivoThemes.contains(t.rawValue), vivoSlotsLeft > 0 else { return }
        vivoThemes.append(t.rawValue)
    }
    func removeVivoCard(_ t: Theme) { vivoThemes.removeAll { $0 == t.rawValue } }
    func moveVivoCards(from: IndexSet, to: Int) { var v = vivoThemes; v.move(fromOffsets: from, toOffset: to); vivoThemes = v }

    /// Move a ticked card left/right in the on-screen order.
    func moveCoreCard(_ id: String, by delta: Int) {
        guard let i = coreCards.firstIndex(of: id) else { return }
        let j = i + delta
        guard j >= 0, j < coreCards.count else { return }
        var c = coreCards; c.swapAt(i, j); coreCards = c
    }

    init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("UltraWorkspaceMac", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        url = base.appendingPathComponent("settings.json")
        // First touch of the store: at launch it moves old plain-file secrets (this file's accuWeatherKey too).
        let storedKey = Store.shared.secret(.api("accuweather"))
        var loaded: Persisted?
        if let data = try? Data(contentsOf: url) {
            do { loaded = try JSONDecoder().decode(Persisted.self, from: data) }
            // A settings file that no longer decodes would be silently replaced by defaults on the next save:
            // at least say so in the log.
            catch { NSLog("Deckhand: settings.json could not be read, using defaults: \(error)") }
        }
        if let p = loaded {
            locationMode = p.locationMode
            manualCity = p.manualCity
            manualLat = p.manualLat
            manualLon = p.manualLon
            units = p.units
            clock24h = p.clock24h
            // Prefer the new per-device fields; fall back to the legacy single list.
            vivoThemes = p.vivoThemes ?? p.enabledThemes ?? [Theme.weather.rawValue]
            vivoSeconds = p.vivoSeconds ?? p.rotateSeconds ?? 30
            coreCards = p.coreCards ?? AppSettings.defaultCoreCards
            deckhandPagePublished = p.deckhandPagePublished ?? false
            if let k = p.accuWeatherKey, !k.isEmpty, storedKey == nil { accuWeatherKey = k; accuKeyInFile = true }   // not moved yet
            vivoRotationOn = p.vivoRotationOn ?? false
            vivoLayerCount = p.vivoLayerCount ?? 1
            vivoSwitchMode = p.vivoSwitchMode ?? .timed
            vivoPicturePath = p.vivoPicturePath ?? ""
            if let legacy = p.homeAssistantCard {
                homeAssistantConnection = p.homeAssistantConnection ?? HomeAssistantConnectionSettings(legacy: legacy)
                var cardOnly = legacy
                cardOnly.baseURL = nil
                cardOnly.externalURL = nil
                cardOnly.internalURL = nil
                cardOnly.allowLocalHTTP = nil
                legacyHomeAssistantSettings = cardOnly
            } else if let connection = p.homeAssistantConnection {
                homeAssistantConnection = connection
            }
            let legacyEntities = [
                HomeAssistantEntitySelection(id: p.homeAssistantCard?.entityID ?? "", name: p.homeAssistantCard?.entityName ?? ""),
                p.homeAssistantDashboardEntity ?? HomeAssistantEntitySelection(),
            ]
            homeAssistantEntities = Self.uniqueHomeAssistantEntities(p.homeAssistantEntities ?? legacyEntities)
            if let card = p.homeAssistantCubeCard {
                homeAssistantCard = card
            } else if let legacyHomeAssistantSettings {
                homeAssistantCard = HomeAssistantCardConfiguration(legacy: legacyHomeAssistantSettings)
            }
            legacyHomeAssistantSettings = nil
            dateStyle = p.dateStyle ?? .long
            dateShowWeekday = p.dateShowWeekday ?? true
            dateShowYear = p.dateShowYear ?? true
            cryptoCoins = p.cryptoCoins ?? cryptoCoins
            cryptoCurrency = p.cryptoCurrency ?? "eur"
            calendarIDs = p.calendarIDs ?? []
            claudePlan = p.claudePlan ?? .max5
            claudeDailyBudget = p.claudeDailyBudget ?? 0
            claudeNotifyWaiting = p.claudeNotifyWaiting ?? true
            presenceWake = p.presenceWake ?? false
            presenceSleepMinutes = p.presenceSleepMinutes ?? 10
            barFirewall = p.barFirewall ?? false
            flightsRadiusKm = p.flightsRadiusKm ?? 3
            newsSource = p.newsSource ?? "cnn"
            earthMinMag = p.earthMinMag == 4.5 ? 4.5 : 2.5
            earthCenter = p.earthCenter == "turn" ? "turn" : "home"
            seoURL = p.seoURL ?? ""
            portfolioCurrency = ["EUR", "USD", "GBP", "CHF"].contains(p.portfolioCurrency ?? "") ? p.portfolioCurrency! : "EUR"
            portfolioMinValue = p.portfolioMinValue ?? 10
            statusServices = CloudStatus.sanitize(p.statusServices)
            actionsDays = [1, 3, 7, 14].contains(p.actionsDays ?? 0) ? p.actionsDays! : 7
            actionsForks = p.actionsForks ?? false
            jiraSite = p.jiraSite ?? ""
            jiraBoard = max(0, p.jiraBoard ?? 0)
            jiraOnlyMine = p.jiraOnlyMine ?? false
            booksHide = p.booksHide ?? false
            routerAddress = p.routerAddress ?? ""
            routerHTTPS = p.routerHTTPS ?? false
            chessUser = p.chessUser ?? ""
            chessPuzzle = p.chessPuzzle ?? true
            teamsContacts = Array((p.teamsContacts ?? []).prefix(8))
            teamsCalendars = p.teamsCalendars ?? []
            teamsAllMeetings = p.teamsAllMeetings ?? true
            walkDog = p.walkDog ?? ""
            walkHours = min(12, max(1, p.walkHours ?? 4))
            walkMinutes = min(120, max(10, p.walkMinutes ?? 30))
            walkFrom = (0...23).contains(p.walkFrom ?? -1) ? p.walkFrom! : 7
            walkTo = (0...24).contains(p.walkTo ?? -1) ? p.walkTo! : 22
            walkWeather = p.walkWeather ?? true
            walkCalendars = p.walkCalendars ?? []
            barCycle = p.barCycle ?? false
            barCycleMinutes = BarCycle.intervals.contains(p.barCycleMinutes ?? 0) ? p.barCycleMinutes! : 3
            barCyclePages = p.barCyclePages ?? []
            screensaverPages = (p.screensaverPages ?? []).filter { AppModel.barAppCardPages.contains($0) }
            screensaverSeconds = AppModel.screensaverIntervals.contains(p.screensaverSeconds ?? 0) ? p.screensaverSeconds! : 60
            audiobooksCover = p.audiobooksCover ?? false
            trafficWindow = [1, 10, 60].contains(p.trafficWindow ?? 0) ? p.trafficWindow! : 10
        }
        if let storedKey { accuWeatherKey = storedKey }
        homeAssistantToken = Store.shared.secret(.api("home-assistant-cube")) ?? ""
    }

    func save() {
        let p = Persisted(locationMode: locationMode, manualCity: manualCity,
                          manualLat: manualLat, manualLon: manualLon,
                          units: units, clock24h: clock24h,
                          enabledThemes: nil, rotateSeconds: nil,
                          vivoThemes: vivoThemes, vivoSeconds: vivoSeconds,
                          coreCards: coreCards, deckhandPagePublished: deckhandPagePublished, accuWeatherKey: accuKeyInFile ? accuWeatherKey : nil, vivoRotationOn: vivoRotationOn, vivoLayerCount: vivoLayerCount,
                          vivoSwitchMode: vivoSwitchMode, vivoPicturePath: vivoPicturePath,
                          homeAssistantConnection: homeAssistantConnection.sanitizedForPersistence,
                          homeAssistantCard: legacyHomeAssistantSettings,
                          homeAssistantCubeCard: homeAssistantCard,
                          homeAssistantEntities: homeAssistantEntities,
                          dateStyle: dateStyle, dateShowWeekday: dateShowWeekday, dateShowYear: dateShowYear,
                          cryptoCoins: cryptoCoins, cryptoCurrency: cryptoCurrency, calendarIDs: calendarIDs,
                          claudePlan: claudePlan, claudeDailyBudget: claudeDailyBudget, claudeNotifyWaiting: claudeNotifyWaiting, presenceWake: presenceWake, presenceSleepMinutes: presenceSleepMinutes, barFirewall: barFirewall,
                          flightsRadiusKm: flightsRadiusKm, newsSource: newsSource, earthMinMag: earthMinMag, earthCenter: earthCenter, seoURL: seoURL, portfolioCurrency: portfolioCurrency, portfolioMinValue: portfolioMinValue, statusServices: statusServices, actionsDays: actionsDays, actionsForks: actionsForks, jiraSite: jiraSite, jiraBoard: jiraBoard, jiraOnlyMine: jiraOnlyMine, booksHide: booksHide, trafficWindow: trafficWindow, routerAddress: routerAddress, routerHTTPS: routerHTTPS, chessUser: chessUser, chessPuzzle: chessPuzzle, teamsContacts: teamsContacts, teamsCalendars: teamsCalendars, teamsAllMeetings: teamsAllMeetings, walkDog: walkDog, walkHours: walkHours, walkMinutes: walkMinutes, walkFrom: walkFrom, walkTo: walkTo, walkWeather: walkWeather, walkCalendars: walkCalendars, barCycle: barCycle, barCycleMinutes: barCycleMinutes, barCyclePages: barCyclePages, screensaverPages: screensaverPages, screensaverSeconds: screensaverSeconds, audiobooksCover: audiobooksCover)
        // Holds the manual location: user-only from the moment it exists (Store.writePrivate).
        guard let data = try? JSONEncoder().encode(p), Store.writePrivate(data, to: url) else {
            NSLog("Deckhand: settings.json could not be saved"); return
        }
    }

    /// This Mac's timezone identifier (e.g. "Europe/Amsterdam").
    var macTimeZone: String { TimeZone.current.identifier }
}
