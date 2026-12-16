import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/**
 * JioSaavn's 320 kbps AAC, the same fast path the Android and desktop apps
 * take: search the catalogue, accept only the recording that is provably the
 * one asked for (title, credited artists, album and length), decrypt the
 * stream address, force the 320 rendition, and fetch its first bytes to check
 * that it really is a ~320 kbps AAC file before handing it to the player.
 *
 * Nothing here touches the UI and nothing is cached: a miss is a miss, and
 * the caller falls back to YouTube. The protocol is the public one Android
 * uses (see `JioSaavnSource.kt`); the DES decryption is pure Swift so the
 * package still builds and tests on Linux.
 */
public enum JioSaavnSource {
    /** The name shown wherever the active source is named. */
    public static let sourceLabel = "JioSaavn"

    /** A verified 320 kbps recording, ready for AVPlayer or the downloader. */
    public struct Track: Sendable {
        public let url: URL
        public let headers: [String: String]
        public let bitrate: Int
        /** JioSaavn's own length for the recording, which the player treats as authoritative. */
        public let durationSeconds: Double
        public let source: String
        /** The whole file's size, when the CDN's `Content-Range` says it. */
        public let contentLength: Int64?
    }

    /** What the song must be for a catalogue hit to count as the same recording. */
    struct Identity: Sendable {
        let title: String
        let artist: String
        let album: String?
        let durationMs: Int64

        func matches(title: String, artists: [String], album: String?, durationMs: Int64) -> Bool {
            let wantedTitle = JioSaavnSource.key(self.title)
            return !wantedTitle.isEmpty && !JioSaavnSource.key(artist).isEmpty &&
                wantedTitle == JioSaavnSource.key(title) &&
                JioSaavnSource.artistsMatch(artist, artists) &&
                (self.album?.trimmingCharacters(in: .whitespaces).isEmpty ?? true ||
                    JioSaavnSource.key(self.album ?? "") == JioSaavnSource.key(album ?? "")) &&
                self.durationMs > 0 && abs(self.durationMs - durationMs) <= 3_000 &&
                !JioSaavnSource.otherVersion(title: title, album: album, wanted: self)
        }
    }

    // MARK: Resolving

    /**
     * The verified JioSaavn recording for [song], or nil when there is no
     * confident match or the service doesn't answer. Never throws: a source
     * that isn't there is not an error, just a fallback to YouTube.
     */
    public static func resolve(_ song: Song, session: URLSession = .shared, deadline: TimeInterval = 10) async -> Track? {
        let metadataMs = song.durationMs
        // Without the song's length there is no way to tell the right
        // recording from a live version, an edit or another song's remaster.
        guard metadataMs > 0 else { return nil }
        let end = Date().addingTimeInterval(deadline)
        let identity = Identity(title: song.title, artist: song.artist, album: song.albumName, durationMs: metadataMs)

        var queries: [String] = []
        if let album = song.albumName?.trimmingCharacters(in: .whitespaces), !album.isEmpty {
            queries.append("\(song.title) \(album)")
        }
        queries.append("\(song.title) \(song.artist)")

        var matched: String?
        var searched: Set<String> = []
        for query in queries where !query.trimmingCharacters(in: .whitespaces).isEmpty {
            // The album query comes first; asking twice costs a request.
            guard searched.insert(query).inserted else { continue }
            guard Date() < end else { return nil }
            guard let url = api("search.getResults", [("q", query), ("n", "8"), ("p", "1")]),
                  let root = try? await json(url, session: session, deadline: end) else { continue }
            matched = match(root, identity: identity)
            if matched != nil { break }
        }
        guard let id = matched, Date() < end else { return nil }
        return await stream(id: id, identity: identity, session: session, deadline: end)
    }

    /** The verified stream of catalogue track [id], or nil with the reason kept out of the UI. */
    private static func stream(id: String, identity: Identity, session: URLSession, deadline: Date) async -> Track? {
        guard let url = api("song.getDetails", [("pids", id)]),
              let details = try? await json(url, session: session, deadline: deadline) else { return nil }
        guard let track = details[id] ?? details.a("songs")?.first,
              track.s("id") == id, let info = track.o("more_info"),
              let mediaURL = streamURL(info) else { return nil }
        let seconds = info["duration"]?.doubleValue ?? 0
        let durationMs = seconds > 0 ? Int64(seconds * 1000) : identity.durationMs
        guard durationMs > 0, Date() < deadline,
              let (bytes, response) = try? await data(mediaURL, session: session, range: 0...63, deadline: deadline) else { return nil }
        let total = totalBytes(response)
        guard verified320(bytes, totalBytes: total, durationMs: durationMs) else { return nil }
        return Track(
            url: mediaURL,
            headers: ["User-Agent": userAgent],
            bitrate: 320,
            durationSeconds: Double(durationMs) / 1000,
            source: sourceLabel,
            contentLength: total
        )
    }

