import Combine
import Foundation
import OpenTuneCore

/**
 * Listen Together's place in the app: it turns the player into the room's
 * player, and the room's state into what the screen shows.
 *
 * The room's transport runs on its own threads, so [PlayerBridge] carries
 * every player call back to the main actor. That keeps the AVPlayer touched
 * only where SwiftUI and AVAudioSession expect it, and lets the room's sync
 * loop read a position without waiting a frame.
 */
final class PlayerBridge: TogetherPlayer {
    private weak var player: Player?

    init(player: Player) {
        self.player = player
    }

    var isReady: Bool { onMain { self.player?.current != nil } }
    var currentVideoId: String? { onMain { self.player?.current?.videoId } }
    var isPlaying: Bool { onMain { self.player?.isPlaying ?? false } }
    var isBuffering: Bool { onMain { self.player?.isBuffering ?? false } }
    var positionMs: Int64 { onMain { Int64(((self.player?.position ?? 0) * 1000).rounded()) } }
    var nextVideoIds: [String] { onMain { self.player?.upNext.map(\.videoId) ?? [] } }

    /// The real title, artist, cover and length travel with the room, so a
    /// guest sees a song, not a video id.
    var currentTrack: TogetherTrack? { onMain { self.player?.current.map(Self.track) } }
    var upcomingTracks: [TogetherTrack] { onMain { self.player?.upNext.map(Self.track) ?? [] } }

    func play() {
        onMain {
            guard let player = self.player else { return }
            if !player.isPlaying { player.toggle() }
        }
    }

    func pause() { onMain { self.player?.pause() } }

    func seek(toMs: Int64) {
        onMain { self.player?.seek(to: Double(toMs) / 1000) }
    }

    func setRate(_ rate: Float) {
        onMain { self.player?.setTogetherRate(rate) }
    }

    func playAll(_ tracks: [TogetherTrack], atMs: Int64) {
        let songs = tracks.map(Self.song)
        onMain { self.player?.playRoom(songs, at: Double(atMs) / 1000) }
    }

    func replaceUpcoming(_ tracks: [TogetherTrack]) {
        let songs = tracks.map(Self.song)
        onMain { self.player?.replaceUpcoming(songs) }
    }

    func addToQueue(_ track: TogetherTrack) {
        let song = Self.song(track)
        onMain { self.player?.addToQueue(song) }
    }

    func playNow(_ track: TogetherTrack) {
        let song = Self.song(track)
        onMain { self.player?.playNext(song); self.player?.next() }
    }

    func skipNext() { onMain { self.player?.next() } }
    func skipPrevious() { onMain { self.player?.previous() } }

    /// Runs [body] where the player lives, whichever thread the room is on.
    private func onMain<T>(_ body: @MainActor () -> T) -> T {
        if Thread.isMainThread { return MainActor.assumeIsolated(body) }
        return DispatchQueue.main.sync { MainActor.assumeIsolated(body) }
    }

    private static func song(_ track: TogetherTrack) -> Song {
        Song(videoId: track.id, title: track.title, artist: track.artist,
             thumbnailUrl: track.thumb, durationText: track.length, albumName: track.album)
    }

    private static func track(_ song: Song) -> TogetherTrack {
        TogetherTrack(id: song.videoId, title: song.title, artist: song.artist,
                      thumb: song.thumbnailUrl, length: song.durationText, album: song.albumName)
    }
}

/**
 * The room the app is in, if any: starting one, joining by code or link, and
 * the handful of things the screen and the player buttons ask of it.
 */
@MainActor
final class TogetherController: ObservableObject {
    @Published private(set) var state: TogetherState?
    @Published private(set) var notice: String?
    @Published var showingRoom = false

    private weak var player: Player?
    private weak var library: Library?
    private var session: TogetherSession?
    private let bridge: PlayerBridge?
    private var cancellables = Set<AnyCancellable>()

    init(player: Player, library: Library) {
        self.player = player
        self.library = library
        self.bridge = PlayerBridge(player: player)
        observePlayback()
    }

    // MARK: What the screen asks

    var code: TogetherCode? { state?.code }
    var inviteLink: String? { state?.code.link }
    var appLink: String? { state?.code.appLink }
    var members: [TogetherMember] { state?.members ?? [] }
    var requests: [TogetherMember] { state?.requests ?? [] }
    var phase: TogetherPhase? { state?.phase }
    var isHosting: Bool { state?.hosting == true }
    var isLive: Bool { state?.phase == .live }
    var guestsCanControl: Bool { state?.open == true }
    var isActive: Bool { state != nil && state?.phase != .ended }
    var endedReason: String? { state?.endedReason }
    var track: TogetherTrack? { state?.track }

