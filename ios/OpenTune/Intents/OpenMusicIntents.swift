#if canImport(AppIntents)
import AppIntents
import OpenTuneCore

// Siri and Shortcuts, built on App Intents only: no SiriKit extension and no
// com.apple.developer.siri entitlement, so a sideloaded build keeps working.
// The intents live in the app target; OpenTuneCore stays free of Apple-only
// frameworks and its Linux `swift test` run is untouched.

// MARK: - Playlists as Siri sees them

@available(iOS 16.0, *)
struct OpenMusicPlaylistEntity: AppEntity {
    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Playlist")
    static let defaultQuery = OpenMusicPlaylistQuery()

    var id: String
    var name: String
    var songCount: Int

    init(id: String, name: String, songCount: Int) {
        self.id = id
        self.name = name
        self.songCount = songCount
    }

    init(_ playlist: LocalPlaylist) {
        self.init(id: playlist.id, name: playlist.name, songCount: playlist.songs.count)
    }

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(
            title: "\(name)",
            subtitle: songCount == 1 ? LocalizedStringResource("1 song") : LocalizedStringResource("\(songCount) songs")
        )
    }
}

@available(iOS 16.0, *)
struct OpenMusicPlaylistQuery: EntityStringQuery {
    func entities(for identifiers: [OpenMusicPlaylistEntity.ID]) async throws -> [OpenMusicPlaylistEntity] {
        let ids = Set(identifiers)
        return await MainActor.run {
            OpenMusicServices.shared.library.playlists
                .filter { ids.contains($0.id) }
                .map(OpenMusicPlaylistEntity.init)
        }
    }

    func entities(matching string: String) async throws -> [OpenMusicPlaylistEntity] {
        let query = string.trimmingCharacters(in: .whitespacesAndNewlines)
        return await MainActor.run {
            OpenMusicServices.shared.library.playlists
                .filter { query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) }
                .map(OpenMusicPlaylistEntity.init)
        }
    }

    func suggestedEntities() async throws -> [OpenMusicPlaylistEntity] {
        await MainActor.run {
            OpenMusicServices.shared.library.playlists.map(OpenMusicPlaylistEntity.init)
        }
    }
}

// MARK: - The player, as the intents drive it