    // MARK: Catalogue

    /** The first of [root]'s first eight results that is the same recording, by its id. */
    static func match(_ root: JSON, identity: Identity) -> String? {
        guard let tracks = root.a("results") else { return nil }
        for track in tracks.prefix(8) {
            guard let info = track.o("more_info"), is320(info) else { continue }
            let artists = credits(info)
            let title = unescape(track.s("title") ?? "")
            let album = unescape(info.s("album") ?? "")
            let durationMs = Int64((info["duration"]?.doubleValue ?? 0) * 1000)
            guard identity.matches(title: title, artists: artists, album: album.isEmpty ? nil : album, durationMs: durationMs),
                  let id = track.s("id"), id.range(of: "^[A-Za-z0-9_-]+$", options: .regularExpression) != nil else { continue }
            return id
        }
        return nil
    }

    /** Everyone Saavn credits with performing the recording; actors and lyricists filed only under `artists` don't count. */
    static func credits(_ info: JSON) -> [String] {
        guard let map = info.o("artistMap") else { return [] }
        let roles: Set<String> = ["music", "composer", "singer", "lyricist", "primary_artists", "featured_artists"]
        var out: [String] = []
        for field in ["primary_artists", "featured_artists", "artists"] {
            for entry in map.a(field) ?? [] {
                if field == "artists", !roles.contains(entry.s("role") ?? "") { continue }
                let name = unescape(entry.s("name") ?? "")
                guard !name.trimmingCharacters(in: .whitespaces).isEmpty, !out.contains(name) else { continue }
                out.append(name)
            }
        }
        return out
    }

    /** Saavn's `320kbps` flag, which arrives as a string ("true") or a boolean. */
    static func is320(_ info: JSON) -> Bool {
        let value = info["320kbps"]
        return value?.stringValue?.lowercased() == "true" || value?.boolValue == true
    }

    // MARK: Stream address

