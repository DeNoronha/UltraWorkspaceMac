#!/usr/bin/swift
// Renders the launcher icons for every Deckhand bar-app flavor.
//
//   swift tools/make-icons.swift            (run from android/DeckhandMonitor)
//
// Per flavor it writes, under app/src/<flavor>/res/ (or the flavor's own resDir, e.g. home/src/main/res for Deckhand Home):
//   mipmap-<density>/ic_launcher_background.png   adaptive-icon background, 108 dp canvas: vertical two-tone
//                                                 gradient with a soft radial highlight top-left
//   mipmap-<density>/ic_launcher_foreground.png   adaptive-icon foreground, 108 dp canvas: the glyph with a soft
//                                                 drop shadow, inside the 72 dp safe zone
//   mipmap-<density>/ic_launcher.png              legacy 48 dp icon: rounded square (20 % radius) composed
//   values/ic_launcher_background.xml             the flavor's base colour (kept for anything that reads it)
// and previews of the composed icon to ../../dist/bar-apps/icons/<flavor>.png (216 px) and <flavor>-240.png.
//
// Fluent Emoji glyphs (MIT licence, see tools/fluent/SOURCES.md) are trimmed to their opaque bounds and fitted
// into about 62 % of the icon. The bar shows the icons at about 240 px on a card.

import AppKit
import Foundation

struct Flavor {
    let name: String
    /// Where the icons go; nil = app/src/<name>/res (a product flavor of the kiosk app).
    var resDir: String? = nil
    let top: String             // gradient top colour, hex rrggbb (lighter)
    let bottom: String          // gradient bottom colour, hex rrggbb (darker)
    let glyphColor: String      // hex rrggbb (for hand-drawn glyphs)
    let glyph: Glyph
}

enum Glyph {
    case claude                 // hand-drawn starburst
    case house                  // hand-drawn house (Deckhand Home)
    case homeAssistant
    case car                    // hand-drawn car with a charge bolt (Zeekr; no maker's picture or logo)
    case fluent(String)         // file name in tools/fluent/
}

