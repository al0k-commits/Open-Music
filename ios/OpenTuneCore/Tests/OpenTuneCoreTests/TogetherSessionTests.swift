import XCTest
@testable import OpenTuneCore

/// Listen Together's iOS half, run against itself: no socket, no audio, and a
/// clock the test moves by hand.
final class TogetherSessionTests: XCTestCase {
    // MARK: Room code

    func testRoomCodesPrintAndParseEveryInviteForm() {
        let code = TogetherCode(raw: "K7QXM2PA9DTE")!
        XCTAssertEqual(code.pretty, "K7QX-M2PA-9DTE")
        XCTAssertEqual(code.link, "https://al0k-commits.github.io/Open-Music/together/#code=K7QXM2PA9DTE")
        XCTAssertEqual(code.appLink, "openmusic://together?code=K7QXM2PA9DTE")

        XCTAssertEqual(TogetherCode.parse(code.pretty)?.raw, code.raw)
        XCTAssertEqual(TogetherCode.parse("  k7qx m2pa-9dte ")?.raw, code.raw)
        XCTAssertEqual(TogetherCode.parse(code.link)?.raw, code.raw)
        XCTAssertEqual(TogetherCode.parse(code.appLink)?.raw, code.raw)
        XCTAssertEqual(TogetherCode.parse("opentune://together/\(code.raw)")?.raw, code.raw)
        XCTAssertEqual(TogetherCode.parse("openmusic://together/\(code.raw)")?.raw, code.raw)

        // A whole message, as it would arrive pasted from a friend.
        let text = "join me \(code.link) tonight"
        XCTAssertEqual(TogetherCode.find(text)?.raw, code.raw)
        XCTAssertEqual(TogetherCode.find("room: \(code.pretty)")?.raw, code.raw)

        // Codes that only look like codes, and other apps' links.
        XCTAssertNil(TogetherCode.parse("K7QX-M2PA-9DT"))
        XCTAssertNil(TogetherCode.parse("K7QX-M2PA-9D0E"))
        XCTAssertNil(TogetherCode.parse("https://example.com/together/#code=\(code.raw)"))
        XCTAssertNil(TogetherCode.parse("spotify://together?code=\(code.raw)"))
        XCTAssertNil(TogetherCode.find("nothing to see"))
    }

    func testGeneratedCodesAreAlwaysTwelveReadableCharacters() {
        for _ in 0..<50 {
            let code = TogetherCode.generate()
            XCTAssertEqual(code.raw.count, TogetherCode.length)
            XCTAssertTrue(code.raw.allSatisfy { TogetherCode.alphabet.contains($0) }, code.raw)
            XCTAssertFalse(code.raw.contains("0"))
            XCTAssertFalse(code.raw.contains("O"))
            XCTAssertFalse(code.raw.contains("1"))
            XCTAssertFalse(code.raw.contains("I"))
        }
    }

    // MARK: Messages

