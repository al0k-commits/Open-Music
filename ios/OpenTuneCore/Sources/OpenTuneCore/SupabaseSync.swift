import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/**
 * Supabase project coordinates (`SUPABASE_URL` and `SUPABASE_ANON_KEY`).
 * Never hardcoded: read from explicit overrides, environment variables,
 * Bundle Info.plist, or a local `supabase.json` config file.
 */
public struct SupabaseConfig: Codable, Hashable, Sendable {
    public var url: String
    public var anonKey: String

    public var normalizedUrl: String {
        url.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    public var isConfigured: Bool {
        normalizedUrl.hasPrefix("http") && !anonKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public init(url: String, anonKey: String) {
        self.url = url
        self.anonKey = anonKey
    }

    public static func resolve(
        overrideUrl: String? = nil,
        overrideAnonKey: String? = nil,
        localFile: URL? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        infoDictionary: [String: Any]? = Bundle.main.infoDictionary
    ) -> SupabaseConfig? {
        var fileConfig: SupabaseConfig?
        if let localFile, let data = try? Data(contentsOf: localFile) {
            fileConfig = try? JSONDecoder().decode(SupabaseConfig.self, from: data)
        }
        let url = firstNonBlank([
            overrideUrl,
            environment["SUPABASE_URL"],
            infoDictionary?["SUPABASE_URL"] as? String,
            fileConfig?.url,
        ])
        let key = firstNonBlank([
            overrideAnonKey,
            environment["SUPABASE_ANON_KEY"],
            infoDictionary?["SUPABASE_ANON_KEY"] as? String,
            fileConfig?.anonKey,
        ])
        guard let url, let key else { return nil }
        let cfg = SupabaseConfig(url: url, anonKey: key)
        return cfg.isConfigured ? cfg : nil
    }

    private static func firstNonBlank(_ candidates: [String?]) -> String? {
        for c in candidates {
            if let trimmed = c?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
                return trimmed
            }
        }
        return nil
    }
}

public struct SupabaseUser: Codable, Hashable, Sendable {
    public var id: String
    public var email: String?
    public var displayName: String?

    enum CodingKeys: String, CodingKey {
        case id
        case email
        case userMetadata = "user_metadata"
    }