let flavors: [Flavor] = [
    Flavor(name: "monitor",  top: "3b63d6", bottom: "1b3380", glyphColor: "ffffff", glyph: .fluent("chart_increasing_3d.png")),
    Flavor(name: "crypto",   top: "f2a21a", bottom: "a84a07", glyphColor: "ffffff", glyph: .fluent("coin_3d.png")),
    Flavor(name: "weather",  top: "26a9c9", bottom: "0b667f", glyphColor: "ffffff", glyph: .fluent("sun_behind_cloud_3d.png")),
    Flavor(name: "music",    top: "f04a6a", bottom: "a50f35", glyphColor: "ffffff", glyph: .fluent("musical_note_3d.png")),
    Flavor(name: "calendar", top: "2cc06a", bottom: "116b33", glyphColor: "ffffff", glyph: .fluent("spiral_calendar_3d.png")),
    Flavor(name: "claude",   top: "3e3531", bottom: "1e1917", glyphColor: "d97757", glyph: .claude),
    Flavor(name: "flights",  top: "1fb5a3", bottom: "0c6660", glyphColor: "ffffff", glyph: .fluent("airplane_3d.png")),
    Flavor(name: "sky",      top: "5a53d4", bottom: "272468", glyphColor: "ffffff", glyph: .fluent("crescent_moon_3d.png")),
    Flavor(name: "news",     top: "b8552f", bottom: "6e2710", glyphColor: "ffffff", glyph: .fluent("rolled-up_newspaper_3d.png")),
    Flavor(name: "verse",    top: "9b4fd6", bottom: "5b1a92", glyphColor: "ffffff", glyph: .fluent("open_book_3d.png")),
    Flavor(name: "tasks",    top: "7d87ea", bottom: "4a52b8", glyphColor: "ffffff", glyph: .fluent("check_mark_button_3d.png")),
    Flavor(name: "haven",    top: "2b7fc4", bottom: "123f73", glyphColor: "ffffff", glyph: .fluent("ship_3d.png")),
    Flavor(name: "tide",     top: "1f6f86", bottom: "0a2a3f", glyphColor: "ffffff", glyph: .fluent("water_wave_3d.png")),
    Flavor(name: "strava",   top: "4c9a2a", bottom: "1f4d10", glyphColor: "ffffff", glyph: .fluent("person_running_3d_default.png")),
    Flavor(name: "cask",     top: "2f6b55", bottom: "123326", glyphColor: "ffffff", glyph: .fluent("tumbler_glass_3d.png")),
    Flavor(name: "schiphol", top: "64798f", bottom: "26323f", glyphColor: "ffffff", glyph: .fluent("airplane_departure_3d.png")),
    Flavor(name: "teletekst", top: "1d4ed8", bottom: "0b1020", glyphColor: "ffffff", glyph: .fluent("television_3d.png")),
    Flavor(name: "earth", top: "1e3a8a", bottom: "020617", glyphColor: "ffffff", glyph: .fluent("globe_showing_europe-africa_3d.png")),
    Flavor(name: "seo", top: "4f46e5", bottom: "1e1b4b", glyphColor: "ffffff", glyph: .fluent("magnifying_glass_tilted_right_3d.png")),
    Flavor(name: "portfolio", top: "15803d", bottom: "052e16", glyphColor: "ffffff", glyph: .fluent("money_bag_3d.png")),
    Flavor(name: "status", top: "0ea5e9", bottom: "0c2a4a", glyphColor: "ffffff", glyph: .fluent("cloud_3d.png")),
    Flavor(name: "actions", top: "334155", bottom: "0d1117", glyphColor: "ffffff", glyph: .fluent("gear_3d.png")),
    Flavor(name: "jira", top: "2684ff", bottom: "0a2a5c", glyphColor: "ffffff", glyph: .fluent("card_index_dividers_3d.png")),
    Flavor(name: "climate", top: "f97316", bottom: "7c2d12", glyphColor: "ffffff", glyph: .fluent("thermometer_3d.png")),
    Flavor(name: "audiobooks", top: "f59e0b", bottom: "92400e", glyphColor: "ffffff", glyph: .fluent("headphone_3d.png")),
    Flavor(name: "books", top: "0d9488", bottom: "134e4a", glyphColor: "ffffff", glyph: .fluent("ledger_3d.png")),
    Flavor(name: "traffic", top: "f5b400", bottom: "1e3a8a", glyphColor: "ffffff", glyph: .fluent("satellite_antenna_3d.png")),
    Flavor(name: "connection", top: "38bdf8", bottom: "0c4a6e", glyphColor: "ffffff", glyph: .fluent("globe_with_meridians_3d.png")),
    Flavor(name: "chess", top: "b58863", bottom: "3b2414", glyphColor: "ffffff", glyph: .fluent("chess_pawn_3d.png")),
    Flavor(name: "teams", top: "6366f1", bottom: "1e1b4b", glyphColor: "ffffff", glyph: .fluent("telephone_receiver_3d.png")),
    Flavor(name: "walk", top: "84cc16", bottom: "14532d", glyphColor: "ffffff", glyph: .fluent("paw_prints_3d.png")),
    Flavor(name: "screensaver", top: "5b4bc4", bottom: "17123f", glyphColor: "ffffff", glyph: .fluent("crescent_moon_3d.png")),
    Flavor(name: "home", resDir: "home/src/main/res", top: "4b5a78", bottom: "1c2436", glyphColor: "ffffff", glyph: .house),
    Flavor(name: "home-assistant", resDir: "vivocube/src/main/res", top: "225e81", bottom: "122639", glyphColor: "38bdf8", glyph: .homeAssistant),
]

// density name -> scale factor (mdpi = 1 px per dp). The CoreBar is an mdpi screen (160 dpi) and its launcher draws
// an app's icon about 260 px wide on a page card, so the mdpi files are written at the xxxhdpi size: at 1 px per dp
// the cards and Deckhand Home showed a 108 px picture blown up and blurred.
let densities: [(String, CGFloat)] = [("mdpi", 4), ("hdpi", 1.5), ("xhdpi", 2), ("xxhdpi", 3), ("xxxhdpi", 4)]

let adaptiveDp: CGFloat = 108   // adaptive icon canvas
let safeDp: CGFloat = 72        // content must stay inside the central 72 dp (66 dp circle is the official mask)
let glyphFraction: CGFloat = 0.62   // glyph box as a fraction of a composed (square) icon, and of the safe zone
let glyphDp: CGFloat = (safeDp * glyphFraction).rounded()   // bounding box of the glyph inside the safe zone (45 dp)
let legacyDp: CGFloat = 48      // classic launcher icon size

