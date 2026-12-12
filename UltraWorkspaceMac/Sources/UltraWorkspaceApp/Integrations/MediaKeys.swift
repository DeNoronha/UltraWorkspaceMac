import AppKit
import ApplicationServices

/// The keyboard's media keys (play/pause, next, previous), pressed for the bar: they go to whatever is playing on the
/// Mac (Spotify, a browser, Podcasts, Music), where the Apple Events of `AppleMusic` reach Music alone. macOS only
/// lets an app press keys when the user allowed it under Privacy & Security → Accessibility; without that the
/// presses are dropped without an error, so `press` checks first and says no.
@MainActor
enum MediaKeys {
    /// NX_KEYTYPE_PLAY, NX_KEYTYPE_NEXT and NX_KEYTYPE_PREVIOUS (IOKit's ev_keymap.h).
    enum Key: Int { case play = 16, next = 17, previous = 18 }

    static var allowed: Bool { AXIsProcessTrusted() }

    /// Show macOS's own question, which opens System Settings on the right page. macOS shows it once per app.
    /// The key is the value of `kAXTrustedCheckOptionPrompt`, a global var Swift 6 will not read from an actor.
    static func askOnce() {
        _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
    }

    /// Press and release one media key; false when macOS does not let Deckhand press keys.
    @discardableResult
    static func press(_ key: Key) -> Bool {
        guard allowed else { return false }
        for down in [true, false] {
            // A system-defined event of subtype 8 (aux control buttons): the key in the high word, down 0xA / up 0xB.
            let event = NSEvent.otherEvent(with: .systemDefined, location: .zero,
                                           modifierFlags: NSEvent.ModifierFlags(rawValue: down ? 0xA00 : 0xB00),
                                           timestamp: 0, windowNumber: 0, context: nil, subtype: 8,
                                           data1: (key.rawValue << 16) | ((down ? 0xA : 0xB) << 8), data2: -1)
            event?.cgEvent?.post(tap: .cghidEventTap)
        }
        return true
    }
}