@available(iOS 16.0, *)
@MainActor
extension OpenMusicServices {
    /**
     * Plays the best match for a spoken request: a local playlist named, then a
     * song the phone already has, then YouTube Music's best match. A blank
     * request means "play music": where the person left off, or Liked Songs.
     */
    func play(query raw: String) async -> Song? {
        let query = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return playLikedSongs() ?? resume() }
        if isLikedRequest(query) { return playLikedSongs() }
        if let playlist = namedPlaylist(query), !playlist.songs.isEmpty {
            player.play(playlist.songs, source: playlist.id)
            return player.current
        }
        if let local = localMatch(query) {
            player.play([local], source: "Siri")
            return local
        }
        if let found = try? await MusicRepository.search(query), let song = firstSong(found) {
            player.play([song], source: "Siri")
            return song
        }
        if let found = try? await MusicRepository.searchSongs(query), let song = firstSong(found) {
            player.play([song], source: "Siri")
            return song
        }
        return nil
    }

    /** Plays one of the phone's playlists by id, the entity's own list. */
    func play(playlistID: String) -> Song? {
        guard let playlist = library.playlist(playlistID), !playlist.songs.isEmpty else { return nil }
        player.play(playlist.songs, source: playlist.id)
        return player.current
    }

    /** Liked Songs, shuffled when there is more than one to keep the order from being a chore. */
    func playLikedSongs() -> Song? {
        let liked = library.liked
        guard !liked.isEmpty else { return nil }
        if liked.count > 1 {
            player.playShuffled(liked, source: "Liked Songs")
        } else {
            player.play(liked, source: "Liked Songs")
        }
        return player.current
    }

    /** Picks the queue up where it was; with nothing queued, Liked Songs. */
    func resume() -> Song? {
        if queueIsEmptyOrUnloaded {
            guard let first = playLikedSongs() else { return nil }
            return first
        }
        if !player.isPlaying { player.toggle() }
        return player.current
    }

    func pausePlayback() {
        player.pause()
    }

    func nextSong() -> Song? {
        guard player.current != nil else { return nil }
        player.next()
        return player.current
    }

    func previousSong() -> Song? {
        guard player.current != nil else { return nil }
        player.previous()
        return player.current
    }

    /** Returns the song and whether it is liked now. */
    func likeCurrentSong() -> (song: Song, liked: Bool)? {
        guard let song = player.current else { return nil }
        let liked = !library.isLiked(song)
        library.toggleLike(song)
        return (song, liked)
    }

    private var queueIsEmptyOrUnloaded: Bool {
        player.current == nil
    }

    private func isLikedRequest(_ query: String) -> Bool {
        let asked = query.lowercased()
        return asked == "liked"
            || asked == "my likes"
            || asked == "liked songs"
            || asked == "my liked songs"
            || asked == "favorites"
            || asked == "favourites"
            || asked.contains("liked songs")
    }

    private func namedPlaylist(_ query: String) -> LocalPlaylist? {
        let asked = query.lowercased()
        let playlists = library.playlists
        if let exact = playlists.first(where: { $0.name.lowercased() == asked }) { return exact }
        return playlists.first { playlist in
            let name = playlist.name.lowercased()
            return name.count >= 3 && (name.contains(asked) || asked.contains(name))
        }
    }

    /** A song in Liked Songs or the recent history that matches every asked word. */
    private func localMatch(_ query: String) -> Song? {
        let filler: Set<String> = ["play", "some", "a", "an", "the", "my", "by", "on", "of", "from",
                                   "openmusic", "opentune", "music", "song", "songs"]
        let words = query.lowercased().split(whereSeparator: { $0.isWhitespace })
            .map(String.init)
            .filter { !$0.isEmpty && !filler.contains($0) }
        guard !words.isEmpty else { return nil }
        return (library.liked + library.recent).first { song in
            let text = "\(song.title) \(song.artist)".lowercased()
            return words.allSatisfy { text.contains($0) }
        }
    }

    private func firstSong(_ results: [SearchResult]) -> Song? {
        for result in results {
            switch result {
            case let .topTrack(song), let .track(song): return song
            case .browse: continue
            }
        }
        return nil
    }
}

// MARK: - Playback intents

@available(iOS 16.0, *)
struct PlayMusicIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Play Music"
    static let description = IntentDescription("Plays a song or artist in OpenMusic.")

    @Parameter(title: "Song or Artist", requestValueDialog: IntentDialog("What would you like to play?"))
    var query: String

    func perform() async throws -> some IntentResult & ProvidesDialog {
        if let song = await OpenMusicServices.shared.play(query: query) {
            return .result(dialog: IntentDialog("Playing \(song.title) by \(song.artist) in OpenMusic"))
        }
        let asked = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if asked.isEmpty {
            return .result(dialog: IntentDialog("Nothing to play in OpenMusic yet. Like a song first, or add a playlist."))
        }
        return .result(dialog: IntentDialog("I couldn't find \(asked) in OpenMusic."))
    }
}

@available(iOS 16.0, *)
struct PlayPlaylistIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Play Playlist"
    static let description = IntentDescription("Plays one of your OpenMusic playlists.")

    @Parameter(title: "Playlist")
    var playlist: OpenMusicPlaylistEntity

    func perform() async throws -> some IntentResult & ProvidesDialog {
        if let song = await OpenMusicServices.shared.play(playlistID: playlist.id) {
            return .result(dialog: IntentDialog("Playing \(playlist.name) in OpenMusic, starting with \(song.title)"))
        }
        return .result(dialog: IntentDialog("\(playlist.name) is empty in OpenMusic."))
    }
}

@available(iOS 16.0, *)
struct PlayLikedSongsIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Play Liked Songs"
    static let description = IntentDescription("Plays or shuffles your Liked Songs in OpenMusic.")

    func perform() async throws -> some IntentResult & ProvidesDialog {
        if let song = await OpenMusicServices.shared.playLikedSongs() {
            return .result(dialog: IntentDialog("Playing your Liked Songs in OpenMusic, starting with \(song.title)"))
        }
        return .result(dialog: IntentDialog("You haven't liked any songs in OpenMusic yet."))
    }
}