let projectDir = FileManager.default.currentDirectoryPath
let resRoot = projectDir + "/app/src"
let previewDir = projectDir + "/../../dist/bar-apps/icons"
let fluentDir = projectDir + "/tools/fluent"

func color(_ hex: String, alpha: CGFloat = 1) -> CGColor {
    var v: UInt64 = 0
    Scanner(string: hex).scanHexInt64(&v)
    return CGColor(srgbRed: CGFloat((v >> 16) & 0xff) / 255,
                   green: CGFloat((v >> 8) & 0xff) / 255,
                   blue: CGFloat(v & 0xff) / 255, alpha: alpha)
}

func whiteAlpha(_ a: CGFloat) -> CGColor { CGColor(srgbRed: 1, green: 1, blue: 1, alpha: a) }
func blackAlpha(_ a: CGFloat) -> CGColor { CGColor(srgbRed: 0, green: 0, blue: 0, alpha: a) }
let srgb = CGColorSpace(name: CGColorSpace.sRGB)!

/// Runs `draw` inside a fresh transparent sRGB bitmap of `px` × `px` and returns the bitmap.
func render(px: Int, _ draw: (CGContext) -> Void) -> NSBitmapImageRep {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    rep.size = NSSize(width: px, height: px)
    let ctx = NSGraphicsContext(bitmapImageRep: rep)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = ctx
    ctx.cgContext.setShouldAntialias(true)
    ctx.cgContext.interpolationQuality = .high
    draw(ctx.cgContext)
    NSGraphicsContext.restoreGraphicsState()
    return rep
}

func writePNG(_ rep: NSBitmapImageRep, to path: String) {
    let data = rep.representation(using: .png, properties: [:])!
    try! FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent,
                                             withIntermediateDirectories: true)
    try! data.write(to: URL(fileURLWithPath: path))
}

// MARK: - Fluent Emoji artwork

/// A Fluent 3D PNG cropped to its opaque bounds (the originals carry a transparent margin that differs per emoji).
struct Artwork {
    let image: CGImage
    var width: CGFloat { CGFloat(image.width) }
    var height: CGFloat { CGFloat(image.height) }
}

var artworkCache: [String: Artwork] = [:]

func loadArtwork(_ file: String) -> Artwork {
    if let cached = artworkCache[file] { return cached }
    let path = "\(fluentDir)/\(file)"
    guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
          let raw = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
        fatalError("cannot read \(path)")
    }
    // Draw into a known RGBA8 layout, then scan the alpha channel for the opaque bounding box.
    let w = raw.width, h = raw.height
    var pixels = [UInt8](repeating: 0, count: w * h * 4)
    let ctx = CGContext(data: &pixels, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: srgb,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.draw(raw, in: CGRect(x: 0, y: 0, width: w, height: h))
    var minX = w, minY = h, maxX = -1, maxY = -1
    for y in 0..<h { for x in 0..<w where pixels[(y * w + x) * 4 + 3] > 8 {
        minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y)
    } }
    precondition(maxX >= minX && maxY >= minY, "\(file) is fully transparent")
    let crop = CGRect(x: minX, y: minY, width: maxX - minX + 1, height: maxY - minY + 1)
    let art = Artwork(image: raw.cropping(to: crop)!)
    artworkCache[file] = art
    return art
}

// MARK: - Background

/// Vertical two-tone gradient (lighter top) plus a soft radial highlight near the top-left, clipped to `clip`.
/// `span` is the vertical range the gradient runs over (the visible part of the icon); outside it the colours clamp.
func drawBackground(_ flavor: Flavor, clip: CGPath, span: CGRect, _ cg: CGContext) {
    cg.saveGState()
    cg.addPath(clip)
    cg.clip()
    let gradient = CGGradient(colorsSpace: srgb, colors: [color(flavor.top), color(flavor.bottom)] as CFArray,
                              locations: [0, 1])!
    cg.drawLinearGradient(gradient, start: CGPoint(x: span.midX, y: span.maxY), end: CGPoint(x: span.midX, y: span.minY),
                          options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    // soft highlight, top-left
    let hl = CGGradient(colorsSpace: srgb, colors: [whiteAlpha(0.30), whiteAlpha(0.10), whiteAlpha(0)] as CFArray,
                        locations: [0, 0.45, 1])!
    let c = CGPoint(x: span.minX + span.width * 0.28, y: span.minY + span.height * 0.78)
    cg.drawRadialGradient(hl, startCenter: c, startRadius: 0, endCenter: c, endRadius: span.width * 0.75,
                          options: [])
    // a touch darker along the bottom so the base feels grounded
    let shade = CGGradient(colorsSpace: srgb, colors: [blackAlpha(0.14), blackAlpha(0)] as CFArray, locations: [0, 1])!
    cg.drawLinearGradient(shade, start: CGPoint(x: span.midX, y: span.minY), end: CGPoint(x: span.midX, y: span.minY + span.height * 0.45),
                          options: [.drawsBeforeStartLocation])
    cg.restoreGState()
}

// MARK: - Glyphs

func P(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x, y: y) }
func circle(_ c: CGPoint, _ r: CGFloat) -> CGPath {
    CGPath(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r), transform: nil)
}
func rounded(_ r: CGRect, _ radius: CGFloat) -> CGPath {
    CGPath(roundedRect: r, cornerWidth: radius, cornerHeight: radius, transform: nil)
}