    /** The decrypted, forced-320 URL in [info], or nil when it isn't a Saavn CDN file. */
    static func streamURL(_ info: JSON) -> URL? {
        guard is320(info),
              let encrypted = info.s("encrypted_media_url"),
              let cipher = Data(base64Encoded: encrypted),
              let plain = decrypt(cipher, key: Array(desKey.utf8)) else { return nil }
        let decoded = String(decoding: plain, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return rendition320(decoded)
    }

    /** [decoded] forced to the 320 kbps rendition, and only when it is a Saavn CDN URL. */
    static func rendition320(_ decoded: String) -> URL? {
        guard let url = httpsURL(decoded), let host = url.host?.lowercased(),
              host == "saavncdn.com" || host.hasSuffix(".saavncdn.com"),
              var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        let pattern = try! NSRegularExpression(pattern: "_(48|96|160|320)\\.mp4$", options: [.caseInsensitive])
        let path = url.path
        let range = NSRange(path.startIndex..., in: path)
        guard pattern.firstMatch(in: path, range: range) != nil else { return nil }
        parts.percentEncodedPath = pattern.stringByReplacingMatches(in: path, range: range, withTemplate: "_320.mp4")
        return parts.url
    }

    /** The first bytes are an AAC file's `ftyp`, and the size over the length is a 320 kbps rate. */
    static func verified320(_ bytes: Data, totalBytes: Int64?, durationMs: Int64) -> Bool {
        guard bytes.count >= 12, let totalBytes, totalBytes > 0, durationMs > 0 else { return false }
        guard String(decoding: bytes[4..<8], as: UTF8.self) == "ftyp" else { return false }
        return (256...380).contains(Int(totalBytes * 8 / durationMs))
    }

    // MARK: Identity rules (the Android catalogue's, unchanged)

    private static let versionPattern = try! NSRegularExpression(
        pattern: "\\b(instrumentals?|karaoke|backing track|minus one|without vocals|no vocals|music only|" +
            "acapella|a cappella|lofi|lo fi|slowed|reverb|sped up|8d|nightcore|remix|unplugged)\\b|伴奏",
        options: [.caseInsensitive]
    )

    /** A version name ("instrumental", "remix") in [text], as compacted words. */
    private static func versions(in text: String) -> Set<String> {
        let compact = key(text)
        let range = NSRange(compact.startIndex..., in: compact)
        return Set(versionPattern.matches(in: compact, range: range).map { match in
            let word = (compact as NSString).substring(with: match.range).replacingOccurrences(of: " ", with: "")
            return word.hasSuffix("s") ? String(word.dropLast()) : word
        })
    }

    /**
     * An instrumental, karaoke or other version filed under the song's own
     * title, given away only by its album ("Tum Hi Ho" on "Aashiqui 2
     * (Instrumental)"): words the wanted song has itself don't count.
     */
    static func otherVersion(title: String, album: String?, wanted: Identity) -> Bool {
        let own = versions(in: "\(wanted.title) \(wanted.album ?? "")")
        return (versions(in: title).union(versions(in: album ?? ""))).contains { !own.contains($0) }
    }

    /** Exact band name first, then every named performer; one shared artist or a substring is not enough. */
    static func artistsMatch(_ credit: String, _ artists: [String]) -> Bool {
        if artists.contains(where: { key($0) == key(credit) }) { return true }
        let wanted = parts(credit)
        let available = Set(artists.flatMap { [key($0)] + parts($0) })
        if wanted.count > 1, wanted.allSatisfy({ available.contains($0) }) { return true }
        // A hyphenated act (Sachin-Jigar) is billed by its members' names elsewhere.
        let members = parts(credit, includeHyphen: true)
        return members.count > 1 && members.allSatisfy { member in
            available.contains { $0 == member || $0.hasPrefix(member + " ") }
        }
    }

    private static let separators = try! NSRegularExpression(
        pattern: "\\s*(?:,|&|;|\u{2022})\\s*|\\s+(?:feat\\.?|ft\\.?|featuring)\\s+",
        options: [.caseInsensitive]
    )
    private static let hyphenSeparators = try! NSRegularExpression(
        pattern: "\\s*(?:,|&|;|\u{2022}|-)\\s*|\\s+(?:feat\\.?|ft\\.?|featuring)\\s+",
        options: [.caseInsensitive]
    )

    /** [text] split on billing separators and normalized; empties dropped. */
    static func parts(_ text: String, includeHyphen: Bool = false) -> [String] {
        let regex = includeHyphen ? hyphenSeparators : separators
        let ns = text as NSString
        var out: [String] = []
        var last = 0
        for match in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            out.append(ns.substring(with: NSRange(location: last, length: match.range.location - last)))
            last = match.range.location + match.range.length
        }
        out.append(ns.substring(from: last))
        return out.map(key).filter { !$0.isEmpty }
    }

    /** Lower-case letters, marks and digits, with every other run collapsed to one space. */
    static func key(_ text: String) -> String {
        let folded = text.precomposedStringWithCompatibilityMapping.lowercased()
        var out = ""
        var pendingSpace = false
        for scalar in folded.unicodeScalars {
            let properties = scalar.properties
            let keep = properties.isAlphabetic || properties.numericType != nil ||
                properties.generalCategory == .nonspacingMark ||
                properties.generalCategory == .spacingMark ||
                properties.generalCategory == .enclosingMark
            if keep {
                if pendingSpace, !out.isEmpty { out.append(" ") }
                pendingSpace = false
                out.unicodeScalars.append(scalar)
            } else {
                pendingSpace = true
            }
        }
        return out
    }

    /** Saavn's HTML entities, as the Android app unescapes them. */
    static func unescape(_ text: String) -> String {
        guard text.contains("&") else { return text }
        return text
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#039;", with: "'")
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
    }

    // MARK: HTTP

    private static let userAgent = "OpenMusic/1.0 (iOS; +https://github.com/OpenTune)"