    func testEveryRoomMessageSurvivesTheWire() {
        let track = TogetherTrack(id: "vid-1", title: "Song", artist: "Act", thumb: "https://t/1.jpg", length: "3:01", album: "LP")
        let member = TogetherMember(id: "m-1", name: "Alok", host: true)
        let messages: [TogetherMsg] = [
            .hello(name: "Alok", pk: "AAAA"),
            .here(name: "Alok", pk: "AAAA"),
            .bye,
            .state(TogetherHostState(seq: 7, host: "Alok", track: track, playing: true, pos: 42_000, at: 1_700_000, next: [track], members: [member], open: true)),
            .end,
            .ping(c: 1_700),
            .pong(c: 1_700, h: 1_800, to: "m-1"),
            .ask(action: "seek", pos: 9_000, track: track),
            .chat(text: "nice"),
            .pending(to: "m-1", host: "Alok"),
            .admit(to: "m-1", key: "p256:sealed", epoch: 2, host: "Alok", eph: "BBBB"),
            .deny(to: "m-1", removed: true, host: "Alok"),
        ]

        for message in messages {
            guard let decoded = TogetherMsg.decode(message.encoded) else {
                XCTFail("Could not decode \(message)")
                continue
            }
            XCTAssertEqual(decoded.encoded, message.encoded, "round trip of \(message)")
        }

        // Spot-check the fields that drive playback, rather than just the bytes.
        guard case let .state(state)? = TogetherMsg.decode(messages[3].encoded) else {
            return XCTFail("Expected a state")
        }
        XCTAssertEqual(state.seq, 7)
        XCTAssertEqual(state.track?.id, "vid-1")
        XCTAssertEqual(state.next.map(\.id), ["vid-1"])
        XCTAssertTrue(state.playing)
        XCTAssertEqual(state.pos, 42_000)
        XCTAssertTrue(state.members.first?.host == true)
        XCTAssertTrue(state.open)

        XCTAssertTrue(messages[0].isLobby)
        XCTAssertTrue(messages[10].isLobby)
        XCTAssertFalse(messages[3].isLobby)
        XCTAssertFalse(messages[7].isLobby)
    }

    func testRelayEventsCarryTheSameNostrShapeAsAndroid() {
        let event = TogetherEvent(
            id: "id-1",
            pubkey: "pk-1",
            createdAt: 1_700,
            kind: TogetherSession.kind,
            tags: [["t", "tag-1"]],
            content: "sealed"
        )
        let decoded = TogetherEvent(json: event.json)
        XCTAssertEqual(decoded?.id, "id-1")
        XCTAssertEqual(decoded?.pubkey, "pk-1")
        XCTAssertEqual(decoded?.createdAt, 1_700)
        XCTAssertEqual(decoded?.kind, 21_420)
        XCTAssertEqual(decoded?.tags, [["t", "tag-1"]])
        XCTAssertEqual(decoded?.content, "sealed")
        XCTAssertNil(TogetherEvent(json: ["id": "only-an-id"]))
    }

    // MARK: Clock and drift

    func testWhereTheRoomShouldBeNow() {
        let track = TogetherTrack(id: "v1", title: "Song", artist: "Act")
        let playing = TogetherHostState(seq: 1, host: "Alok", track: track, playing: true, pos: 10_000, at: 1_000)
        XCTAssertEqual(TogetherSync.targetPosition(playing, localNow: 2_000, offsetMs: 0), 11_000)
        XCTAssertEqual(TogetherSync.targetPosition(playing, localNow: 2_000, offsetMs: 250), 11_250)
        // A guest whose clock is ahead of the host's subtracts the difference.
        XCTAssertEqual(TogetherSync.targetPosition(playing, localNow: 2_000, offsetMs: -250), 10_750)
        // Paused is paused, however long ago it was sent.
        let paused = TogetherHostState(seq: 2, host: "Alok", track: track, playing: false, pos: 7_000, at: 1_000)
        XCTAssertEqual(TogetherSync.targetPosition(paused, localNow: 99_000, offsetMs: 0), 7_000)
    }

    func testClockOffsetAndDriftArithmetic() {
        // The host answered halfway through the round trip.
        XCTAssertEqual(TogetherSync.clockOffset(sentAt: 1_000, hostAt: 1_600, receivedAt: 1_400), 400)
        XCTAssertEqual(TogetherSync.clockOffset(sentAt: 5_000, hostAt: 5_000, receivedAt: 5_100), -50)

        XCTAssertEqual(TogetherSync.drift(currentMs: 4_000, targetMs: 3_500), 500)
        XCTAssertFalse(TogetherSync.needsSeek(1_500))
        XCTAssertTrue(TogetherSync.needsSeek(1_501))
        XCTAssertTrue(TogetherSync.needsSeek(-1_501))
        XCTAssertFalse(TogetherSync.needsSeek(-1_500))

        XCTAssertEqual(TogetherSync.rate(forDrift: 0), 1)
        XCTAssertEqual(TogetherSync.rate(forDrift: 25), 1)
        // Ahead of the host: slow down a touch. Behind: hurry up.
        XCTAssertLessThan(TogetherSync.rate(forDrift: 1_000), 1)
        XCTAssertGreaterThan(TogetherSync.rate(forDrift: -1_000), 1)
        // Never more than the inaudible 5%.
        XCTAssertEqual(TogetherSync.rate(forDrift: 10_000), 0.95, accuracy: 0.0001)
        XCTAssertEqual(TogetherSync.rate(forDrift: -10_000), 1.05, accuracy: 0.0001)
    }

