import Foundation
import CryptoKit
import Darwin

// Only talk to the LAN address that answered SSDP, never a URL supplied by the bar.
private func lanIP(_ ip: String) -> Bool {
    var address = in_addr()
    guard inet_pton(AF_INET, ip, &address) == 1 else { return false }
    let n = UInt32(bigEndian: address.s_addr)
    return n >> 24 == 10 || n >> 16 == 0xc0a8 || n >> 20 == 0xac1
}

private func discoverSonos() -> String? {
    let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
    guard fd >= 0 else { return nil }
    defer { close(fd) }
    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = UInt16(1900).bigEndian
    addr.sin_addr.s_addr = inet_addr("239.255.255.250")
    let message = "M-SEARCH * HTTP/1.1\r\nHOST: 239.255.255.250:1900\r\nMAN: \"ssdp:discover\"\r\nMX: 1\r\nST: urn:schemas-upnp-org:device:ZonePlayer:1\r\n\r\n"
    return withUnsafeMutablePointer(to: &addr) { p in
        p.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            var interfaces: UnsafeMutablePointer<ifaddrs>?
            guard getifaddrs(&interfaces) == 0 else { return nil }
            defer { freeifaddrs(interfaces) }
            var cursor = interfaces
            while let entry = cursor?.pointee {
                cursor = entry.ifa_next
                guard let local = entry.ifa_addr, local.pointee.sa_family == AF_INET,
                      Int32(entry.ifa_flags) & IFF_MULTICAST != 0 else { continue }
                var ip = local.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
                guard setsockopt(fd, IPPROTO_IP, IP_MULTICAST_IF, &ip, 4) == 0 else { continue }
                _ = message.withCString { sendto(fd, $0, message.utf8.count, 0, sa, length) }
            }
            var event = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            var bytes = [UInt8](repeating: 0, count: 4096)
            for _ in 0..<4 {
                guard poll(&event, 1, 1500) > 0 else { break }
                let count = recvfrom(fd, &bytes, bytes.count, 0, sa, &length)
                guard count > 0, String(decoding: bytes.prefix(count), as: UTF8.self).contains("ZonePlayer") else { continue }
                var address = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
                var buf = [CChar](repeating: 0, count: 16)
                guard let host = inet_ntop(AF_INET, &address, &buf, 16) else { continue }
                let ip = String(cString: host)
                if lanIP(ip) { return ip }
            }
            return nil
        }
    }
}