    private static func api(_ method: String, _ parameters: [(String, String)]) -> URL? {
        var parts = URLComponents(string: "https://www.jiosaavn.com/api.php")
        parts?.queryItems = [
            URLQueryItem(name: "__call", value: method),
            URLQueryItem(name: "_format", value: "json"),
            URLQueryItem(name: "_marker", value: "0"),
            URLQueryItem(name: "ctx", value: "android"),
            URLQueryItem(name: "api_version", value: "4"),
        ] + parameters.map { URLQueryItem(name: $0.0, value: $0.1) }
        return parts?.url
    }

    private static func json(_ url: URL, session: URLSession, deadline: Date) async throws -> JSON {
        let (data, response) = try await fetch(url, session: session, deadline: deadline)
        guard let http = response, (200..<300).contains(http.statusCode), let parsed = JSON.parse(data) else {
            throw URLError(.badServerResponse)
        }
        return parsed
    }

    private static func data(
        _ url: URL, session: URLSession, range: ClosedRange<Int64>, deadline: Date
    ) async throws -> (Data, HTTPURLResponse?) {
        try await fetch(url, session: session, range: range, deadline: deadline)
    }

    private static func fetch(
        _ url: URL, session: URLSession, range: ClosedRange<Int64>? = nil, deadline: Date
    ) async throws -> (Data, HTTPURLResponse?) {
        // A single request never outlives the lookup's own deadline.
        let timeout = max(1, min(30, deadline.timeIntervalSinceNow))
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        if let range { request.setValue("bytes=\(range.lowerBound)-\(range.upperBound)", forHTTPHeaderField: "Range") }
        let (data, response) = try await session.data(for: request)
        return (data, response as? HTTPURLResponse)
    }

    /**
     * The whole file's size: from a `Content-Range: bytes 0-63/1234567` header
     * when the range was honoured, as the Android source does, else from the
     * `Content-Length` of a server that sent the whole file anyway.
     */
    static func totalBytes(_ response: HTTPURLResponse?) -> Int64? {
        guard let response else { return nil }
        if response.statusCode == 206, let value = response.value(forHTTPHeaderField: "Content-Range"),
           let slash = value.lastIndex(of: "/") {
            return Int64(String(value[value.index(after: slash)...]).trimmingCharacters(in: .whitespaces))
        }
        guard let length = response.value(forHTTPHeaderField: "Content-Length").flatMap({ Int64($0) }), length > 0 else { return nil }
        return length
    }

    private static func httpsURL(_ value: String) -> URL? {
        guard let parts = URLComponents(string: value), parts.scheme?.lowercased() == "https",
              parts.user == nil, parts.password == nil else { return nil }
        return parts.url
    }

    // MARK: Decryption

    private static let desKey = "38346591"

    /** [data] decrypted with the catalogue's DES-ECB key and PKCS#5 padding stripped. */
    static func decrypt(_ data: Data, key: [UInt8]) -> Data? {
        DESECB.decryptPKCS5(Array(data), key: key).map { Data($0) }
    }
}

/**
 * DES-ECB, only as much of it as Saavn's stream URLs need: decrypt a whole
 * number of 64-bit blocks with an eight-byte key and strip PKCS#5 padding.
 * Written out rather than taken from CommonCrypto so the core also builds on
 * Linux, and so the tables can be checked against the Android and .NET
 * implementations byte for byte.
 */
