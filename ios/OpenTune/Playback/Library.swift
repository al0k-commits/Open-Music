import Foundation
import OpenTuneCore

/** Likes, playlists, saved albums, downloads and history for the screens, on top of the core's store. */
@MainActor
final class Library: ObservableObject {
    @Published private(set) var liked: [Song] = []
    @Published private(set) var recent: [Song] = []
    @Published private(set) var historyCount = 0
    @Published private(set) var playlists: [LocalPlaylist] = []
    @Published private(set) var saved: [SavedCollection] = []
    @Published private(set) var downloads: [DownloadedSong] = []
    @Published private(set) var searches: [String] = []
    /** Songs being saved now, with how far along each is, 0 to 1. */
    @Published private(set) var downloading: [String: Double] = [:]
    /** The last download that failed, for a message. */
    @Published var downloadError: String?
    /** "OK to All": no more failure alerts until the downloads under way are done. */
    var muteDownloadErrors = false

    @Published private(set) var cloudConfigured = false
    @Published private(set) var cloudSignedIn = false
    @Published private(set) var cloudEmail: String?
    @Published private(set) var cloudDisplayName: String?
    @Published private(set) var cloudSyncing = false
    @Published private(set) var cloudRealtimeConnected = false
    @Published private(set) var cloudError: String?
    /** Waiting for the 6-digit code Supabase emailed at sign-up. */
    @Published private(set) var cloudNeedsOtp = false
    @Published private(set) var cloudPendingEmail: String?

    private let store: LibraryStore
    private var downloadTasks: [String: Task<Void, Never>] = [:]
    private var waiting: [Song] = []
    private var cloudClient: SupabaseSyncClient?
    private var cloudSession: SupabaseSession?
    private var realtimeHandle: SupabaseSyncClient.RealtimeHandle?
    /** The playlist names Siri was last told about, so only a real change asks again. */
    private var shortcutPlaylists = ""