    // MARK: Host

    func testTheHostLetsAKnockingGuestInAndPublishesItsState() {
        let crypto = PassthroughTogetherCrypto()
        let transport = FakeTransport()
        let player = FakePlayer()
        player.currentVideoId = "v9"
        player.isPlaying = true
        player.positionMs = 42_000
        player.nextVideoIds = ["v10"]
        let code = TogetherCode(raw: "K7QXM2PA9DTE")!
        let guest = crypto.newIdentity()
        let host = TogetherSession(code: code, myName: "Alok", hosting: true, player: player,
                                   transport: transport, crypto: crypto, askToJoin: false)
        host.start()
        host.receive(.hello(name: "Sam", pk: guest.handoff), from: "guest-1")
        defer { host.stop(saying: false) }

        // The admission is sealed under the room code, and carries a fresh key
        // sealed for the guest's own P-256 point.
        guard let admissionEvent = transport.events.first,
              let codeKey = crypto.codeKey(code.raw),
              let plain = crypto.open(admissionEvent.content, key: codeKey, aad: code.tag),
              let decodedAdmit = TogetherMsg.decode(plain),
              case let .admit(to, wrapped, epoch, hostName, eph) = decodedAdmit,
              let eph,
              let ephemeral = Data(base64Encoded: eph)
        else { return XCTFail("Expected an admit sealed under the room code") }
        XCTAssertEqual(to, "guest-1")
        XCTAssertEqual(epoch, 0)
        XCTAssertEqual(hostName, "Alok")
        XCTAssertTrue(wrapped.hasPrefix(togetherP256Header))

        guard let roomKey = crypto.unwrap(wrapped, aad: code.tag, ephemeral: ephemeral, identity: guest) else {
            return XCTFail("The guest could not open its key")
        }

        // The room's state follows, sealed under the key the guest just got.
        guard let stateEvent = transport.events.last,
              let statePlain = crypto.open(stateEvent.content, key: roomKey, aad: code.tag),
              let decodedState = TogetherMsg.decode(statePlain),
              case let .state(state) = decodedState
        else { return XCTFail("Expected a sealed room state") }
        XCTAssertEqual(state.host, "Alok")
        XCTAssertEqual(state.track?.id, "v9")
        XCTAssertTrue(state.playing)
        XCTAssertEqual(state.pos, 42_000)
        XCTAssertEqual(state.next.map(\.id), ["v10"])
        XCTAssertTrue(state.members.contains { $0.name == "Sam" })
    }

    func testAnOpenHostWaitsForApprovalBeforeLettingSomebodyIn() {
        let crypto = PassthroughTogetherCrypto()
        let transport = FakeTransport()
        let code = TogetherCode(raw: "K7QXM2PA9DTE")!
        let guest = crypto.newIdentity()
        let host = TogetherSession(code: code, myName: "Alok", hosting: true, player: FakePlayer(),
                                   transport: transport, crypto: crypto, askToJoin: true)
        host.start()
        host.receive(.hello(name: "Sam", pk: guest.handoff), from: "guest-1")
        defer { host.stop(saying: false) }

        XCTAssertEqual(host.pendingRequests.map(\.name), ["Sam"])
        // A waiting guest is told so, and gets no key.
        XCTAssertFalse(transport.events.isEmpty)
        for event in transport.events {
            guard let message = lobby(event, code, crypto), case .pending = message else {
                return XCTFail("A waiting guest should only be told to wait")
            }
        }

        host.approve("guest-1")
        XCTAssertTrue(host.pendingRequests.isEmpty)
        XCTAssertTrue(transport.events.contains { event in
            guard let message = lobby(event, code, crypto) else { return false }
            if case .admit = message { return true }
            return false
        })
    }