enum DESECB {
    private static let initialPermutation: [Int] = [
        58, 50, 42, 34, 26, 18, 10, 2, 60, 52, 44, 36, 28, 20, 12, 4,
        62, 54, 46, 38, 30, 22, 14, 6, 64, 56, 48, 40, 32, 24, 16, 8,
        57, 49, 41, 33, 25, 17, 9, 1, 59, 51, 43, 35, 27, 19, 11, 3,
        61, 53, 45, 37, 29, 21, 13, 5, 63, 55, 47, 39, 31, 23, 15, 7,
    ]
    private static let finalPermutation: [Int] = [
        40, 8, 48, 16, 56, 24, 64, 32, 39, 7, 47, 15, 55, 23, 63, 31,
        38, 6, 46, 14, 54, 22, 62, 30, 37, 5, 45, 13, 53, 21, 61, 29,
        36, 4, 44, 12, 52, 20, 60, 28, 35, 3, 43, 11, 51, 19, 59, 27,
        34, 2, 42, 10, 50, 18, 58, 26, 33, 1, 41, 9, 49, 17, 57, 25,
    ]
    private static let expansion: [Int] = [
        32, 1, 2, 3, 4, 5, 4, 5, 6, 7, 8, 9, 8, 9, 10, 11, 12, 13, 12, 13, 14, 15, 16, 17,
        16, 17, 18, 19, 20, 21, 20, 21, 22, 23, 24, 25, 24, 25, 26, 27, 28, 29, 28, 29, 30, 31, 32, 1,
    ]
    private static let pBox: [Int] = [
        16, 7, 20, 21, 29, 12, 28, 17, 1, 15, 23, 26, 5, 18, 31, 10,
        2, 8, 24, 14, 32, 27, 3, 9, 19, 13, 30, 6, 22, 11, 4, 25,
    ]
    private static let keyPermutation: [Int] = [
        57, 49, 41, 33, 25, 17, 9, 1, 58, 50, 42, 34, 26, 18, 10, 2,
        59, 51, 43, 35, 27, 19, 11, 3, 60, 52, 44, 36, 63, 55, 47, 39,
        31, 23, 15, 7, 62, 54, 46, 38, 30, 22, 14, 6, 61, 53, 45, 37,
        29, 21, 13, 5, 28, 20, 12, 4,
    ]
    private static let keyCompression: [Int] = [
        14, 17, 11, 24, 1, 5, 3, 28, 15, 6, 21, 10, 23, 19, 12, 4,
        26, 8, 16, 7, 27, 20, 13, 2, 41, 52, 31, 37, 47, 55, 30, 40,
        51, 45, 33, 48, 44, 49, 39, 56, 34, 53, 46, 42, 50, 36, 29, 32,
    ]
    private static let shifts: [Int] = [1, 1, 2, 2, 2, 2, 2, 2, 1, 2, 2, 2, 2, 2, 2, 1]
    private static let sBoxes: [[Int]] = [
        [14, 4, 13, 1, 2, 15, 11, 8, 3, 10, 6, 12, 5, 9, 0, 7, 0, 15, 7, 4, 14, 2, 13, 1, 10, 6, 12, 11, 9, 5, 3, 8,
         4, 1, 14, 8, 13, 6, 2, 11, 15, 12, 9, 7, 3, 10, 5, 0, 15, 12, 8, 2, 4, 9, 1, 7, 5, 11, 3, 14, 10, 0, 6, 13],
        [15, 1, 8, 14, 6, 11, 3, 4, 9, 7, 2, 13, 12, 0, 5, 10, 3, 13, 4, 7, 15, 2, 8, 14, 12, 0, 1, 10, 6, 9, 11, 5,
         0, 14, 7, 11, 10, 4, 13, 1, 5, 8, 12, 6, 9, 3, 2, 15, 13, 8, 10, 1, 3, 15, 4, 2, 11, 6, 7, 12, 0, 5, 14, 9],
        [10, 0, 9, 14, 6, 3, 15, 5, 1, 13, 12, 7, 11, 4, 2, 8, 13, 7, 0, 9, 3, 4, 6, 10, 2, 8, 5, 14, 12, 11, 15, 1,
         13, 6, 4, 9, 8, 15, 3, 0, 11, 1, 2, 12, 5, 10, 14, 7, 1, 10, 13, 0, 6, 9, 8, 7, 4, 15, 14, 3, 11, 5, 2, 12],
        [7, 13, 14, 3, 0, 6, 9, 10, 1, 2, 8, 5, 11, 12, 4, 15, 13, 8, 11, 5, 6, 15, 0, 3, 4, 7, 2, 12, 1, 10, 14, 9,
         10, 6, 9, 0, 12, 11, 7, 13, 15, 1, 3, 14, 5, 2, 8, 4, 3, 15, 0, 6, 10, 1, 13, 8, 9, 4, 5, 11, 12, 7, 2, 14],
        [2, 12, 4, 1, 7, 10, 11, 6, 8, 5, 3, 15, 13, 0, 14, 9, 14, 11, 2, 12, 4, 7, 13, 1, 5, 0, 15, 10, 3, 9, 8, 6,
         4, 2, 1, 11, 10, 13, 7, 8, 15, 9, 12, 5, 6, 3, 0, 14, 11, 8, 12, 7, 1, 14, 2, 13, 6, 15, 0, 9, 10, 4, 5, 3],
        [12, 1, 10, 15, 9, 2, 6, 8, 0, 13, 3, 4, 14, 7, 5, 11, 10, 15, 4, 2, 7, 12, 9, 5, 6, 1, 13, 14, 0, 11, 3, 8,
         9, 14, 15, 5, 2, 8, 12, 3, 7, 0, 4, 10, 1, 13, 11, 6, 4, 3, 2, 12, 9, 5, 15, 10, 11, 14, 1, 7, 6, 0, 8, 13],
        [4, 11, 2, 14, 15, 0, 8, 13, 3, 12, 9, 7, 5, 10, 6, 1, 13, 0, 11, 7, 4, 9, 1, 10, 14, 3, 5, 12, 2, 15, 8, 6,
         1, 4, 11, 13, 12, 3, 7, 14, 10, 15, 6, 8, 0, 5, 9, 2, 6, 11, 13, 8, 1, 4, 10, 7, 9, 5, 0, 15, 14, 2, 3, 12],
        [13, 2, 8, 4, 6, 15, 11, 1, 10, 9, 3, 14, 5, 0, 12, 7, 1, 15, 13, 8, 10, 3, 7, 4, 12, 5, 6, 11, 0, 14, 9, 2,
         7, 11, 4, 1, 9, 12, 14, 2, 0, 6, 10, 13, 15, 3, 5, 8, 2, 1, 14, 7, 4, 10, 8, 13, 15, 12, 9, 0, 3, 5, 6, 11],
    ]