/// Claude's mark: 12 rounded rays of alternating length radiating from the centre. Unit space 0...1.
func drawClaude(_ cg: CGContext, color tint: CGColor) {
    let c = P(0.5, 0.5)
    let lineWidth: CGFloat = 0.092
    let longLen: CGFloat = 0.50 - lineWidth / 2
    let shortLen: CGFloat = 0.36 - lineWidth / 2
    cg.saveGState()
    cg.setStrokeColor(tint); cg.setFillColor(tint)
    cg.setLineWidth(lineWidth); cg.setLineCap(.round)
    for i in 0..<12 {
        let a = CGFloat(i) * .pi / 6 + .pi / 12          // 30° steps, rotated so no ray is dead vertical
        let len = i % 2 == 0 ? longLen : shortLen
        cg.move(to: c); cg.addLine(to: P(c.x + cos(a) * len, c.y + sin(a) * len)); cg.strokePath()
    }
    cg.addPath(circle(c, lineWidth * 0.7)); cg.fillPath()
    cg.restoreGState()
}

/// A house: pitched roof with a chimney, body with a door. Unit space 0...1, (0,0) top-left.
func drawHouse(_ cg: CGContext, color tint: CGColor) {
    cg.saveGState()
    cg.setFillColor(tint); cg.setStrokeColor(tint)
    cg.setLineWidth(0.11); cg.setLineJoin(.round); cg.setLineCap(.round)
    // roof: stroked chevron
    cg.move(to: P(0.08, 0.50)); cg.addLine(to: P(0.50, 0.12)); cg.addLine(to: P(0.92, 0.50)); cg.strokePath()
    // chimney
    cg.fill(CGRect(x: 0.66, y: 0.14, width: 0.12, height: 0.22))
    // body
    cg.addPath(rounded(CGRect(x: 0.20, y: 0.46, width: 0.60, height: 0.44), 0.04)); cg.fillPath()
    // door, cut out of the body
    cg.setBlendMode(.clear)
    cg.addPath(rounded(CGRect(x: 0.42, y: 0.62, width: 0.16, height: 0.28), 0.03)); cg.fillPath()
    cg.restoreGState()
}

func drawHomeAssistant(_ cg: CGContext, color tint: CGColor) {
    cg.saveGState()
    cg.scaleBy(x: 1.0 / 67, y: 1.0 / 67)
    cg.translateBy(x: -20.5, y: -18.5)
    cg.setStrokeColor(tint)
    cg.setFillColor(tint)
    cg.setLineWidth(5)
    cg.setLineJoin(.round)
    cg.setLineCap(.round)
    cg.addLines(between: [P(23, 51), P(54, 24), P(85, 51)])
    cg.addLines(between: [P(30, 45), P(30, 80), P(78, 80), P(78, 45)])
    cg.strokePath()
    cg.addPath(rounded(CGRect(x: 40, y: 53, width: 28, height: 16), 8))
    cg.addPath(circle(P(60, 61), 5))
    cg.fillPath(using: .evenOdd)
    cg.restoreGState()
}

