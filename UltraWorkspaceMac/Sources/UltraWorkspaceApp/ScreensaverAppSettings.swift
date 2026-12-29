import SwiftUI

/// Apps → Screensaver: which pages Deckhand Screensaver shows and how long each stays. The choice travels to the bar
/// in the settings document (`apps.screensaver`); the app reads it at the next turn of the page.
struct ScreensaverAppSettings: View {
    @EnvironmentObject var settings: AppSettings

    private var chosen: [String] { settings.screensaverPages.isEmpty ? AppModel.screensaverDefaultPages : settings.screensaverPages }

    var body: some View {
        Section {
            Picker("Next page every", selection: $settings.screensaverSeconds) {
                ForEach(AppModel.screensaverIntervals, id: \.self) { s in Text(s < 60 ? "\(s) seconds" : s == 60 ? "1 minute" : "\(s / 60) minutes").tag(s) }
            }
            ForEach(AppModel.barAppPages.filter { $0.page != AppModel.screensaverPage }, id: \.page) { app in
                Toggle(app.label, isOn: Binding(
                    get: { chosen.contains(app.page) },
                    set: { on in
                        var set = Set(chosen)
                        if on { set.insert(app.page) } else { set.remove(app.page) }
                        // Kept in the Apps list's order; none left = back to the three that need no Mac.
                        settings.screensaverPages = AppModel.barAppCardPages.filter { set.contains($0) }
                    }))
                    .modifier(ScreensaverPageAvailability(page: app.page))
            }
        } header: { Text("Pages") } footer: {
            Footnote("The screensaver carries every page itself, so an app does not have to be installed to be shown. Pages with data from this Mac say Waiting for the Mac while Deckhand is not running. With nothing chosen it shows Weather, Sun & Moon and Verse.")
        }
    }
}

private struct ScreensaverPageAvailability: ViewModifier {
    let page: String

    func body(content: Content) -> some View {
        if page != "kiosk" { content }
    }
}