    func testTheHostIgnoresAnotherHostsState() {
        let host = TogetherSession(code: TogetherCode(raw: "K7QXM2PA9DTE")!, myName: "Alok", hosting: true,
                                   player: FakePlayer(), transport: FakeTransport(),
                                   crypto: PassthroughTogetherCrypto(), askToJoin: false)
        host.start()
        var latest: TogetherState?
        host.onState = { latest = $0 }
        host.receive(.hello(name: "Sam", pk: nil), from: "guest-1")
        host.receive(.state(TogetherHostState(seq: 9, host: "Sam", playing: false, pos: 1, at: 1)), from: "guest-1")
        defer { host.stop(saying: false) }
        // A guest never becomes the host's host.
        XCTAssertEqual(latest?.hostName, "Alok")
    }

    // MARK: Guest

    func testTheGuestFollowsTheHostOntoANewSong() {
        let (guest, player, transport, now) = makeGuest()
        let track = TogetherTrack(id: "v1", title: "Song", artist: "Act")
        let next = TogetherTrack(id: "v2", title: "Next", artist: "Act")
        guest.receive(.state(TogetherHostState(seq: 1, host: "Alok", track: track, playing: true,
                                               pos: 5_000, at: now.value, next: [next])), from: "host-1")
        defer { guest.stop(saying: false) }

        XCTAssertEqual(player.currentVideoId, "v1")
        XCTAssertEqual(player.nextVideoIds, ["v2"])
        XCTAssertTrue(player.isPlaying)
        // The join aims a little past the host, so the seek lands with it.
        XCTAssertEqual(player.positionMs, 5_150)
        XCTAssertTrue(transport.events.allSatisfy { $0.pubkey == guest.myId })
    }

    func testASmallDriftIsClosedBySpeedAndABigOneBySeeking() {
        let (guest, player, _, now) = makeGuest()
        let track = TogetherTrack(id: "v1", title: "Song", artist: "Act")
        guest.receive(.state(TogetherHostState(seq: 1, host: "Alok", track: track, playing: true,
                                               pos: 5_000, at: now.value)), from: "host-1")
        defer { guest.stop(saying: false) }
        XCTAssertEqual(player.currentVideoId, "v1")

        // Past the settle window, 40 ms ahead: an inaudible slow-down.
        now.value = 10_600
        player.positionMs = 5_640
        guest.receive(.state(TogetherHostState(seq: 2, host: "Alok", track: track, playing: true,
                                               pos: 5_000, at: 10_000)), from: "host-1")
        XCTAssertEqual(player.rate, 1 - 0.05 * Float(40) / 120, accuracy: 0.0001)
        XCTAssertTrue(player.seeks.isEmpty)

        // Two seconds behind: seek, not nudge.
        now.value = 12_000
        player.positionMs = 5_000
        guest.receive(.state(TogetherHostState(seq: 3, host: "Alok", track: track, playing: true,
                                               pos: 5_000, at: 10_000)), from: "host-1")
        XCTAssertEqual(player.seeks.count, 1)
        XCTAssertGreaterThan(player.seeks[0], 7_000)
        XCTAssertEqual(player.rate, 1)
    }