/// A car seen from the side (estate/SUV shape) with a green charge bolt above it. Unit space 0...1, (0,0) top-left.
func drawCar(_ cg: CGContext, color tint: CGColor) {
    cg.saveGState()
    cg.setFillColor(tint)
    // body: one path from the rear bumper over the roof to the bonnet
    cg.move(to: P(0.03, 0.74)); cg.addLine(to: P(0.035, 0.60))
    cg.addQuadCurve(to: P(0.12, 0.53), control: P(0.04, 0.54))
    cg.addLine(to: P(0.30, 0.50))
    cg.addQuadCurve(to: P(0.56, 0.37), control: P(0.40, 0.38))
    cg.addLine(to: P(0.72, 0.37))
    cg.addQuadCurve(to: P(0.93, 0.50), control: P(0.86, 0.39))
    cg.addQuadCurve(to: P(0.97, 0.74), control: P(0.985, 0.56))
    cg.closePath(); cg.fillPath()
    // windows and wheel arches cut out, wheels drawn back in
    cg.setBlendMode(.clear)
    cg.move(to: P(0.35, 0.51)); cg.addQuadCurve(to: P(0.56, 0.41), control: P(0.43, 0.42)); cg.addLine(to: P(0.62, 0.41)); cg.addLine(to: P(0.62, 0.51)); cg.closePath(); cg.fillPath()
    cg.move(to: P(0.655, 0.41)); cg.addLine(to: P(0.72, 0.41)); cg.addQuadCurve(to: P(0.85, 0.51), control: P(0.81, 0.43)); cg.addLine(to: P(0.655, 0.51)); cg.closePath(); cg.fillPath()
    for x in [0.25, 0.76] as [CGFloat] { cg.addPath(circle(P(x, 0.75), 0.125)); cg.fillPath() }
    cg.setBlendMode(.normal)
    for x in [0.25, 0.76] as [CGFloat] {
        cg.addPath(circle(P(x, 0.75), 0.095)); cg.fillPath()
        cg.setBlendMode(.clear); cg.addPath(circle(P(x, 0.75), 0.04)); cg.fillPath(); cg.setBlendMode(.normal)
    }
    // charge bolt
    cg.setFillColor(color("4ade80"))
    cg.move(to: P(0.54, 0.02)); cg.addLine(to: P(0.40, 0.21)); cg.addLine(to: P(0.49, 0.21)); cg.addLine(to: P(0.45, 0.33))
    cg.addLine(to: P(0.60, 0.13)); cg.addLine(to: P(0.51, 0.13)); cg.closePath(); cg.fillPath()
    cg.restoreGState()
}

/// Draws the Fluent artwork centred in `box` with high-quality scaling. It is sized by area (a square emoji fills the
/// box; a wide one such as the airplane grows a little so it carries the same visual weight), with its long side
/// capped at 112 % of the box so nothing leaves the adaptive-icon safe zone.
func drawFluent(_ art: Artwork, in box: CGRect, _ cg: CGContext) {
    let k = min(box.width / sqrt(art.width * art.height), box.width * 1.12 / max(art.width, art.height))
    let w = art.width * k, h = art.height * k
    cg.saveGState()
    cg.interpolationQuality = .high
    cg.draw(art.image, in: CGRect(x: box.midX - w / 2, y: box.midY - h / 2, width: w, height: h))
    cg.restoreGState()
}

/// Draws the flavor's glyph filling `box` (a square, in the context's current points) with a soft drop shadow.
func drawGlyph(_ flavor: Flavor, in box: CGRect, _ cg: CGContext) {
    cg.saveGState()
    cg.setShadow(offset: CGSize(width: 0, height: -box.width * 0.05), blur: box.width * 0.12, color: blackAlpha(0.42))
    cg.beginTransparencyLayer(auxiliaryInfo: nil)
    switch flavor.glyph {
    case .fluent(let file):
        drawFluent(loadArtwork(file), in: box, cg)
    case .claude:
        // unit space: (0,0) top-left, (1,1) bottom-right
        cg.translateBy(x: box.minX, y: box.maxY)
        cg.scaleBy(x: box.width, y: -box.height)
        drawClaude(cg, color: color(flavor.glyphColor))
    case .house:
        cg.translateBy(x: box.minX, y: box.maxY)
        cg.scaleBy(x: box.width, y: -box.height)
        drawHouse(cg, color: color(flavor.glyphColor))
    case .homeAssistant:
        cg.translateBy(x: box.minX, y: box.maxY)
        cg.scaleBy(x: box.width, y: -box.height)
        drawHomeAssistant(cg, color: color(flavor.glyphColor))
    case .car:
        cg.translateBy(x: box.minX, y: box.maxY)
        cg.scaleBy(x: box.width, y: -box.height)
        drawCar(cg, color: color(flavor.glyphColor))
    }
    cg.endTransparencyLayer()
    cg.restoreGState()
}