@available(iOS 16.0, *)
struct ResumeOpenMusicIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Resume"
    static let description = IntentDescription("Resumes the music in OpenMusic.")

    func perform() async throws -> some IntentResult & ProvidesDialog {
        if let song = await OpenMusicServices.shared.resume() {
            return .result(dialog: IntentDialog("Resuming \(song.title) in OpenMusic"))
        }
        return .result(dialog: IntentDialog("Nothing to resume in OpenMusic yet."))
    }
}

@available(iOS 16.0, *)
struct PauseOpenMusicIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Pause"
    static let description = IntentDescription("Pauses the music in OpenMusic.")

    func perform() async throws -> some IntentResult & ProvidesDialog {
        await OpenMusicServices.shared.pausePlayback()
        return .result(dialog: IntentDialog("Paused OpenMusic"))
    }
}

@available(iOS 16.0, *)
struct NextTrackOpenMusicIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Next Song"
    static let description = IntentDescription("Skips to the next song in OpenMusic.")

    func perform() async throws -> some IntentResult & ProvidesDialog {
        if let song = await OpenMusicServices.shared.nextSong() {
            return .result(dialog: IntentDialog("Playing \(song.title) in OpenMusic"))
        }
        return .result(dialog: IntentDialog("There is no next song in OpenMusic."))
    }
}

@available(iOS 16.0, *)
struct PreviousTrackOpenMusicIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Previous Song"
    static let description = IntentDescription("Goes back a song in OpenMusic.")

    func perform() async throws -> some IntentResult & ProvidesDialog {
        if let song = await OpenMusicServices.shared.previousSong() {
            return .result(dialog: IntentDialog("Playing \(song.title) in OpenMusic"))
        }
        return .result(dialog: IntentDialog("There is no song to go back to in OpenMusic."))
    }
}

@available(iOS 16.0, *)
struct LikeCurrentSongIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Like This Song"
    static let description = IntentDescription("Likes or unlikes the song playing in OpenMusic.")

    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard let result = await OpenMusicServices.shared.likeCurrentSong() else {
            return .result(dialog: IntentDialog("Nothing is playing in OpenMusic."))
        }
        return .result(dialog: result.liked
            ? IntentDialog("Liked \(result.song.title) in OpenMusic")
            : IntentDialog("Removed \(result.song.title) from Liked Songs in OpenMusic"))
    }
}

// MARK: - Siri phrases

/**
 * Only compile-time parameters go in a phrase: the app name and the playlist
 * entity, never a raw String (Apple's compiler rejects that). Play Music has
 * no parameter in its phrase on purpose, so Siri asks its own question.
 */
@available(iOS 16.0, *)
struct OpenMusicShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        [
            AppShortcut(
                intent: PlayMusicIntent(),
                phrases: [
                    "Play music in \(.applicationName)",
                    "Play a song in \(.applicationName)",
                ],
                shortTitle: "Play Music",
                systemImageName: "play.circle"
            ),
            AppShortcut(
                intent: PlayPlaylistIntent(),
                phrases: ["Play \(\.$playlist) in \(.applicationName)"],
                shortTitle: "Play Playlist",
                systemImageName: "music.note.list"
            ),
            AppShortcut(
                intent: PlayLikedSongsIntent(),
                phrases: ["Play liked songs in \(.applicationName)"],
                shortTitle: "Play Liked Songs",
                systemImageName: "heart.fill"
            ),
            AppShortcut(
                intent: ResumeOpenMusicIntent(),
                phrases: ["Resume \(.applicationName)"],
                shortTitle: "Resume",
                systemImageName: "play.fill"
            ),
            AppShortcut(
                intent: NextTrackOpenMusicIntent(),
                phrases: ["Next song in \(.applicationName)"],
                shortTitle: "Next Song",
                systemImageName: "forward.fill"
            ),
        ]
    }
}
#endif