    func testAPausedHostPausesTheGuestAtTheSameSpot() {
        let (guest, player, _, now) = makeGuest()
        let track = TogetherTrack(id: "v1", title: "Song", artist: "Act")
        player.currentVideoId = "v1"
        player.isPlaying = true
        player.positionMs = 1_000
        guest.receive(.state(TogetherHostState(seq: 1, host: "Alok", track: track, playing: false,
                                               pos: 3_000, at: now.value)), from: "host-1")
        defer { guest.stop(saying: false) }

        XCTAssertFalse(player.isPlaying)
        XCTAssertEqual(player.seeks.last, 3_000)
    }

    func testTheRoomEndingEndsTheGuestsSession() {
        let (guest, _, _, now) = makeGuest()
        var latest: TogetherState?
        guest.onState = { latest = $0 }
        guest.receive(.state(TogetherHostState(seq: 1, host: "Alok", playing: false, pos: 0, at: now.value)), from: "host-1")
        XCTAssertEqual(latest?.phase, .live)
        guest.receive(.end, from: "host-1")
        XCTAssertEqual(latest?.phase, .ended)
        XCTAssertEqual(latest?.endedReason, "Alok ended the room")
    }

    // MARK: Helpers

    /// A lobby message, opened with the room code's key.
    private func lobby(_ event: TogetherEvent, _ code: TogetherCode, _ crypto: TogetherCrypto) -> TogetherMsg? {
        guard let key = crypto.codeKey(code.raw),
              let plain = crypto.open(event.content, key: key, aad: code.tag)
        else { return nil }
        return TogetherMsg.decode(plain)
    }

    private func makeGuest() -> (TogetherSession, FakePlayer, FakeTransport, TestClock) {
        let transport = FakeTransport()
        let player = FakePlayer()
        let clock = TestClock(10_000)
        let guest = TogetherSession(
            code: TogetherCode(raw: "K7QXM2PA9DTE")!,
            myName: "Sam",
            hosting: false,
            player: player,
            transport: transport,
            crypto: PassthroughTogetherCrypto(),
            clock: { clock.value }
        )
        guest.start()
        return (guest, player, transport, clock)
    }
}

// MARK: - Test doubles

/// A clock the test moves by hand, so nothing waits on real time.
final class TestClock {
    var value: Int64
    init(_ value: Int64) { self.value = value }
}

/// A transport that keeps what was said instead of sending it anywhere.
final class FakeTransport: TogetherTransport {
    var onEvent: ((TogetherEvent) -> Void)?
    var onConnected: ((Int) -> Void)?
    private(set) var events: [TogetherEvent] = []
    private var open = false

    func start() {
        open = true
        onConnected?(1)
    }

    func publish(_ event: TogetherEvent) -> Bool {
        guard open else { return false }
        events.append(event)
        return true
    }

    func close() {
        open = false
        onConnected?(0)
    }

    func wake() {}
}

/// A player that records what the room asked of it.
final class FakePlayer: TogetherPlayer {
    var isReady = true
    var currentVideoId: String?
    var isPlaying = false
    var isBuffering = false
    var positionMs: Int64 = 0
    var nextVideoIds: [String] = []
    var rate: Float = 1
    private(set) var seeks: [Int64] = []
    private(set) var added: [TogetherTrack] = []

    func play() { isPlaying = true }
    func pause() { isPlaying = false }
    func seek(toMs: Int64) { positionMs = toMs; seeks.append(toMs) }
    func setRate(_ rate: Float) { self.rate = rate }

    func playAll(_ tracks: [TogetherTrack], atMs: Int64) {
        currentVideoId = tracks.first?.id
        nextVideoIds = tracks.dropFirst().map(\.id)
        positionMs = atMs
        isPlaying = true
    }

    func replaceUpcoming(_ tracks: [TogetherTrack]) { nextVideoIds = tracks.map(\.id) }
    func addToQueue(_ track: TogetherTrack) { added.append(track) }
    func playNow(_ track: TogetherTrack) { currentVideoId = track.id; positionMs = 0; isPlaying = true }
    func skipNext() {}
    func skipPrevious() {}
}