// MARK: - Compositions

/// Composed icon (rounded square with 20 % corner radius: gradient, highlight, 1-px inner edge, glyph) at `px` pixels.
func composed(_ flavor: Flavor, px: Int) -> NSBitmapImageRep {
    render(px: px) { cg in
        let size = CGFloat(px)
        let rect = CGRect(x: 0, y: 0, width: size, height: size)
        let shape = rounded(rect, size * 0.2)
        drawBackground(flavor, clip: shape, span: rect, cg)
        // 1-px inner edge
        cg.saveGState()
        cg.addPath(shape); cg.clip()
        cg.setStrokeColor(whiteAlpha(0.22)); cg.setLineWidth(2)
        cg.addPath(rounded(rect.insetBy(dx: 0.5, dy: 0.5), size * 0.2 - 0.5)); cg.strokePath()
        cg.restoreGState()
        let g = size * glyphFraction
        drawGlyph(flavor, in: CGRect(x: (size - g) / 2, y: (size - g) / 2, width: g, height: g), cg)
    }
}

for flavor in flavors {
    let flavorRes = flavor.resDir.map { "\(projectDir)/\($0)" } ?? "\(resRoot)/\(flavor.name)/res"
    for (density, scale) in densities {
        let px = Int(adaptiveDp * scale)
        let canvas = CGRect(x: 0, y: 0, width: CGFloat(px), height: CGFloat(px))
        let safeInset = (adaptiveDp - safeDp) / 2 * scale
        let safe = canvas.insetBy(dx: safeInset, dy: safeInset)
        // adaptive background: full 108 dp canvas, gradient spanning the visible (safe) part
        let bg = render(px: px) { cg in
            drawBackground(flavor, clip: CGPath(rect: canvas, transform: nil), span: safe, cg)
        }
        writePNG(bg, to: "\(flavorRes)/mipmap-\(density)/ic_launcher_background.png")
        // adaptive foreground: transparent 108 dp canvas, glyph centred in the safe zone
        let fg = render(px: px) { cg in
            let g = glyphDp * scale
            let o = (CGFloat(px) - g) / 2
            drawGlyph(flavor, in: CGRect(x: o, y: o, width: g, height: g), cg)
        }
        writePNG(fg, to: "\(flavorRes)/mipmap-\(density)/ic_launcher_foreground.png")
        // legacy icon
        writePNG(composed(flavor, px: Int(legacyDp * scale)), to: "\(flavorRes)/mipmap-\(density)/ic_launcher.png")
    }
    let colorsXml = """
    <?xml version="1.0" encoding="utf-8"?>
    <resources>
        <color name="ic_launcher_background">#\(flavor.bottom)</color>
    </resources>

    """
    try! FileManager.default.createDirectory(atPath: "\(flavorRes)/values", withIntermediateDirectories: true)
    try! colorsXml.write(toFile: "\(flavorRes)/values/ic_launcher_background.xml", atomically: true, encoding: .utf8)
    // The picture the bar shows for the app in its list of screensavers (480 × 236, the size the vendor's screensaver
    // guide asks for): the icon's gradient with the glyph in the middle. Only Deckhand Screensaver is one.
    if flavor.name == "screensaver" {
        let w = 480, h = 236
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h, bitsPerSample: 8, samplesPerPixel: 4,
                                   hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        rep.size = NSSize(width: w, height: h)
        let ctx = NSGraphicsContext(bitmapImageRep: rep)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = ctx
        let cg = ctx.cgContext
        cg.interpolationQuality = .high
        let full = CGRect(x: 0, y: 0, width: w, height: h)
        drawBackground(flavor, clip: CGPath(rect: full, transform: nil), span: full, cg)
        let g: CGFloat = 150
        drawGlyph(flavor, in: CGRect(x: (CGFloat(w) - g) / 2, y: (CGFloat(h) - g) / 2, width: g, height: g), cg)
        NSGraphicsContext.restoreGraphicsState()
        writePNG(rep, to: "\(flavorRes)/drawable-nodpi/screensaver_preview.png")
    }
    writePNG(composed(flavor, px: 216), to: "\(previewDir)/\(flavor.name).png")
    writePNG(composed(flavor, px: 240), to: "\(previewDir)/\(flavor.name)-240.png")
    print("\(flavor.name): icons written")
}
