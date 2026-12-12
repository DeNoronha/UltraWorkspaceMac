import Foundation

/// Where Deckhand reads live aircraft positions: more than one open ADS-B network with the same answer (readsb JSON,
/// an `ac` array), tried in order. A source that refuses is left alone until it said it would answer again, and the
/// next one is asked instead.
///
///  - adsb.fi: `GET /api/v3/lat/{lat}/lon/{lon}/dist/{nm}`, one request a second, personal and non-commercial use.
///  - adsb.lol: `GET /v2/point/{lat}/{lon}/{nm}`, 500 requests a day for one address (`x-ratelimit-limit: 500;w=86400`),
///    which a page that asks every 10 s uses up in under an hour and a half. Hence second.
public struct AdsbSources: Sendable {
    public struct Source: Equatable, Sendable {
        public let name: String
        let format: String
        public func url(lat: Double, lon: Double, nm: Int) -> URL? { URL(string: String(format: format, lat, lon, nm)) }
    }

    public static let all: [Source] = [
        Source(name: "adsb.fi", format: "https://opendata.adsb.fi/api/v3/lat/%.4f/lon/%.4f/dist/%d"),
        Source(name: "adsb.lol", format: "https://api.adsb.lol/v2/point/%.4f/%.4f/%d"),
    ]

    private var heldUntil: [String: Date] = [:]

    public init() {}

    /// The first source that is not on hold.
    public func pick(now: Date = Date()) -> Source? { Self.all.first { (heldUntil[$0.name] ?? .distantPast) <= now } }

    /// When the first source on hold may be asked again; nil when one can be asked now.
    public func nextFree(now: Date = Date()) -> Date? {
        guard pick(now: now) == nil else { return nil }
        return Self.all.compactMap { heldUntil[$0.name] }.min()
    }

    public mutating func hold(_ source: Source, seconds: Double, now: Date = Date()) { heldUntil[source.name] = now.addingTimeInterval(seconds) }

    /// How long to leave a source alone after an answer that was not 200. A 429 says so itself (`x-ratelimit-reset` or
    /// `Retry-After`, in seconds; ten minutes when it does not); anything else five minutes. Between a minute and a day.
    public static func holdSeconds(status: Int, reset: String?, retryAfter: String?) -> Double {
        guard status == 429 else { return 300 }
        let said = [reset, retryAfter].compactMap { $0.flatMap { Double($0.trimmingCharacters(in: .whitespaces)) } }.first
        return min(86400, max(60, said ?? 600))
    }
}