    /// This listener's name in the room, from their account when they have one.
    var displayName: String {
        let named = library?.cloudDisplayName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !named.isEmpty { return named }
        if let email = library?.cloudEmail, let local = email.split(separator: "@").first, !local.isEmpty {
            return String(local)
        }
        return "Listener"
    }

    var needsCloudSetup: Bool { library?.supabase?.isConfigured != true }

    // MARK: Lifecycle

    func startHosting() {
        guard needsCloudSetup == false else { noticeCloudSetup(); return }
        if session != nil { leave() }
        begin(code: TogetherCode.generate(), hosting: true)
    }

    func join(_ text: String?) {
        guard let parsed = TogetherCode.parse(text) ?? TogetherCode.find(text) else {
            notice = "That's not a room code or invite link."
            return
        }
        join(parsed)
    }

    func join(_ code: TogetherCode) {
        guard needsCloudSetup == false else { noticeCloudSetup(); return }
        if session != nil { leave() }
        begin(code: code, hosting: false)
    }

    /// An `openmusic://together?code=…` or invite link opened the app.
    func open(_ url: URL) {
        guard let code = TogetherCode.parse(url.absoluteString) ?? TogetherCode.find(url.absoluteString) else {
            notice = "That invite link isn't a room."
            showingRoom = true
            return
        }
        join(code)
    }

    func leave() {
        session?.stop(saying: true)
        session = nil
        state = nil
        notice = nil
        showingRoom = false
    }

    /// Back from the background: a dropped channel reconnects now.
    func sceneBecameActive() {
        session?.wake()
    }

    // MARK: Host controls

    func setGuestsCanControl(_ on: Bool) { session?.setOpen(on) }

    func approve(_ id: String) { session?.approve(id) }
    func reject(_ id: String) { session?.reject(id) }
    func remove(_ id: String) { session?.remove(id) }

    // MARK: Guest transport

    /**
     * A transport button while in a room: a guest asks the host (or, where the
     * host allows it, acts for everyone); returns false when this phone
     * should just do it locally instead.
     */
    @discardableResult
    func control(_ action: String, positionMs: Int64 = 0) -> Bool {
        guard let session, session.hosting == false, state?.phase == .live else { return false }
        return session.control(action, positionMs: positionMs)
    }

    /// The room screen's own transport: host or guest, whatever the rules.
    func roomToggle() {
        guard control("playpause") == false else { return }
        player?.toggle()
    }

    func roomNext() {
        guard control("next") == false else { return }
        player?.next()
    }

    func roomPrevious() {
        guard control("prev") == false else { return }
        player?.previous()
    }

    // MARK: Wiring

    private func begin(code: TogetherCode, hosting: Bool) {
        guard let library, let config = library.supabase, config.isConfigured, let bridge else {
            noticeCloudSetup()
            return
        }
        let transport = SupabaseTogetherTransport(config: config, tag: code.tag)
        let room = TogetherSession(
            code: code,
            myName: displayName,
            hosting: hosting,
            player: bridge,
            transport: transport,
            // A guest knocks; the host decides whether to open the door.
            askToJoin: hosting
        )
        room.onState = { [weak self, weak room] latest in
            Task { @MainActor in
                // A room that has ended keeps its reason on screen until the
                // listener leaves it.
                guard let self, let room, self.session === room else { return }
                self.state = latest
            }
        }
        room.onNotice = { [weak self] text in
            Task { @MainActor in self?.notice = text }
        }
        session = room
        state = nil
        notice = nil
        showingRoom = true
        room.start()
    }

    /// The host's phone tells the room at once when playback changes, and the
    /// room's own tick keeps it honest every couple of seconds.
    private func observePlayback() {
        guard let player else { return }
        player.objectWillChange
            .debounce(for: .milliseconds(150), scheduler: RunLoop.main)
            .sink { [weak self] _ in
                Task { @MainActor in self?.session?.broadcastState() }
            }
            .store(in: &cancellables)
    }

    private func noticeCloudSetup() {
        notice = "Listen Together needs the cloud sync server. Set up Supabase in Settings."
        showingRoom = true
    }
}
