import AppKit
import UltraBarKit

struct AudibleTile {
    let book: String
    let image: Data
    let playing: Bool
    let chapter, position, duration, remaining: Int

    var status: String { "\(book)-\(playing)-\(chapter)" }
    var minutes: Int { (max(0, remaining > 0 ? remaining : duration - position) + 59) / 60 }

    @MainActor func png() -> Data? {
        guard let cover = NSImage(data: image) else { return nil }
        let canvas = NSImage(size: NSSize(width: 256, height: 256), flipped: false) { rect in
            NSBezierPath(roundedRect: rect, xRadius: 48, yRadius: 48).addClip()
            cover.draw(in: rect)
            let shade = NSColor.black.withAlphaComponent(0.82)
            NSGradient(starting: shade, ending: .clear)?.draw(in: NSRect(x: 0, y: 0, width: 256, height: 100), angle: 90)
            shade.setFill()
            NSBezierPath(ovalIn: NSRect(x: 15, y: 24, width: 45, height: 45)).fill()
            NSColor.white.setFill()
            if playing {
                for x in [29, 40] { NSBezierPath(roundedRect: NSRect(x: x, y: 36, width: 6, height: 21), xRadius: 2, yRadius: 2).fill() }
            } else {
                let triangle = NSBezierPath()
                triangle.move(to: NSPoint(x: 31, y: 35))
                triangle.line(to: NSPoint(x: 31, y: 58))
                triangle.line(to: NSPoint(x: 49, y: 46))
                triangle.close()
                triangle.fill()
            }
            let time = minutes >= 60 ? String(format: "%dh %02dm", minutes/60, minutes%60) : "\(minutes)m"
            let label = duration == 0 ? "Open Audible" : (remaining > 0 ? time + " left" : time + " in ch.")
            let font = NSFont.monospacedDigitSystemFont(ofSize: 22, weight: .bold)
            let shadow = NSShadow()
            shadow.shadowColor = .black
            shadow.shadowBlurRadius = 4
            (label as NSString).draw(at: NSPoint(x: 69, y: 34), withAttributes: [.font: font, .foregroundColor: NSColor.white, .shadow: shadow])
            if duration > 0 {
                let line = NSRect(x: 30, y: 14, width: 196, height: 6)
                NSColor.white.withAlphaComponent(0.4).setFill()
                NSBezierPath(roundedRect: line, xRadius: 3, yRadius: 3).fill()
                NSColor(calibratedRed: 1, green: 0.63, blue: 0.09, alpha: 1).setFill()
                var progress = line
                progress.size.width *= min(1, CGFloat(position)/CGFloat(duration))
                NSBezierPath(roundedRect: progress, xRadius: 3, yRadius: 3).fill()
            }
            return true
        }
        guard let tiff = canvas.tiffRepresentation else { return nil }
        return NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:])
    }
}

extension AppModel {
    static var audibleCardID: String { appCardPrefix + BarPages.package(for: "audible") }
    static let audibleIcon = "audible.png"
    static var useAudibleCover: Bool { UserDefaults.standard.bool(forKey: "audibleCoverEnabled") }

    func openAudibleCard() {
        guard let ip = ipForSelected(), let path = AdbBridge.find() else { return }
        Task {
            let bridge = AdbBridge(path: path, ip: ip)
            guard await bridge.connect() else { say("Audible needs Wi-Fi ADB to open from the cover."); return }
            let output = await bridge.shell("am start -n nl.denoronha.deckhand.audible/\(Self.barAppActivity)")
            if output.contains("Error") { say("Could not open Audible. Check the installation under Apps.") }
        }
    }

    func startAudibleTileRefresh(settings: AppSettings) {
        audibleTileTask?.cancel()
        audibleTileTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(12))
                guard let self, !Task.isCancelled, !self.isWorking, self.link.isConnected,
                      settings.coreCards.contains(Self.audibleCardID),
                      let bar = self.selectedCoreBar, let session = self.session(for: bar),
                      UserDefaults.standard.bool(forKey: "audibleTile." + bar.serialNo),
                      let tile = await self.barPages.audible.tile(),
                      self.selectedSerial == bar.serialNo, !self.isWorking else { continue }
                if let previous = self.lastAudibleTile, previous.status == tile.status,
                   abs(previous.minutes - tile.minutes) < (tile.playing ? 10 : 1) { continue }
                guard let png = tile.png() else { continue }
                do {
                    try await session.uploadPageAsset(png, name: Self.audibleIcon)
                    self.lastAudibleTile = tile
                } catch {
                    self.say("Audible cover could not be refreshed.")
                    try? await Task.sleep(for: .seconds(300))
                }
            }
        }
    }
}