private enum SonosError: Error { case unavailable, invalid, changed }
private func xml(_ text: String) throws -> XMLElement {
    guard !text.contains("<!DOCTYPE"), !text.contains("<!ENTITY"),
          let root = try XMLDocument(xmlString: text, options: [.nodeLoadExternalEntitiesNever]).rootElement()
    else { throw SonosError.invalid }
    return root
}
private extension XMLElement {
    func field(_ name: String) -> String { elements(forName: name).first?.stringValue ?? "" }
    func attr(_ name: String) -> String { attribute(forName: name)?.stringValue ?? "" }
}
private func token(_ value: String) -> String {
    SHA256.hash(data: Data(value.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
}
private func seconds(_ text: String) -> Int {
    let numbers = text.split(separator: ":").compactMap { Int($0) }
    guard numbers.count == 3, numbers.allSatisfy({ (0...9999).contains($0) }) else { return 0 }
    return numbers[0]*3600 + numbers[1]*60 + numbers[2]
}
private final class NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

@MainActor
final class AudiobooksFeed {
    private struct Room {
        let id: String, name: String, ip: String
    }
    private struct Book {
        let id: String, title: String, uri: String, meta: String, art: String
    }
    private var rooms = [Room](), books = [Book]()
    private var roomID = UserDefaults.standard.string(forKey: "audiobooks.lastRoom") ?? ""
    private var bookID = "", active = "", state = "", chapter = "", trackURI = ""
    private var lastScreenPoll = Date.distantPast
    private var wantsBookmark = false
    private var loadedBookmark: (room: String, book: String)?
    private var index = 0, count = 0, position = 0, duration = 0, volume = 0, remaining = 0
    private var chapterTimes = [Int]()
    private var error = "", artID = "", cover = Data()
    private var busy = false, fetched = Date.distantPast, refreshed = Date.distantPast
    private var seed = ""
    private let session = URLSession(configuration: .ephemeral, delegate: NoRedirect(), delegateQueue: nil)
    private var room: Room? { rooms.first { $0.id == roomID } }
    private var book: Book? { books.first { $0.id == bookID } }
    private var current: Bool { !active.isEmpty && active == bookID }
    private var showsProgress: Bool {
        guard current else { return false }
        if state == "PLAYING" || state == "PAUSED_PLAYBACK" { return true }
        return state == "STOPPED" && position > 0
            && loadedBookmark?.room == roomID && loadedBookmark?.book == bookID
    }

    private func call(_ ip: String, _ service: String, _ method: String, _ args: [(String,String)] = []) async throws -> XMLElement {
        let path: String
        switch service {
        case "AVTransport": path = "MediaRenderer/AVTransport"
        case "RenderingControl": path = "MediaRenderer/RenderingControl"
        case "ContentDirectory": path = "MediaServer/ContentDirectory"
        default: path = "ZoneGroupTopology"
        }
        guard lanIP(ip), let url = URL(string: "http://\(ip):1400/\(path)/Control") else { throw SonosError.invalid }
        let ns = "urn:schemas-upnp-org:service:\(service):1"
        var req = URLRequest(url: url, timeoutInterval: 5)
        req.httpMethod = "POST"
        // Sonos omits audiobook containers for legacy ContentDirectory clients.
        if service == "ContentDirectory" { req.setValue("Sonos/83.1-61210", forHTTPHeaderField: "User-Agent") }
        req.setValue("text/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        req.setValue("\"\(ns)#\(method)\"", forHTTPHeaderField: "SOAPACTION")
        let instance = path.hasPrefix("MediaRenderer") ? [("InstanceID","0")] : []
        let body = (instance + args).map { XMLElement(name: $0.0, stringValue: $0.1).xmlString }.joined()
        req.httpBody = Data("""
        <s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/"><s:Body><u:\(method) xmlns:u="\(ns)">\(body)</u:\(method)></s:Body></s:Envelope>
        """.utf8)
        let (data, response) = try await session.data(for: req)
        guard (response as? HTTPURLResponse)?.statusCode == 200, data.count < 4_000_000,
              let node = try xml(String(decoding: data, as: UTF8.self)).elements(forName: "s:Body").first?.children?.compactMap({ $0 as? XMLElement }).first
        else { throw SonosError.unavailable }
        return node
    }

    private func topology() async throws -> [Room] {
        if seed.isEmpty { seed = await Task.detached { discoverSonos() }.value ?? "" }
        let result = try await call(seed, "ZoneGroupTopology", "GetZoneGroupState")
        let root = try xml(result.field("ZoneGroupState"))
        let groups = root.elements(forName: "ZoneGroups").first ?? root
        return groups.elements(forName: "ZoneGroup").compactMap { group -> Room? in
            let members = group.elements(forName: "ZoneGroupMember").filter { $0.attr("Invisible") != "1" }
            guard let main = members.first(where: { $0.attr("UUID") == group.attr("Coordinator") }),
                  let ip = URL(string: main.attr("Location"))?.host, lanIP(ip) else { return nil }
            let name = members.map { $0.attr("ZoneName") }.sorted().joined(separator: " + ")
            return Room(id: token(group.attr("Coordinator") + "|" + name), name: name, ip: ip)
        }.sorted { $0.name < $1.name }
    }

    private func browse(_ ip: String, _ object: String, _ start: Int) async throws -> [XMLElement] {
        let response = try await call(ip, "ContentDirectory", "Browse", [
            ("ObjectID", object), ("BrowseFlag","BrowseDirectChildren"), ("Filter","*"),
            ("StartingIndex",String(start)), ("RequestedCount","100"), ("SortCriteria","")])
        return try xml(response.field("Result")).children?.compactMap { $0 as? XMLElement } ?? []
    }

    private func library(_ ip: String) async throws -> [Book] {
        var result = [Book]()
        for page in 0..<10 {
            let items = try await browse(ip, "FV:2", page*100)
            for item in items {
                let meta = item.field("r:resMD"), uri = item.field("res")
                guard meta.contains("object.item.audioItem.audioBook"), uri.hasPrefix("x-rincon-cpcontainer:"),
                      item.field("r:type") == "instantPlay" else { continue }
                result.append(Book(id: token(uri), title: item.field("dc:title"), uri: uri, meta: meta, art: item.field("upnp:albumArtURI")))
            }
            if items.count < 100 { break }
        }
        return result
    }

    private func readPlayer(_ ip: String) async throws {
        let media = try await call(ip,"AVTransport","GetMediaInfo")
        let source = media.field("CurrentURI")
        let id = books.first { $0.uri == source }?.id ?? ""
        if id != active { chapterTimes = [] }
        active = id
        let level = try await call(ip,"RenderingControl","GetVolume",[("Channel","Master")])
        volume = Int(level.field("CurrentVolume")) ?? 0
        let transport = try await call(ip,"AVTransport","GetTransportInfo")
        state = transport.field("CurrentTransportState")
        if id.isEmpty || state != "STOPPED" { loadedBookmark = nil }
        guard !id.isEmpty else { return }
        let info = try await call(ip,"AVTransport","GetPositionInfo")
        trackURI = info.field("TrackURI")
        chapter = (try? xml(info.field("TrackMetaData")).elements(forName: "item").first?.field("dc:title")) ?? ""
        index = Int(info.field("Track")) ?? 0
        count = Int(media.field("NrTracks")) ?? 0
        duration = seconds(info.field("TrackDuration"))
        position = seconds(info.field("RelTime"))
        // A direct book does not populate Q:0. Use a matching chapter list only if
        // this speaker already has one, without ever appending to the user's queue.
        if chapterTimes.isEmpty, index > 0, index <= count, count <= 100, !trackURI.isEmpty {
            chapterTimes = [-1]
            if let queue = try? await browse(ip,"Q:0",0),
               let match = queue.firstIndex(where: { $0.field("res") == trackURI }) {
                let start = match - index + 1
                if start >= 0, start + count <= queue.count {
                    let entries = queue[start..<(start+count)]
                    let lengths = entries.map { seconds($0.elements(forName: "res").first?.attr("duration") ?? "") }
                    if lengths.allSatisfy({ $0 > 0 }), lengths[index-1] == duration,
                       entries.enumerated().allSatisfy({ $0.element.field("dc:title") == "Kapitel \($0.offset+1)" }) {
                        chapterTimes = lengths
                    }
                }
            }
        }
        remaining = index > 0 && index <= chapterTimes.count && chapterTimes[index-1] == duration
            ? chapterTimes.dropFirst(index-1).reduce(0,+) - position : 0
    }

    private func artwork() async {
        guard let book, artID != book.id else { return }
        artID = book.id
        cover = Data()
        guard let url = URL(string: book.art), url.scheme == "https", url.host == "m.media-amazon.com",
              url.path.hasPrefix("/images/"), url.port == nil,
              let (data, response) = try? await session.data(for: URLRequest(url: url, timeoutInterval: 4)),
              response.mimeType == "image/jpeg", data.count < 800_000 else { return }
        cover = data
    }

    private func refresh(_ force: Bool) async throws {
        if force || Date().timeIntervalSince(refreshed) > 60 {
            rooms = try await topology()
            guard let ip = room?.ip ?? rooms.first?.ip else { throw SonosError.unavailable }
            books = try await library(ip)
            refreshed = Date()
        }
        if let room { try await readPlayer(room.ip) } else { active = "" }
        if book == nil { bookID = active.isEmpty ? books.first?.id ?? "" : active }
        await artwork()
    }

    private func preloadBookmarkIfStopped() async throws {
        guard state == "STOPPED", let target = room, let selected = book else { return }
        guard try await topology().contains(where: { $0.id == target.id && $0.ip == target.ip }) else { return }
        let ip = target.ip
        let transport = try await call(ip, "AVTransport", "GetTransportInfo")
        guard transport.field("CurrentTransportState") == "STOPPED" else { return }
        loadedBookmark = nil
        _ = try await call(ip, "AVTransport", "SetAVTransportURI",
                           [("CurrentURI", selected.uri), ("CurrentURIMetaData", selected.meta)])
        // Sonos resolves the bookmark asynchronously. An unconfirmed 0:00
        // remains hidden, since it is also what a stopped player can report.
        for _ in 0..<8 {
            try await Task.sleep(for: .milliseconds(350))
            try await readPlayer(ip)
            guard state == "STOPPED" else { return }
            if current && index > 0 && duration > 0 && position > 0 {
                loadedBookmark = (target.id, selected.id)
                return
            }
        }
    }

    private func control(_ cmd: String, _ target: Room, _ selected: Book) async throws {
        guard try await topology().contains(where: { $0.id == target.id && $0.ip == target.ip }) else { throw SonosError.changed }
        let ip = target.ip
        try await readPlayer(ip)
        if cmd == "play" {
            guard !current || state != "PLAYING" else { return }
            // Reload even on resume. A plain Play would continue the stale local bookmark.
            _ = try await call(ip,"AVTransport","SetAVTransportURI",[
                ("CurrentURI",selected.uri),("CurrentURIMetaData",selected.meta)])
            for _ in 0..<8 {
                try await Task.sleep(for: .milliseconds(350))
                try await readPlayer(ip)
                if current && index > 0 && duration > 0 {
                    _ = try await call(ip,"AVTransport","Play",[("Speed","1")])
                    return
                }
            }
            throw SonosError.changed
        }
        guard current else { throw SonosError.changed }
        switch cmd {
        case "pause":
            if state == "PLAYING" { _ = try await call(ip,"AVTransport","Pause") }
        case "louder","softer":
            let next = volume + (cmd == "louder" ? 1 : -1)
            guard (0...100).contains(next) else { return }
            _ = try await call(ip,"RenderingControl","SetVolume",[("Channel","Master"),("DesiredVolume",String(next))])
        case "previous","next":
            let next = index + (cmd == "next" ? 1 : -1)
            guard next > 0, next <= count else { return }
            _ = try await call(ip,"AVTransport","Seek",[("Unit","TRACK_NR"),("Target",String(next))])
        case "back","forward":
            let offset = max(0,min(duration-1, position + (cmd == "forward" ? 30 : -30)))
            let value = String(format: "%02d:%02d:%02d",offset/3600,offset/60%60,offset%60)
            _ = try await call(ip,"AVTransport","Seek",[("Unit","REL_TIME"),("Target",value)])
        default: throw SonosError.invalid
        }
    }

    func submit(_ command: String) -> Bool {
        guard !busy else { return false }
        let parts = command.components(separatedBy: "-")
        var operation: (String,Room,Book)?
        switch parts.first {
        case "refresh" where parts.count == 1:
            seed = ""; artID = ""; wantsBookmark = true
        case "room" where parts.count == 2 && rooms.contains(where: { $0.id == parts[1] }):
            roomID = parts[1]; active = ""; chapterTimes = []; wantsBookmark = true
            UserDefaults.standard.set(roomID, forKey: "audiobooks.lastRoom")
        case "book" where parts.count == 2 && books.contains(where: { $0.id == parts[1] }):
            bookID = parts[1]; wantsBookmark = true
        default:
            guard parts.count == 3, let room, let book, parts[1] == room.id, parts[2] == book.id,
                  ["play","pause","louder","softer","previous","next","back","forward"].contains(parts[0]) else { return false }
            operation = (parts[0],room,book)
        }
        error = ""
        update(operation, force: command == "refresh")
        return true
    }

    private func update(_ operation: (String,Room,Book)?, force: Bool) {
        busy = true
        Task {
            defer { busy = false; fetched = Date() }
            do {
                if let (action, target, selected) = operation {
                    try await control(action,target,selected)
                    try await Task.sleep(for: .milliseconds(300))
                }
                try await refresh(force)
                if operation == nil && wantsBookmark {
                    wantsBookmark = false
                    try await preloadBookmarkIfStopped()
                }
                if operation == nil && error == "Sonos unavailable · Tap Refresh" { error = "" }
            } catch {
                seed = ""; refreshed = .distantPast
                self.error = operation == nil ? "Sonos unavailable · Tap Refresh" : "Control failed · Check Sonos and refresh"
            }
        }
    }

    func snapshot() -> [String:Any] {
        let now = Date()
        if now.timeIntervalSince(lastScreenPoll) > 8 { wantsBookmark = true }
        lastScreenPoll = now
        // The page asks every 1.5 s; the speaker is asked at most every 2 s (four requests each time).
        if !busy && Date().timeIntervalSince(fetched) > 2 { update(nil,force:false) }
        return ["rooms":rooms.map { ["id":$0.id,"name":$0.name] },
                "books":books.map { ["id":$0.id,"name":$0.title] },
                "room":roomID,"book":bookID,"current":showsProgress,
                "playing":current && state == "PLAYING",
                "chapter":chapter,"index":index,"count":count,"position":position,"duration":duration,
                "remaining":remaining,"volume":volume,"busy":busy,"error":error,"artID":cover.isEmpty ? "" : artID]
    }

    func jpeg(_ id: String) -> Data? {
        id == artID && !cover.isEmpty ? cover : nil
    }
}

extension AudiobooksFeed {
    // The launcher stores bitmaps, not live views. Only redraw when an observable
    // change matters. The firmware leaks an upload slot on each asset transfer.
    func tile() async -> AudiobooksTile? {
        for _ in 0..<40 where busy { try? await Task.sleep(for: .milliseconds(150)) }
        guard !busy, !Task.isCancelled else { return nil }
        if Date().timeIntervalSince(fetched) > 5 {
            busy = true
            defer { busy = false; fetched = Date() }
            do { try await refresh(false) }
            catch { seed = ""; refreshed = .distantPast; return nil }
        }
        guard let book, artID == book.id, !cover.isEmpty else { return nil }
        // A stopped Sonos can retain the chapter while reporting 0:00.
        // That position does not tell us where the audiobook service will resume.
        return AudiobooksTile(book: book.id, image: cover, playing: current && state == "PLAYING",
                           chapter: showsProgress ? index : 0, position: showsProgress ? position : 0,
                           duration: showsProgress ? duration : 0, remaining: showsProgress ? remaining : 0)
    }
}