    /** Where the library and what the recommendations keep on the phone are stored. */
    nonisolated static var folder: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let preferred = base.appendingPathComponent("OpenMusic")
        let legacy = base.appendingPathComponent("OpenTune")
        if !FileManager.default.fileExists(atPath: preferred.path), FileManager.default.fileExists(atPath: legacy.path) {
            return legacy
        }
        return preferred
    }

    init() {
        store = LibraryStore(directory: Self.folder)
        refresh()
        loadCloudState()
        if cloudClient != nil && cloudSession != nil {
            Task { await syncCloudNow() }
        }
    }

    func isLiked(_ song: Song) -> Bool { liked.contains { $0.videoId == song.videoId } }

    func toggleLike(_ song: Song) {
        let nowLiked = store.toggleLike(song)
        refresh()
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        Task {
            await withCloudSession { client, auth in
                if nowLiked {
                    try await client.upsertLikedSong(auth: auth, liked: CloudLikedSong(
                        videoId: song.videoId, title: song.title, artist: song.artist,
                        thumbnailUrl: song.thumbnailUrl, durationText: song.durationText,
                        albumName: song.albumName, likedAt: now, updatedAt: now, deleted: false
                    ))
                } else {
                    try await client.softDeleteLikedSong(auth: auth, videoId: song.videoId, updatedAt: now)
                }
            }
        }
    }

    func recordPlay(_ song: Song) {
        store.recordPlay(song)
        refresh()
    }

    func clearHistory() {
        store.clearHistory()
        refresh()
    }

    var history: [PlayRecord] { store.history }

    /** Every listen, skips included, newest first: what the recommendations learn from. */
    var listens: [PlayRecord] { store.listens }

    /**
     * A listen that began at [startedAt] ended after [listenedMs]: kept with its
     * history record, or as a skip. Nothing on screen changes, so no refresh.
     */
    func finishListen(_ song: Song, startedAt: Date, listenedMs: Int64) {
        store.finishListen(song, startedAt: startedAt, listenedMs: listenedMs, skipUnderMs: ListeningSession.skipMs)
    }

    // MARK: Playlists

    @discardableResult
    func createPlaylist(_ name: String, with song: Song? = nil) -> String {
        let id = store.createPlaylist(name)
        if let song { store.addToPlaylist(id, song) }
        refresh()
        if let p = playlist(id) { pushPlaylist(p, position: 0) }
        return id
    }

    /** A new playlist holding [songs], saved in one write; its id is returned. */
    func createPlaylist(_ name: String, songs: [Song]) -> String {
        let id = store.createPlaylist(name)
        store.addAllToPlaylist(id, songs)
        refresh()
        if let p = playlist(id) { pushPlaylist(p, position: 0) }
        return id
    }

    func renamePlaylist(_ id: String, to name: String) {
        store.renamePlaylist(id, to: name)
        refresh()
        if let p = playlist(id) { pushPlaylist(p, position: playlists.firstIndex(where: { $0.id == id }) ?? 0) }
    }

    func setKeepDownloaded(_ id: String, _ enabled: Bool) {
        store.setKeepDownloaded(id, enabled)
        refresh()
        if let p = playlist(id) {
            pushPlaylist(p, position: playlists.firstIndex(where: { $0.id == id }) ?? 0)
            if enabled { downloadAll(p.songs) }
        }
    }

    func deletePlaylist(_ id: String) {
        store.deletePlaylist(id)
        refresh()
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        Task { await withCloudSession { client, auth in try await client.softDeletePlaylist(auth: auth, playlistId: id, updatedAt: now) } }
    }

    @discardableResult
    func add(_ song: Song, to playlist: String) -> Bool {
        let added = store.addToPlaylist(playlist, song)
        refresh()
        if added, let p = self.playlist(playlist) {
            pushPlaylist(p, position: playlists.firstIndex(where: { $0.id == playlist }) ?? 0)
            if p.keepDownloaded { download(song) }
        }
        return added
    }

    func remove(_ videoId: String, from playlist: String) {
        store.removeFromPlaylist(playlist, videoId: videoId)
        refresh()
        Task { await withCloudSession { client, auth in try await client.deletePlaylistTrack(auth: auth, playlistId: playlist, videoId: videoId) } }
    }

    func reorder(_ playlist: String, _ songs: [Song]) {
        store.reorderPlaylist(playlist, songs)
        refresh()
        if let p = self.playlist(playlist) { pushPlaylist(p, position: playlists.firstIndex(where: { $0.id == playlist }) ?? 0) }
    }

    // MARK: Cloud Sync (Supabase)

    private var cloudConfigFile: URL { Self.folder.appendingPathComponent("supabase.json") }
    private var cloudSessionFile: URL { Self.folder.appendingPathComponent("supabase-session.json") }

    /// The Supabase project cloud sync runs on; Listen Together rides the same
    /// Realtime server, so it's off until this is set up.
    var supabase: SupabaseConfig? {
        SupabaseConfig.resolve(localFile: cloudConfigFile)
    }

    private func loadCloudState() {
        let cfg = SupabaseConfig.resolve(localFile: cloudConfigFile)
        cloudClient = cfg.map { SupabaseSyncClient(config: $0) }
        if let data = try? Data(contentsOf: cloudSessionFile),
           let s = try? JSONDecoder().decode(SupabaseSession.self, from: data) {
            cloudSession = s
        }
        cloudConfigured = cfg != nil
        cloudSignedIn = cloudSession != nil
        cloudEmail = cloudSession?.user.email
        cloudDisplayName = cloudSession?.user.displayName ?? UserDefaults.standard.string(forKey: "cloud.displayName")
    }

    func configureCloudSync(url: String, anonKey: String) {
        let cfg = SupabaseConfig(url: url, anonKey: anonKey)
        if let data = try? JSONEncoder().encode(cfg) {
            try? FileManager.default.createDirectory(at: Self.folder, withIntermediateDirectories: true)
            try? data.write(to: cloudConfigFile)
        }
        loadCloudState()
    }

    func signInCloud(email: String, password: String) async -> Result<Bool, Error> {
        guard let client = cloudClient else {
            let err = SupabaseError(statusCode: 0, message: "Configure SUPABASE_URL and SUPABASE_ANON_KEY first")
            cloudError = err.localizedDescription
            return .failure(err)
        }
        do {
            let s = try await client.signIn(email: email, password: password)
            saveCloudSession(s)
            cloudError = nil
            cloudNeedsOtp = false
            cloudPendingEmail = nil
            await syncCloudNow()
            return .success(true)
        } catch let unconfirmed as EmailNotConfirmedError {
            // The account is real, its email just isn't confirmed: go on to
            // the 6-digit code instead of calling this a wrong password.
            cloudNeedsOtp = true
            cloudPendingEmail = unconfirmed.email
            cloudEmail = unconfirmed.email
            cloudError = nil
            return .success(false)
        } catch {
            cloudError = error.localizedDescription
            return .failure(error)
        }
    }

    func signUpCloud(email: String, password: String, displayName: String? = nil) async -> Result<Bool, Error> {
        guard let client = cloudClient else {
            let err = SupabaseError(statusCode: 0, message: "Configure SUPABASE_URL and SUPABASE_ANON_KEY first")
            cloudError = err.localizedDescription
            return .failure(err)
        }
        let cleanName = displayName?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let cleanName, !cleanName.isEmpty {
            UserDefaults.standard.set(cleanName, forKey: "cloud.displayName")
            cloudDisplayName = cleanName
        }
        do {
            switch try await client.signUp(email: email, password: password, displayName: cleanName) {
            case let .signedIn(s):
                saveCloudSession(s)
                cloudError = nil
                cloudNeedsOtp = false
                cloudPendingEmail = nil
                if let name = cleanName ?? s.user.displayName {
                    try? await client.upsertProfile(auth: authSession(s), displayName: name)
                }
                await syncCloudNow()
                return .success(true)
            case let .needsEmailConfirmation(pending):
                cloudNeedsOtp = true
                cloudPendingEmail = pending
                cloudEmail = pending
                cloudError = nil
                return .success(false)
            }
        } catch {
            cloudError = error.localizedDescription
            return .failure(error)
        }
    }

    /** Confirms a sign-up with the code Supabase emailed, and signs in. */
    func verifyCloudOTP(email: String, code: String) async -> Result<Void, Error> {
        guard let client = cloudClient else {
            let err = SupabaseError(statusCode: 0, message: "Configure SUPABASE_URL and SUPABASE_ANON_KEY first")
            cloudError = err.localizedDescription
            return .failure(err)
        }
        do {
            let s = try await client.verifyEmailOtp(email: email, code: code)
            saveCloudSession(s)
            if let name = UserDefaults.standard.string(forKey: "cloud.displayName") ?? s.user.displayName {
                try? await client.upsertProfile(auth: authSession(s), displayName: name)
            }
            cloudError = nil
            cloudNeedsOtp = false
            cloudPendingEmail = nil
            await syncCloudNow()
            return .success(())
        } catch {
            cloudError = error.localizedDescription
            return .failure(error)
        }
    }

    /** Sends another sign-up code to [email]. */
    func resendCloudOTP(email: String) async -> Result<Void, Error> {
        guard let client = cloudClient else {
            let err = SupabaseError(statusCode: 0, message: "Configure SUPABASE_URL and SUPABASE_ANON_KEY first")
            cloudError = err.localizedDescription
            return .failure(err)
        }
        do {
            try await client.resendSignUpOtp(email: email)
            cloudError = nil
            return .success(())
        } catch {
            cloudError = error.localizedDescription
            return .failure(error)
        }
    }

    /** Leaves the code step, to correct the email address. */
    func backFromCloudOTP() {
        cloudNeedsOtp = false
        cloudPendingEmail = nil
        cloudError = nil
    }

    private func authSession(_ s: SupabaseSession) -> SupabaseSession { s }

    func signOutCloud() {
        realtimeHandle?.close()
        realtimeHandle = nil
        saveCloudSession(nil)
        cloudDisplayName = nil
        cloudRealtimeConnected = false
        cloudError = nil
        cloudNeedsOtp = false
        cloudPendingEmail = nil
    }

    func syncCloudNow() async {
        guard let client = cloudClient, let raw = cloudSession else { return }
        cloudSyncing = true
        cloudError = nil
        defer { cloudSyncing = false }
        do {
            let auth = try await client.ensureValidSession(raw)
            if auth != raw { saveCloudSession(auth) }
            let snapshot = try await client.fetchSnapshot(auth: auth)
            store.mergeCloudSnapshot(snapshot)
            refresh()

            let remotePlaylists = Dictionary(uniqueKeysWithValues: snapshot.playlists.map { ($0.id, $0) })
            for (idx, p) in playlists.enumerated() {
                if let rp = remotePlaylists[p.id], p.updatedAt <= rp.updatedAt { continue }
                try await client.upsertPlaylist(auth: auth, playlist: toCloudPlaylist(p, position: idx))
                let tracks = toCloudTracks(p)
                if !tracks.isEmpty { try await client.upsertPlaylistTracks(auth: auth, tracks: tracks) }
            }
            for p in playlists where p.keepDownloaded {
                downloadAll(p.songs)
            }

            // Sync user_profiles
            let localName = UserDefaults.standard.string(forKey: "cloud.displayName") ?? auth.user.displayName
            let remoteName = snapshot.profile?.displayName?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let rn = remoteName, !rn.isEmpty {
                UserDefaults.standard.set(rn, forKey: "cloud.displayName")
                cloudDisplayName = rn
            } else if let ln = localName, !ln.isEmpty {
                cloudDisplayName = ln
                try? await client.upsertProfile(auth: auth, displayName: ln)
            }

            // Sync user_settings
            let localSettingsAt = Int64(UserDefaults.standard.double(forKey: "cloud.settingsUpdatedAt"))
            if let remoteSettings = snapshot.settings?.settingsJson, remoteSettings.updatedAtMs > localSettingsAt {
                applyRemoteSettings(remoteSettings)
                UserDefaults.standard.set(Double(remoteSettings.updatedAtMs), forKey: "cloud.settingsUpdatedAt")
            } else {
                let payload = buildLocalSettingsPayload()
                try? await client.upsertSettings(auth: auth, settings: payload)
                UserDefaults.standard.set(Double(payload.updatedAtMs), forKey: "cloud.settingsUpdatedAt")
            }

            // Sync play_history (latest 500 plays)
            let iso = ISO8601DateFormatter()
            let entries = store.history.prefix(500).map { r in
                CloudPlayHistoryEntry(
                    trackId: r.song.videoId,
                    title: r.song.title,
                    artist: r.song.artist,
                    album: r.song.albumName,
                    thumbnailUrl: r.song.thumbnailUrl,
                    durationMs: r.listenedMs,
                    playedAt: iso.string(from: r.playedAt)
                )
            }
            if !entries.isEmpty {
                try? await client.upsertPlayHistory(auth: auth, entries: entries)
            }

            connectCloudRealtime()
        } catch {
            cloudError = error.localizedDescription
        }
    }

    private func connectCloudRealtime() {
        guard let client = cloudClient, let auth = cloudSession else { return }
        realtimeHandle?.close()
        realtimeHandle = client.connectRealtime(
            auth: auth,
            onEvent: { [weak self] ev in
                Task { @MainActor [weak self] in
                    self?.handleCloudRealtime(ev)
                }
            },
            onStateChanged: { [weak self] connected in
                Task { @MainActor [weak self] in
                    self?.cloudRealtimeConnected = connected
                }
            }
        )
    }

    private func handleCloudRealtime(_ ev: CloudRealtimeEvent) {
        switch ev {
        case let .playlistChanged(_, record):
            guard let rp = record else { return }
            store.applyCloudPlaylist(rp)
            refresh()
            if rp.keepDownloaded, !rp.deleted, let p = playlist(rp.id) { downloadAll(p.songs) }
        case let .trackChanged(eventType, record, oldPid, oldVid):
            store.applyCloudTrackEvent(eventType: eventType, record: record, oldPlaylistId: oldPid, oldVideoId: oldVid)
            refresh()
            if let pid = record?.playlistId, let p = playlist(pid), p.keepDownloaded { downloadAll(p.songs) }
        case let .likedChanged(_, record):
            guard let rl = record else { return }
            store.applyCloudLiked(rl)
            refresh()
        case let .profileChanged(_, record):
            if let name = record?.displayName, !name.isEmpty {
                UserDefaults.standard.set(name, forKey: "cloud.displayName")
                cloudDisplayName = name
            }
        case let .settingsChanged(_, record):
            if let s = record?.settingsJson {
                applyRemoteSettings(s)
                UserDefaults.standard.set(Double(s.updatedAtMs), forKey: "cloud.settingsUpdatedAt")
            }
        case .historyChanged:
            break
        }
    }

    private func buildLocalSettingsPayload() -> CloudSettingsPayload {
        let defaults = UserDefaults.standard
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        return CloudSettingsPayload(
            themeMode: defaults.string(forKey: "appearance.scheme")?.uppercased(),
            layout: defaults.string(forKey: "player.background")?.uppercased(),
            lyricsSynced: defaults.object(forKey: "player.lyricsPreview") as? Bool,
            updatedAtMs: nowMs
        )
    }

    private func applyRemoteSettings(_ payload: CloudSettingsPayload) {
        let defaults = UserDefaults.standard
        if let mode = payload.themeMode?.lowercased(), ["system", "light", "dark"].contains(mode) {
            defaults.set(mode, forKey: "appearance.scheme")
        }
        if let layout = payload.layout?.lowercased(), ["artwork", "gradient", "amoled"].contains(layout) {
            defaults.set(layout, forKey: "player.background")
        }
        if let lyrics = payload.lyricsSynced {
            defaults.set(lyrics, forKey: "player.lyricsPreview")
        }
    }

    private func saveCloudSession(_ s: SupabaseSession?) {
        cloudSession = s
        cloudSignedIn = s != nil
        cloudEmail = s?.user.email
        if let s, let data = try? JSONEncoder().encode(s) {
            try? data.write(to: cloudSessionFile)
        } else {
            try? FileManager.default.removeItem(at: cloudSessionFile)
        }
    }

    private func pushPlaylist(_ p: LocalPlaylist, position: Int) {
        Task {
            await withCloudSession { client, auth in
                try await client.upsertPlaylist(auth: auth, playlist: toCloudPlaylist(p, position: position))
                let tracks = toCloudTracks(p)
                if !tracks.isEmpty { try await client.upsertPlaylistTracks(auth: auth, tracks: tracks) }
            }
        }
    }

    private func withCloudSession(_ work: (SupabaseSyncClient, SupabaseSession) async throws -> Void) async {
        guard let client = cloudClient, let raw = cloudSession else { return }
        do {
            let auth = try await client.ensureValidSession(raw)
            if auth != raw { saveCloudSession(auth) }
            try await work(client, auth)
        } catch {
            cloudError = error.localizedDescription
        }
    }

    private func toCloudPlaylist(_ p: LocalPlaylist, position: Int) -> CloudPlaylist {
        CloudPlaylist(id: p.id, name: p.name, spotifyId: p.spotifyId, keepDownloaded: p.keepDownloaded, position: position, updatedAt: p.updatedAt, deleted: false)
    }

    private func toCloudTracks(_ p: LocalPlaylist) -> [CloudPlaylistTrack] {
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        return p.songs.enumerated().map { idx, s in
            CloudPlaylistTrack(
                playlistId: p.id, videoId: s.videoId, title: s.title, artist: s.artist,
                thumbnailUrl: s.thumbnailUrl, durationText: s.durationText, albumName: s.albumName,
                position: idx, addedAt: now, updatedAt: now
            )
        }
    }

    func playlist(_ id: String) -> LocalPlaylist? { playlists.first { $0.id == id } }

    // MARK: Saved albums and playlists

    func isSaved(_ browseId: String) -> Bool { saved.contains { $0.browseId == browseId } }

    func toggleSaved(_ item: SavedCollection) {
        store.toggleSaved(item)
        refresh()
    }

    // MARK: Downloads

    func isDownloaded(_ song: Song) -> Bool { downloads.contains { $0.song.videoId == song.videoId } }

    /** The saved file and its loudness, for playing without the network. */
    func offline(_ videoId: String) -> (url: URL, loudnessDb: Double?)? {
        guard let url = store.downloadedFile(videoId) else { return nil }
        return (url, store.download(videoId)?.loudnessDb)
    }

    /** Queues [song] to be saved; two download at a time, the rest wait their turn. */
    func download(_ song: Song) {
        guard !isDownloaded(song), downloading[song.videoId] == nil else { return }
        downloading[song.videoId] = 0
        waiting.append(song)
        startDownloads()
    }

    private func startDownloads() {
        if downloadTasks.isEmpty, waiting.isEmpty { muteDownloadErrors = false }
        while downloadTasks.count < 2, !waiting.isEmpty {
            let song = waiting.removeFirst()
            let id = song.videoId
            downloadTasks[id] = Task { [weak self] in
                guard let self else { return }
                do {
                    var name = id + ".m4a"
                    var loudness: Double?
                    var bytes: Int64
                    // JioSaavn's 320 kbps file saves as the same AAC the
                    // Android app keeps, when it has the exact recording.
                    if AudioSourcePreferences.preferJioSaavn,
                       let track = await JioSaavnSource.resolve(song, deadline: 15) {
                        bytes = try await SongDownloader.fetch(
                            url: track.url, headers: track.headers, contentLength: track.contentLength,
                            to: self.store.downloadsFolder.appendingPathComponent(name)
                        ) { fraction in
                            Task { @MainActor [weak self] in
                                if self?.downloading[id] != nil { self?.downloading[id] = fraction }
                            }
                        }
                    } else {
                        let stream = try await Innertube.shared.stream(id, filesOnly: true)
                        let ext = (stream.mimeType ?? "").contains("mp4") ? "m4a" : "audio"
                        name = id + "." + ext
                        loudness = stream.loudnessDb
                        bytes = try await SongDownloader.fetch(stream, to: self.store.downloadsFolder.appendingPathComponent(name)) { fraction in
                            Task { @MainActor [weak self] in
                                if self?.downloading[id] != nil { self?.downloading[id] = fraction }
                            }
                        }
                    }
                    self.store.addDownload(DownloadedSong(song: song, fileName: name, bytes: bytes, loudnessDb: loudness))
                } catch is CancellationError {
                } catch {
                    if !Task.isCancelled, !self.muteDownloadErrors { self.downloadError = "Couldn't save “\(song.title)”. \(error)" }
                }
                self.downloadTasks[id] = nil
                self.downloading[id] = nil
                self.refresh()
                self.startDownloads()
            }
        }
    }

    func cancelDownload(_ videoId: String) {
        if let i = waiting.firstIndex(where: { $0.videoId == videoId }) {
            waiting.remove(at: i)
            downloading[videoId] = nil
        }
        downloadTasks[videoId]?.cancel()
    }

    func removeDownload(_ videoId: String) {
        store.removeDownload(videoId)
        refresh()
    }

    /** Every song in [songs] not saved yet, one after another. */
    func downloadAll(_ songs: [Song]) {
        for song in songs { download(song) }
    }

    var downloadedBytes: Int64 { downloads.reduce(0) { $0 + $1.bytes } }

    // MARK: Recent searches

    func recordSearch(_ query: String) {
        store.recordSearch(query)
        refresh()
    }

    func removeSearch(_ query: String) {
        store.removeSearch(query)
        refresh()
    }

    func clearSearches() {
        store.clearSearches()
        refresh()
    }

    private func refresh() {
        liked = store.liked
        recent = store.recentSongs(limit: 20)
        historyCount = store.history.count
        playlists = store.playlists
        saved = store.saved
        downloads = store.downloads
        searches = store.searches
        // Siri and Shortcuts learn a playlist by name the moment it is made,
        // renamed, deleted, or arrives in a cloud sync.
        let names = playlists.map { "\($0.id)|\($0.name)|\($0.songs.count)" }.joined(separator: "\n")
        if names != shortcutPlaylists {
            shortcutPlaylists = names
            #if canImport(AppIntents)
            if #available(iOS 16.0, *) { OpenMusicShortcuts.updateAppShortcutParameters() }
            #endif
        }
    }
}
