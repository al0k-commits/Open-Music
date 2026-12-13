import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public struct ParsedSpotifyPlaylist: Hashable, Sendable {
    public var id: String
    public var name: String
    public var coverUrl: String?
    public var tracks: [ImportTrack]
    public var totalCount: Int

    public var hasMoreThan100: Bool { totalCount > 100 }

    public init(id: String, name: String, coverUrl: String? = nil, tracks: [ImportTrack], totalCount: Int? = nil) {
        self.id = id
        self.name = name
        self.coverUrl = coverUrl
        self.tracks = tracks
        self.totalCount = totalCount ?? tracks.count
    }
}

public struct SpotifyImportError: Error, LocalizedError, Sendable {
    public let message: String
    public var errorDescription: String? { message }
    public init(_ message: String) { self.message = message }
}

/**
 * Parses public Spotify playlist links (`open.spotify.com/playlist/<id>` or
 * `spotify:playlist:<id>`) via Spotify's embed `__NEXT_DATA__` JSON with no API key.
 */
public enum SpotifyLinkParser {
    public static func extractPlaylistId(_ input: String) -> String? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let patterns = [
            #"open\.spotify\.com/(?:intl-[a-z-]+/)?(?:embed/)?playlist/([A-Za-z0-9]+)"#,
            #"spotify:playlist:([A-Za-z0-9]+)"#,
        ]
        for pattern in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
               let match = regex.firstMatch(in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed)),
               let range = Range(match.range(at: 1), in: trimmed) {
                return String(trimmed[range])
            }
        }
        return nil
    }

    public static func fetchPublicPlaylist(_ linkOrURI: String, session: URLSession = .shared) async throws -> ParsedSpotifyPlaylist {
        guard let id = extractPlaylistId(linkOrURI),
              let url = URL(string: "https://open.spotify.com/embed/playlist/\(id)") else {
            throw SpotifyImportError("Enter a valid Spotify playlist link (open.spotify.com/playlist/… or spotify:playlist:…).")
        }
        var req = URLRequest(url: url)
        req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Mobile/15E148", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await session.data(for: req)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200...299).contains(code), let html = String(data: data, encoding: .utf8) else {
            throw SpotifyImportError("This Spotify playlist is private or unavailable. Export it as a CSV and use CSV Import instead.")
        }
        return try parseEmbedHTML(html, playlistId: id)
    }

    public static func parseEmbedHTML(_ html: String, playlistId: String) throws -> ParsedSpotifyPlaylist {
        let pattern = #"<script[^>]*id=["']__NEXT_DATA__["'][^>]*>(.*?)</script>"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]),
              let match = regex.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
              let range = Range(match.range(at: 1), in: html) else {
            throw SpotifyImportError("This Spotify playlist is private or unavailable. Export it as a CSV and use CSV Import instead.")
        }
        let jsonStr = String(html[range]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let data = jsonStr.data(using: .utf8),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let props = root["props"] as? [String: Any],
              let pageProps = props["pageProps"] as? [String: Any],
              let state = pageProps["state"] as? [String: Any],
              let innerData = state["data"] as? [String: Any],
              let entity = innerData["entity"] as? [String: Any] else {
            throw SpotifyImportError("This Spotify playlist is private or unavailable. Export it as a CSV and use CSV Import instead.")
        }

        let name = ((entity["name"] as? String) ?? (entity["title"] as? String) ?? "Spotify Playlist")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let totalCount = (entity["totalCount"] as? Int) ?? (entity["length"] as? Int)
        let coverUrl = (((entity["coverArt"] as? [String: Any])?["sources"] as? [[String: Any]])?.first?["url"] as? String)
            ?? ((entity["images"] as? [[String: Any]])?.first?["url"] as? String)

        guard let rawTracks = entity["trackList"] as? [[String: Any]] else {
            throw SpotifyImportError("No tracks found in this Spotify playlist. Export it as a CSV and use CSV Import instead.")
        }

        let tracks: [ImportTrack] = rawTracks.compactMap { item in
            let title = ((item["title"] as? String) ?? (item["name"] as? String) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty else { return nil }
            let artists: [String]
            if let subtitle = item["subtitle"] as? String {
                artists = subtitle.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            } else if let arr = item["artists"] as? [[String: Any]] {
                artists = arr.compactMap { ($0["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            } else {
                artists = []
            }
            let durationMs: Int64
            if let n = item["duration"] as? Int64 { durationMs = n }
            else if let n = item["duration"] as? Int { durationMs = Int64(n) }
            else if let n = item["durationMs"] as? Int64 { durationMs = n }
            else if let n = item["duration_ms"] as? Int64 { durationMs = n }
            else { durationMs = 0 }
            return ImportTrack(title: title, artists: artists, durationMs: durationMs)
        }

        guard !tracks.isEmpty else {
            throw SpotifyImportError("No playable tracks found in this Spotify playlist. Export it as a CSV and use CSV Import instead.")
        }

        return ParsedSpotifyPlaylist(id: playlistId, name: name, coverUrl: coverUrl, tracks: tracks, totalCount: totalCount)
    }
}

/** A song from another service's playlist, to be found on YouTube Music. */
public struct ImportTrack: Hashable, Sendable {
    public var title: String
    public var artists: [String]
    public var album: String?
    /** 0 when the source doesn't say. */
    public var durationMs: Int64

    public init(title: String, artists: [String], album: String? = nil, durationMs: Int64 = 0) {
        self.title = title
        self.artists = artists
        self.album = album
        self.durationMs = durationMs
    }
}

/**
 * A playlist exported as CSV: Exportify (every song of a Spotify playlist,
 * Liked Songs included), TuneMyMusic, Soundiiz and similar. Columns are
 * found by their header, so the exact layout doesn't matter. Same rules as
 * the Android app's PlaylistCsv.
 */
public enum PlaylistCsv {
    static let titleColumns = ["track name", "track", "title", "song name", "song", "name"]
    static let artistColumns = ["artist name(s)", "artist names", "artist name", "artists", "artist"]
    static let albumColumns = ["album name", "album"]
    static let durationColumns = ["duration (ms)", "duration_ms", "duration ms", "track duration (ms)"]

    /** The songs in [text]; empty when it has no recognisable title and artist columns. */
    public static func parse(_ text: String) -> [ImportTrack] {
        let rows = rows(text.hasPrefix("\u{FEFF}") ? String(text.dropFirst()) : text)
        guard rows.count >= 2 else { return [] }
        let header = rows[0].map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        func column(_ names: [String]) -> Int? { names.lazy.compactMap { header.firstIndex(of: $0) }.first }
        guard let title = column(titleColumns), let artist = column(artistColumns) else { return [] }
        let album = column(albumColumns)
        let duration = column(durationColumns)
        func cell(_ r: [String], _ i: Int?) -> String? {
            guard let i, i < r.count else { return nil }
            let v = r[i].trimmingCharacters(in: .whitespacesAndNewlines)
            return v.isEmpty ? nil : v
        }
        return rows.dropFirst().compactMap { r in
            guard let name = cell(r, title) else { return nil }
            let artists = (cell(r, artist) ?? "").replacingOccurrences(of: ";", with: ",")
                .split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            return ImportTrack(title: name, artists: artists, album: cell(r, album), durationMs: cell(r, duration).flatMap { Int64($0) } ?? 0)
        }
    }

    /** RFC 4180 rows: quoted fields may hold commas, doubled quotes and line breaks. */
    static func rows(_ text: String) -> [[String]] {
        // Unicode scalars, not Characters: Swift folds "\r\n" into one Character.
        let chars = Array(text.unicodeScalars)
        var out: [[String]] = []
        var row: [String] = []
        var field = String.UnicodeScalarView()
        var quoted = false
        func endRow() {
            row.append(String(field)); field = .init()
            if row.contains(where: { !$0.isEmpty }) { out.append(row) }
            row = []
        }
        var i = 0
        while i < chars.count {
            let c = chars[i]
            if quoted && c == "\"" && i + 1 < chars.count && chars[i + 1] == "\"" {
                field.append("\""); i += 1
            } else if c == "\"" {
                quoted.toggle()
            } else if !quoted && c == "," {
                row.append(String(field)); field = .init()
            } else if !quoted && (c == "\n" || c == "\r") {
                if c == "\r" && i + 1 < chars.count && chars[i + 1] == "\n" { i += 1 }
                endRow()
            } else {
                field.append(c)
            }
            i += 1
        }
        if !field.isEmpty || !row.isEmpty { endRow() }
        return out
    }
}

/** Finds an imported song on YouTube Music. Same rules as the Android app's PlaylistImport. */
public enum PlaylistMatch {
    /** The YouTube Music song for [track], or nil when nothing is close enough. */
    public static func match(_ track: ImportTrack) async throws -> Song? {
        let query = "\(track.title) \(track.artists.first ?? "")".trimmingCharacters(in: .whitespacesAndNewlines)
        let candidates = try await MusicRepository.searchSongs(query).compactMap { r -> Song? in
            switch r {
            case let .track(s), let .topTrack(s): return s
            case .browse: return nil
            }
        }
        return best(track, candidates)
    }

    /**
     * The candidate whose title and artist match [track], preferring one
     * whose length is within a few seconds. Nil when no title matches.
     */
    static func best(_ track: ImportTrack, _ candidates: [Song]) -> Song? {
        let wantTitle = key(track.title)
        let wantArtists = track.artists.map(key).filter { !$0.isEmpty }
        var pick: (song: Song, score: Int)?
        for song in candidates {
            let title = key(song.title)
            let artist = key(song.artist)
            var score = 0
            if title == wantTitle { score += 4 } else if title.contains(wantTitle) || wantTitle.contains(title) { score += 2 } else { continue }
            let sameArtist = wantArtists.contains { artist.contains($0) || $0.contains(artist) }
            if sameArtist { score += 3 }
            let off: Int64? = song.durationMs > 0 && track.durationMs > 0 ? abs(song.durationMs - track.durationMs) : nil
            // Credited to someone else: only the very same title and length will do.
            // Whole seconds on YouTube Music, so half a second more for the rounding.
            if !sameArtist && !isPlaceholderArtist(artist) && (title != wantTitle || off == nil || off! > 3_500) { continue }
            if let off, off <= 7_000 { score += 2 }
            // A title and the artist, or a title and the length.
            if score >= 5 && score > (pick?.score ?? -1) { pick = (song, score) }
        }
        guard var song = pick?.song else { return nil }
        // An upload credited to "Various Artists" or the like is still the song; show who sings it.
        if isPlaceholderArtist(key(song.artist)) && !track.artists.isEmpty {
            song.artist = track.artists.joined(separator: ", ")
            song.artistId = nil
        }
        return song
    }

    /** Lower-case letters and digits, with "(feat. …)", "- Remastered 2011" and similar taken off. */
    static func key(_ s: String) -> String {
        s.lowercased()
            .replacingOccurrences(of: #"\s*[(\[](?:feat|ft|with|from|remaster|live|radio edit|mono|stereo)[^)\]]*[)\]]"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\s+-\s+.*(?:remaster|version|edit|mix|live|mono|stereo).*$"#, with: "", options: .regularExpression)
            .filter { $0.isLetter || $0.isNumber }
    }

    /** "Various Artists", "VA", "Unknown Artist": an upload's stand-in for whoever sings. */
    static func isPlaceholderArtist(_ name: String) -> Bool {
        let key = name.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: #"\s*-\s*Topic$"#, with: "", options: [.regularExpression, .caseInsensitive])
            .lowercased().filter { $0.isLetter || $0.isNumber }
        return ["", "variousartist", "variousartists", "va", "unknownartist", "unknown", "artist"].contains(key)
    }
}