    public init(id: String, email: String? = nil, displayName: String? = nil) {
        self.id = id
        self.email = email
        self.displayName = displayName
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        email = try c.decodeIfPresent(String.self, forKey: .email)
        if let meta = try? c.decodeIfPresent([String: MetadataValue].self, forKey: .userMetadata) {
            displayName = meta["display_name"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            if displayName?.isEmpty == true { displayName = nil }
        } else {
            displayName = nil
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encodeIfPresent(email, forKey: .email)
        if let displayName {
            try c.encode(["display_name": MetadataValue.string(displayName)], forKey: .userMetadata)
        }
    }

    private enum MetadataValue: Codable, Hashable {
        case string(String)
        case other

        var stringValue: String? {
            if case let .string(s) = self { return s }
            return nil
        }

        init(from decoder: Decoder) throws {
            let single = try decoder.singleValueContainer()
            if let s = try? single.decode(String.self) { self = .string(s) }
            else { self = .other }
        }

        func encode(to encoder: Encoder) throws {
            var single = encoder.singleValueContainer()
            if case let .string(s) = self { try single.encode(s) }
        }
    }
}

public struct SupabaseSession: Codable, Hashable, Sendable {
    public var accessToken: String
    public var refreshToken: String
    public var expiresAtEpochSec: Int64
    public var user: SupabaseUser

    enum CodingKeys: String, CodingKey {
        case accessToken = "access_token"
        case refreshToken = "refresh_token"
        case expiresAtEpochSec = "expires_at"
        case user
    }

    public init(accessToken: String, refreshToken: String, expiresAtEpochSec: Int64, user: SupabaseUser) {
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.expiresAtEpochSec = expiresAtEpochSec
        self.user = user
    }

    public func isExpired(nowEpochSec: Int64 = Int64(Date().timeIntervalSince1970), skewSec: Int64 = 60) -> Bool {
        expiresAtEpochSec > 0 && nowEpochSec + skewSec >= expiresAtEpochSec
    }
}

private struct AuthTokenResponse: Decodable {
    let accessToken: String?
    let refreshToken: String?
    let expiresIn: Int64?
    let expiresAt: Int64?
    let user: SupabaseUser?
    let msg: String?
    let errorDescription: String?
    let error: String?

    enum CodingKeys: String, CodingKey {
        case accessToken = "access_token"
        case refreshToken = "refresh_token"
        case expiresIn = "expires_in"
        case expiresAt = "expires_at"
        case user
        case msg
        case errorDescription = "error_description"
        case error
    }
}

public struct CloudPlaylist: Codable, Hashable, Sendable {
    public var id: String
    public var userId: String?
    public var name: String
    public var coverUrl: String?
    public var spotifyId: String?
    public var keepDownloaded: Bool
    public var position: Int
    public var updatedAt: Int64
    public var deleted: Bool

    enum CodingKeys: String, CodingKey {
        case id
        case userId = "user_id"
        case name
        case coverUrl = "cover_url"
        case spotifyId = "spotify_id"
        case keepDownloaded = "keep_downloaded"
        case position
        case updatedAt = "updated_at"
        case deleted
    }

    public init(
        id: String,
        userId: String? = nil,
        name: String,
        coverUrl: String? = nil,
        spotifyId: String? = nil,
        keepDownloaded: Bool = false,
        position: Int = 0,
        updatedAt: Int64 = 0,
        deleted: Bool = false
    ) {
        self.id = id
        self.userId = userId
        self.name = name
        self.coverUrl = coverUrl
        self.spotifyId = spotifyId
        self.keepDownloaded = keepDownloaded
        self.position = position
        self.updatedAt = updatedAt
        self.deleted = deleted
    }
}

public struct CloudPlaylistTrack: Codable, Hashable, Sendable {
    public var playlistId: String
    public var userId: String?
    public var videoId: String
    public var title: String
    public var artist: String
    public var thumbnailUrl: String?
    public var durationText: String?
    public var albumName: String?
    public var position: Int
    public var addedAt: Int64
    public var updatedAt: Int64

    enum CodingKeys: String, CodingKey {
        case playlistId = "playlist_id"
        case userId = "user_id"
        case videoId = "video_id"
        case title
        case artist
        case thumbnailUrl = "thumbnail_url"
        case durationText = "duration_text"
        case albumName = "album_name"
        case position
        case addedAt = "added_at"
        case updatedAt = "updated_at"
    }

    public init(
        playlistId: String,
        userId: String? = nil,
        videoId: String,
        title: String,
        artist: String,
        thumbnailUrl: String? = nil,
        durationText: String? = nil,
        albumName: String? = nil,
        position: Int = 0,
        addedAt: Int64 = 0,
        updatedAt: Int64 = 0
    ) {
        self.playlistId = playlistId
        self.userId = userId
        self.videoId = videoId
        self.title = title
        self.artist = artist
        self.thumbnailUrl = thumbnailUrl
        self.durationText = durationText
        self.albumName = albumName
        self.position = position
        self.addedAt = addedAt
        self.updatedAt = updatedAt
    }
}

public struct CloudLikedSong: Codable, Hashable, Sendable {
    public var userId: String?
    public var videoId: String
    public var title: String
    public var artist: String
    public var thumbnailUrl: String?
    public var durationText: String?
    public var albumName: String?
    public var likedAt: Int64
    public var updatedAt: Int64
    public var deleted: Bool

    enum CodingKeys: String, CodingKey {
        case userId = "user_id"
        case videoId = "video_id"
        case title
        case artist
        case thumbnailUrl = "thumbnail_url"
        case durationText = "duration_text"
        case albumName = "album_name"
        case likedAt = "liked_at"
        case updatedAt = "updated_at"
        case deleted
    }

    public init(
        userId: String? = nil,
        videoId: String,
        title: String,
        artist: String,
        thumbnailUrl: String? = nil,
        durationText: String? = nil,
        albumName: String? = nil,
        likedAt: Int64 = 0,
        updatedAt: Int64 = 0,
        deleted: Bool = false
    ) {
        self.userId = userId
        self.videoId = videoId
        self.title = title
        self.artist = artist
        self.thumbnailUrl = thumbnailUrl
        self.durationText = durationText
        self.albumName = albumName
        self.likedAt = likedAt
        self.updatedAt = updatedAt
        self.deleted = deleted
    }
}

public struct CloudUserProfile: Codable, Hashable, Sendable {
    public var userId: String?
    public var displayName: String?
    public var avatarUrl: String?
    public var updatedAt: String?

    enum CodingKeys: String, CodingKey {
        case userId = "user_id"
        case displayName = "display_name"
        case avatarUrl = "avatar_url"
        case updatedAt = "updated_at"
    }

    public init(userId: String? = nil, displayName: String? = nil, avatarUrl: String? = nil, updatedAt: String? = nil) {
        self.userId = userId
        self.displayName = displayName
        self.avatarUrl = avatarUrl
        self.updatedAt = updatedAt
    }
}

public struct CloudSettingsPayload: Codable, Hashable, Sendable {
    public var themeMode: String?
    public var accentColor: Int64?
    public var layout: String?
    public var audioQuality: String?
    public var lyricsSourceOrder: [String]?
    public var lyricsSynced: Bool?
    public var updatedAtMs: Int64

    enum CodingKeys: String, CodingKey {
        case themeMode = "theme_mode"
        case accentColor = "accent_color"
        case layout
        case audioQuality = "audio_quality"
        case lyricsSourceOrder = "lyrics_source_order"
        case lyricsSynced = "lyrics_synced"
        case updatedAtMs = "updated_at_ms"
    }

    public init(
        themeMode: String? = nil,
        accentColor: Int64? = nil,
        layout: String? = nil,
        audioQuality: String? = nil,
        lyricsSourceOrder: [String]? = nil,
        lyricsSynced: Bool? = nil,
        updatedAtMs: Int64 = 0
    ) {
        self.themeMode = themeMode
        self.accentColor = accentColor
        self.layout = layout
        self.audioQuality = audioQuality
        self.lyricsSourceOrder = lyricsSourceOrder
        self.lyricsSynced = lyricsSynced
        self.updatedAtMs = updatedAtMs
    }
}

public struct CloudUserSettings: Codable, Hashable, Sendable {
    public var userId: String?
    public var settingsJson: CloudSettingsPayload
    public var updatedAt: String?

    enum CodingKeys: String, CodingKey {
        case userId = "user_id"
        case settingsJson = "settings_json"
        case updatedAt = "updated_at"
    }

    public init(userId: String? = nil, settingsJson: CloudSettingsPayload, updatedAt: String? = nil) {
        self.userId = userId
        self.settingsJson = settingsJson
        self.updatedAt = updatedAt
    }
}

public struct CloudPlayHistoryEntry: Codable, Hashable, Sendable {
    public var id: String?
    public var userId: String?
    public var trackId: String
    public var title: String
    public var artist: String
    public var album: String?
    public var thumbnailUrl: String?
    public var durationMs: Int64?
    public var playedAt: String

    enum CodingKeys: String, CodingKey {
        case id
        case userId = "user_id"
        case trackId = "track_id"
        case title
        case artist
        case album
        case thumbnailUrl = "thumbnail_url"
        case durationMs = "duration_ms"
        case playedAt = "played_at"
    }

    public init(
        id: String? = nil,
        userId: String? = nil,
        trackId: String,
        title: String,
        artist: String,
        album: String? = nil,
        thumbnailUrl: String? = nil,
        durationMs: Int64? = nil,
        playedAt: String
    ) {
        self.id = id
        self.userId = userId
        self.trackId = trackId
        self.title = title
        self.artist = artist
        self.album = album
        self.thumbnailUrl = thumbnailUrl
        self.durationMs = durationMs
        self.playedAt = playedAt
    }
}

public struct CloudLibrarySnapshot: Sendable {
    public var playlists: [CloudPlaylist]
    public var tracks: [CloudPlaylistTrack]
    public var likedSongs: [CloudLikedSong]
    public var profile: CloudUserProfile?
    public var settings: CloudUserSettings?
    public var playHistory: [CloudPlayHistoryEntry]

    public init(
        playlists: [CloudPlaylist] = [],
        tracks: [CloudPlaylistTrack] = [],
        likedSongs: [CloudLikedSong] = [],
        profile: CloudUserProfile? = nil,
        settings: CloudUserSettings? = nil,
        playHistory: [CloudPlayHistoryEntry] = []
    ) {
        self.playlists = playlists
        self.tracks = tracks
        self.likedSongs = likedSongs
        self.profile = profile
        self.settings = settings
        self.playHistory = playHistory
    }
}

public enum CloudRealtimeEvent: Sendable {
    case playlistChanged(eventType: String, record: CloudPlaylist?)
    case trackChanged(eventType: String, record: CloudPlaylistTrack?, oldPlaylistId: String?, oldVideoId: String?)
    case likedChanged(eventType: String, record: CloudLikedSong?)
    case profileChanged(eventType: String, record: CloudUserProfile?)
    case settingsChanged(eventType: String, record: CloudUserSettings?)
    case historyChanged(eventType: String, record: CloudPlayHistoryEntry?)
}

public struct SupabaseError: Error, LocalizedError, Sendable {
    public let statusCode: Int
    public let message: String
    public var errorDescription: String? { "Supabase (\(statusCode)): \(message)" }

    public init(statusCode: Int, message: String) {
        self.statusCode = statusCode
        self.message = message
    }
}

/** The message shown for a wrong, used or expired 6-digit code. */
public let invalidCodeMessage = "Invalid or expired code. Double-check the 6-digit code or tap Resend."

/** The account exists but its email was never confirmed: the app asks for the code. */
public struct EmailNotConfirmedError: Error, LocalizedError, Sendable {
    public let email: String
    public var errorDescription: String? { "Email not confirmed" }
    public init(email: String) { self.email = email }
}

/** What a sign-up gave back: a session, or a mailed code still to enter. */
public enum SignUpOutcome: Sendable {
    case signedIn(SupabaseSession)
    case needsEmailConfirmation(email: String)
}

public final class SupabaseSyncClient: @unchecked Sendable {
    public let config: SupabaseConfig
    private let session: URLSession
    private let decoder = JSONDecoder()
    private let encoder = JSONEncoder()

    public init(config: SupabaseConfig, urlSession: URLSession = .shared) {
        self.config = config
        self.session = urlSession
    }

    // MARK: Auth

    public func signIn(email: String, password: String) async throws -> SupabaseSession {
        let payload = try JSONSerialization.data(withJSONObject: [
            "email": email.trimmingCharacters(in: .whitespacesAndNewlines),
            "password": password,
        ])
        let (data, code) = try await request("POST", path: "/auth/v1/token?grant_type=password", body: payload)
        // A real account whose email was never confirmed: ask for the code
        // rather than calling this a wrong password.
        if !(200...299).contains(code), looksUnconfirmed(data) {
            throw EmailNotConfirmedError(email: email.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return try parseSession(data: data, code: code)
    }

    public func signUp(email: String, password: String, displayName: String? = nil) async throws -> SignUpOutcome {
        let cleanEmail = email.trimmingCharacters(in: .whitespacesAndNewlines)
        var obj: [String: Any] = [
            "email": cleanEmail,
            "password": password,
        ]
        if let clean = displayName?.trimmingCharacters(in: .whitespacesAndNewlines), !clean.isEmpty {
            obj["data"] = ["display_name": clean]
        }
        let payload = try JSONSerialization.data(withJSONObject: obj)
        let (data, code) = try await request("POST", path: "/auth/v1/signup", body: payload)
        guard (200...299).contains(code) else {
            throw SupabaseError(statusCode: code, message: extractError(data))
        }
        let parsed = try decoder.decode(AuthTokenResponse.self, from: data)
        guard let access = parsed.accessToken, let refresh = parsed.refreshToken else {
            // "Confirm email" is on: Supabase mailed a 6-digit code instead of
            // handing back a session.
            return .needsEmailConfirmation(email: parsed.user?.email ?? cleanEmail)
        }
        guard let user = parsed.user else {
            throw SupabaseError(statusCode: code, message: "Missing user")
        }
        let exp = parsed.expiresAt ?? (Int64(Date().timeIntervalSince1970) + (parsed.expiresIn ?? 3600))
        return .signedIn(SupabaseSession(accessToken: access, refreshToken: refresh, expiresAtEpochSec: exp, user: user))
    }

    /**
     * Confirms a sign-up with the 6-digit code Supabase emailed, and signs in.
     * Throws [SupabaseError] with a plain message when the code is wrong.
     */
    public func verifyEmailOtp(email: String, code: String) async throws -> SupabaseSession {
        let cleanEmail = email.trimmingCharacters(in: .whitespacesAndNewlines)
        let token = code.filter(\.isNumber)
        guard (4...10).contains(token.count) else {
            throw SupabaseError(statusCode: 400, message: invalidCodeMessage)
        }
        var (data, status) = try await verifyRequest(email: cleanEmail, token: token, type: "signup")
        // Some projects record a sign-up's code as "email" rather than "signup".
        if !(200...299).contains(status), (400...422).contains(status) {
            let retried = try await verifyRequest(email: cleanEmail, token: token, type: "email")
            if (200...299).contains(retried.1) || retried.1 < 500 {
                data = retried.0
                status = retried.1
            }
        }
        guard (200...299).contains(status) else {
            let message = (400...499).contains(status) ? invalidCodeMessage : extractError(data)
            throw SupabaseError(statusCode: status, message: message)
        }
        guard let parsed = try? decoder.decode(AuthTokenResponse.self, from: data),
              let access = parsed.accessToken, let refresh = parsed.refreshToken, let user = parsed.user
        else {
            throw SupabaseError(statusCode: status, message: invalidCodeMessage)
        }
        let exp = parsed.expiresAt ?? (Int64(Date().timeIntervalSince1970) + (parsed.expiresIn ?? 3600))
        return SupabaseSession(accessToken: access, refreshToken: refresh, expiresAtEpochSec: exp, user: user)
    }

    /** Sends a fresh sign-up code to [email]. */
    public func resendSignUpOtp(email: String) async throws {
        let payload = try JSONSerialization.data(withJSONObject: [
            "email": email.trimmingCharacters(in: .whitespacesAndNewlines),
            "type": "signup",
        ])
        let (data, code) = try await request("POST", path: "/auth/v1/resend", body: payload)
        try requireSuccess(code, data: data)
    }

    private func verifyRequest(email: String, token: String, type: String) async throws -> (Data, Int) {
        let payload = try JSONSerialization.data(withJSONObject: [
            "email": email,
            "token": token,
            "type": type,
        ])
        return try await request("POST", path: "/auth/v1/verify", body: payload)
    }

    /** Whether an auth error says the address exists but was never confirmed. */
    private func looksUnconfirmed(_ data: Data) -> Bool {
        let text = String(data: data, encoding: .utf8) ?? ""
        return text.localizedCaseInsensitiveContains("email_not_confirmed")
            || text.localizedCaseInsensitiveContains("email not confirmed")
            || text.localizedCaseInsensitiveContains("email_not_verified")
    }

    public func refreshSession(_ refreshToken: String) async throws -> SupabaseSession {
        let payload = try JSONSerialization.data(withJSONObject: ["refresh_token": refreshToken])
        let (data, code) = try await request("POST", path: "/auth/v1/token?grant_type=refresh_token", body: payload)
        return try parseSession(data: data, code: code)
    }

    public func ensureValidSession(_ auth: SupabaseSession) async throws -> SupabaseSession {
        auth.isExpired() ? try await refreshSession(auth.refreshToken) : auth
    }

    // MARK: PostgREST

    public func fetchSnapshot(auth: SupabaseSession) async throws -> CloudLibrarySnapshot {
        let uid = encode(auth.user.id)
        async let playlistsReq = request("GET", path: "/rest/v1/playlists?user_id=eq.\(uid)&select=*&order=position.asc", auth: auth)
        async let tracksReq = request("GET", path: "/rest/v1/playlist_tracks?user_id=eq.\(uid)&select=*&order=position.asc", auth: auth)
        async let likedReq = request("GET", path: "/rest/v1/liked_songs?user_id=eq.\(uid)&select=*&order=liked_at.desc", auth: auth)
        async let profileReq = try? request("GET", path: "/rest/v1/user_profiles?user_id=eq.\(uid)&select=*&limit=1", auth: auth)
        async let settingsReq = try? request("GET", path: "/rest/v1/user_settings?user_id=eq.\(uid)&select=*&limit=1", auth: auth)
        async let historyReq = try? request("GET", path: "/rest/v1/play_history?user_id=eq.\(uid)&select=*&order=played_at.desc&limit=500", auth: auth)

        let (pData, pCode) = try await playlistsReq
        let (tData, tCode) = try await tracksReq
        let (lData, lCode) = try await likedReq

        try requireSuccess(pCode, data: pData)
        try requireSuccess(tCode, data: tData)
        try requireSuccess(lCode, data: lData)

        let profile: CloudUserProfile? = if let (d, c) = await profileReq, (200...299).contains(c) {
            try? decoder.decode([CloudUserProfile].self, from: d).first
        } else { nil }
        let settings: CloudUserSettings? = if let (d, c) = await settingsReq, (200...299).contains(c) {
            try? decoder.decode([CloudUserSettings].self, from: d).first
        } else { nil }
        let playHistory: [CloudPlayHistoryEntry] = if let (d, c) = await historyReq, (200...299).contains(c) {
            (try? decoder.decode([CloudPlayHistoryEntry].self, from: d)) ?? []
        } else { [] }

        return CloudLibrarySnapshot(
            playlists: try decoder.decode([CloudPlaylist].self, from: pData),
            tracks: try decoder.decode([CloudPlaylistTrack].self, from: tData),
            likedSongs: try decoder.decode([CloudLikedSong].self, from: lData),
            profile: profile,
            settings: settings,
            playHistory: playHistory
        )
    }

    public func upsertPlaylist(auth: SupabaseSession, playlist: CloudPlaylist) async throws {
        var row = playlist
        row.userId = auth.user.id
        let body = try encoder.encode([row])
        let (data, code) = try await request(
            "POST",
            path: "/rest/v1/playlists?on_conflict=user_id,id",
            auth: auth,
            prefer: "resolution=merge-duplicates,return=minimal",
            body: body
        )
        try requireSuccess(code, data: data)
    }

    public func softDeletePlaylist(auth: SupabaseSession, playlistId: String, updatedAt: Int64) async throws {
        let body = try JSONSerialization.data(withJSONObject: ["deleted": true, "updated_at": updatedAt])
        let (data, code) = try await request(
            "PATCH",
            path: "/rest/v1/playlists?user_id=eq.\(encode(auth.user.id))&id=eq.\(encode(playlistId))",
            auth: auth,
            prefer: "return=minimal",
            body: body
        )
        try requireSuccess(code, data: data)
    }

    public func upsertPlaylistTracks(auth: SupabaseSession, tracks: [CloudPlaylistTrack]) async throws {
        guard !tracks.isEmpty else { return }
        let rows = tracks.map { t -> CloudPlaylistTrack in
            var copy = t
            copy.userId = auth.user.id
            return copy
        }
        let body = try encoder.encode(rows)
        let (data, code) = try await request(
            "POST",
            path: "/rest/v1/playlist_tracks?on_conflict=user_id,playlist_id,video_id",
            auth: auth,
            prefer: "resolution=merge-duplicates,return=minimal",
            body: body
        )
        try requireSuccess(code, data: data)
    }

    public func deletePlaylistTrack(auth: SupabaseSession, playlistId: String, videoId: String) async throws {
        let (data, code) = try await request(
            "DELETE",
            path: "/rest/v1/playlist_tracks?user_id=eq.\(encode(auth.user.id))&playlist_id=eq.\(encode(playlistId))&video_id=eq.\(encode(videoId))",
            auth: auth,
            prefer: "return=minimal"
        )
        try requireSuccess(code, data: data)
    }

    public func upsertLikedSong(auth: SupabaseSession, liked: CloudLikedSong) async throws {
        var row = liked
        row.userId = auth.user.id
        let body = try encoder.encode([row])
        let (data, code) = try await request(
            "POST",
            path: "/rest/v1/liked_songs?on_conflict=user_id,video_id",
            auth: auth,
            prefer: "resolution=merge-duplicates,return=minimal",
            body: body
        )
        try requireSuccess(code, data: data)
    }

    public func softDeleteLikedSong(auth: SupabaseSession, videoId: String, updatedAt: Int64) async throws {
        let body = try JSONSerialization.data(withJSONObject: ["deleted": true, "updated_at": updatedAt])
        let (data, code) = try await request(
            "PATCH",
            path: "/rest/v1/liked_songs?user_id=eq.\(encode(auth.user.id))&video_id=eq.\(encode(videoId))",
            auth: auth,
            prefer: "return=minimal",
            body: body
        )
        try requireSuccess(code, data: data)
    }

    public func upsertProfile(auth: SupabaseSession, displayName: String?, avatarUrl: String? = nil) async throws {
        let row = CloudUserProfile(
            userId: auth.user.id,
            displayName: displayName?.trimmingCharacters(in: .whitespacesAndNewlines),
            avatarUrl: avatarUrl
        )
        let body = try encoder.encode([row])
        let (data, code) = try await request(
            "POST",
            path: "/rest/v1/user_profiles?on_conflict=user_id",
            auth: auth,
            prefer: "resolution=merge-duplicates,return=minimal",
            body: body
        )
        try requireSuccess(code, data: data)
    }

    public func upsertSettings(auth: SupabaseSession, settings: CloudSettingsPayload) async throws {
        let row = CloudUserSettings(userId: auth.user.id, settingsJson: settings)
        let body = try encoder.encode([row])
        let (data, code) = try await request(
            "POST",
            path: "/rest/v1/user_settings?on_conflict=user_id",
            auth: auth,
            prefer: "resolution=merge-duplicates,return=minimal",
            body: body
        )
        try requireSuccess(code, data: data)
    }

    public func upsertPlayHistory(auth: SupabaseSession, entries: [CloudPlayHistoryEntry]) async throws {
        guard !entries.isEmpty else { return }
        let rows = entries.prefix(500).map { e -> CloudPlayHistoryEntry in
            var copy = e
            copy.id = nil
            copy.userId = auth.user.id
            return copy
        }
        let body = try encoder.encode(rows)
        let (data, code) = try await request(
            "POST",
            path: "/rest/v1/play_history?on_conflict=user_id,track_id,played_at",
            auth: auth,
            prefer: "resolution=ignore-duplicates,return=minimal",
            body: body
        )
        try requireSuccess(code, data: data)
    }

    // MARK: Realtime (Darwin only; Linux swift test skips WebSocket)

    public final class RealtimeHandle: @unchecked Sendable {
        private let cancelAction: () -> Void
        init(_ cancelAction: @escaping () -> Void) { self.cancelAction = cancelAction }
        public func close() { cancelAction() }
    }

    public func connectRealtime(
        auth: SupabaseSession,
        onEvent: @escaping @Sendable (CloudRealtimeEvent) -> Void,
        onStateChanged: @escaping @Sendable (Bool) -> Void = { _ in }
    ) -> RealtimeHandle {
        #if canImport(Darwin)
        let wsBase = config.normalizedUrl
            .replacingOccurrences(of: "https://", with: "wss://")
            .replacingOccurrences(of: "http://", with: "ws://")
        guard let url = URL(string: "\(wsBase)/realtime/v1/websocket?apikey=\(encode(config.anonKey))&vsn=1.0.0") else {
            onStateChanged(false)
            return RealtimeHandle {}
        }
        var req = URLRequest(url: url)
        req.setValue(config.anonKey, forHTTPHeaderField: "apikey")
        let ws = session.webSocketTask(with: req)
        ws.resume()

        let task = Task {
            if let join = buildJoinPayload(userId: auth.user.id, accessToken: auth.accessToken, ref: "1") {
                try? await ws.send(.string(join))
                onStateChanged(true)
            }
            let heartbeat = Task {
                var ref = 2
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 25_000_000_000)
                    let hb = "{\"topic\":\"phoenix\",\"event\":\"heartbeat\",\"payload\":{},\"ref\":\"\(ref)\"}"
                    ref += 1
                    try? await ws.send(.string(hb))
                }
            }
            defer {
                heartbeat.cancel()
                onStateChanged(false)
            }
            while !Task.isCancelled {
                do {
                    let msg = try await ws.receive()
                    if case let .string(text) = msg, let ev = parseRealtimeEvent(text) {
                        onEvent(ev)
                    }
                } catch {
                    break
                }
            }
        }
        return RealtimeHandle {
            task.cancel()
            ws.cancel(with: .normalClosure, reason: nil)
        }
        #else
        onStateChanged(false)
        return RealtimeHandle {}
        #endif
    }

    public func buildJoinPayload(userId: String, accessToken: String, ref: String) -> String? {
        let filter = "user_id=eq.\(userId)"
        let changes: [[String: String]] = ["playlists", "playlist_tracks", "liked_songs", "user_profiles", "user_settings", "play_history"].map { table in
            ["event": "*", "schema": "public", "table": table, "filter": filter]
        }
        let obj: [String: Any] = [
            "topic": "realtime:public:cloud-sync",
            "event": "phx_join",
            "payload": [
                "config": ["postgres_changes": changes],
                "access_token": accessToken,
            ],
            "ref": ref,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: obj) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    public func parseRealtimeEvent(_ raw: String) -> CloudRealtimeEvent? {
        guard let data = raw.data(using: .utf8),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              (root["event"] as? String) == "postgres_changes",
              let payload = root["payload"] as? [String: Any],
              let inner = payload["data"] as? [String: Any],
              let table = inner["table"] as? String,
              let eventType = inner["type"] as? String
        else { return nil }

        func decodeRecord<T: Decodable>(_ type: T.Type, from key: String) -> T? {
            guard let dict = inner[key] as? [String: Any],
                  let d = try? JSONSerialization.data(withJSONObject: dict)
            else { return nil }
            return try? decoder.decode(type, from: d)
        }

        switch table {
        case "playlists":
            return .playlistChanged(eventType: eventType, record: decodeRecord(CloudPlaylist.self, from: "record"))
        case "playlist_tracks":
            let old = inner["old_record"] as? [String: Any]
            return .trackChanged(
                eventType: eventType,
                record: decodeRecord(CloudPlaylistTrack.self, from: "record"),
                oldPlaylistId: old?["playlist_id"] as? String,
                oldVideoId: old?["video_id"] as? String
            )
        case "liked_songs":
            return .likedChanged(eventType: eventType, record: decodeRecord(CloudLikedSong.self, from: "record"))
        case "user_profiles":
            return .profileChanged(eventType: eventType, record: decodeRecord(CloudUserProfile.self, from: "record"))
        case "user_settings":
            return .settingsChanged(eventType: eventType, record: decodeRecord(CloudUserSettings.self, from: "record"))
        case "play_history":
            return .historyChanged(eventType: eventType, record: decodeRecord(CloudPlayHistoryEntry.self, from: "record"))
        default:
            return nil
        }
    }

    // MARK: HTTP helpers

    private func request(
        _ method: String,
        path: String,
        auth: SupabaseSession? = nil,
        prefer: String? = nil,
        body: Data? = nil
    ) async throws -> (Data, Int) {
        guard let url = URL(string: config.normalizedUrl + path) else {
            throw SupabaseError(statusCode: 0, message: "Invalid Supabase URL")
        }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue(config.anonKey, forHTTPHeaderField: "apikey")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let auth { req.setValue("Bearer \(auth.accessToken)", forHTTPHeaderField: "Authorization") }
        if let prefer { req.setValue(prefer, forHTTPHeaderField: "Prefer") }
        req.httpBody = body
        let (data, response) = try await session.data(for: req)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        return (data, code)
    }

    private func parseSession(data: Data, code: Int) throws -> SupabaseSession {
        try requireSuccess(code, data: data)
        let parsed = try decoder.decode(AuthTokenResponse.self, from: data)
        guard let access = parsed.accessToken, let refresh = parsed.refreshToken, let user = parsed.user else {
            throw SupabaseError(statusCode: code, message: "Incomplete session response")
        }
        let exp = parsed.expiresAt ?? (Int64(Date().timeIntervalSince1970) + (parsed.expiresIn ?? 3600))
        return SupabaseSession(accessToken: access, refreshToken: refresh, expiresAtEpochSec: exp, user: user)
    }

    private func requireSuccess(_ code: Int, data: Data) throws {
        guard (200...299).contains(code) else {
            throw SupabaseError(statusCode: code, message: extractError(data))
        }
    }

    private func extractError(_ data: Data) -> String {
        if let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            if let v = obj["error_description"] as? String { return v }
            if let v = obj["msg"] as? String { return v }
            if let v = obj["message"] as? String { return v }
            if let v = obj["error"] as? String { return v }
        }
        return String(data: data, encoding: .utf8) ?? "Supabase error"
    }

    private func encode(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? value
    }
}