    /** [data] decrypted block by block, with PKCS#5 padding checked and removed. */
    static func decryptPKCS5(_ data: [UInt8], key: [UInt8]) -> [UInt8]? {
        guard !data.isEmpty, data.count % 8 == 0, key.count == 8 else { return nil }
        let keys = subkeys(key).reversed()
        var out: [UInt8] = []
        out.reserveCapacity(data.count)
        var i = 0
        while i < data.count {
            out.append(contentsOf: crypt(Array(data[i..<(i + 8)]), keys))
            i += 8
        }
        guard let pad = out.last, pad >= 1, pad <= 8, out.count >= Int(pad),
              out.suffix(Int(pad)).allSatisfy({ $0 == pad }) else { return nil }
        return Array(out.dropLast(Int(pad)))
    }

    private static func permute(_ value: UInt64, _ table: [Int], _ bits: Int) -> UInt64 {
        var out: UInt64 = 0
        for position in table {
            out = (out << 1) | ((value >> UInt64(bits - position)) & 1)
        }
        return out
    }

    private static func subkeys(_ key: [UInt8]) -> [UInt64] {
        let raw = key.reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        let permuted = permute(raw, keyPermutation, 64)
        var c = (permuted >> 28) & 0x0FFF_FFFF
        var d = permuted & 0x0FFF_FFFF
        var out: [UInt64] = []
        out.reserveCapacity(16)
        for shift in shifts {
            let amount = UInt64(shift)
            c = ((c << amount) | (c >> (28 - amount))) & 0x0FFF_FFFF
            d = ((d << amount) | (d >> (28 - amount))) & 0x0FFF_FFFF
            out.append(permute((c << 28) | d, keyCompression, 56))
        }
        return out
    }

    private static func feistel(_ right: UInt32, _ subkey: UInt64) -> UInt32 {
        let mixed = permute(UInt64(right), expansion, 32) ^ subkey
        var out: UInt32 = 0
        for box in 0..<8 {
            let six = UInt8((mixed >> UInt64(42 - 6 * box)) & 0x3F)
            let row = Int(((six & 0x20) >> 4) | (six & 1))
            let column = Int((six >> 1) & 0x0F)
            out = (out << 4) | UInt32(sBoxes[box][row * 16 + column])
        }
        return UInt32(permute(UInt64(out), pBox, 32))
    }

    private static func crypt(_ block: [UInt8], _ keys: ReversedCollection<[UInt64]>) -> [UInt8] {
        let raw = block.reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        let permuted = permute(raw, initialPermutation, 64)
        var left = UInt32(permuted >> 32)
        var right = UInt32(permuted & 0xFFFF_FFFF)
        for key in keys {
            let next = left ^ feistel(right, key)
            left = right
            right = next
        }
        let out = permute((UInt64(right) << 32) | UInt64(left), finalPermutation, 64)
        return (0..<8).map { UInt8((out >> UInt64(56 - 8 * $0)) & 0xFF) }
    }
}
