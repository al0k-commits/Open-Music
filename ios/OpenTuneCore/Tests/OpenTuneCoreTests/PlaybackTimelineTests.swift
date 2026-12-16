import XCTest
@testable import OpenTuneCore

/// The iOS player's timeline: a finite song length and a stop at the real end,
/// whichever way the stream misreports itself.
final class PlaybackTimelineTests: XCTestCase {
    func testBelievableStreamDurationWins() {
        // The stream's own length, when it agrees with the metadata.
        XCTAssertEqual(PlaybackTimeline.resolveDuration(reported: 213.4, expected: 214), 213.4, accuracy: 0.001)
        XCTAssertEqual(PlaybackTimeline.resolveDuration(reported: 200, expected: nil), 200, accuracy: 0.001)
        XCTAssertEqual(PlaybackTimeline.resolveDuration(reported: nil, expected: 214), 214, accuracy: 0.001)
    }

    func testDoubledHeAacDurationFallsBackToMetadata() {
        // HE-AAC/SBR streams can report twice the song's length; so can an HLS
        // playlist that never ends. The song is not 7 minutes long.
        XCTAssertEqual(PlaybackTimeline.resolveDuration(reported: 428, expected: 214), 214, accuracy: 0.001)
        // And a container padded by a minute still stops where the song does.
        XCTAssertEqual(PlaybackTimeline.resolveDuration(reported: 280, expected: 214), 214, accuracy: 0.001)
    }

    func testIndefiniteAndNonsenseDurationsAreIgnored() {
        XCTAssertEqual(PlaybackTimeline.resolveDuration(reported: .infinity, expected: 214), 214, accuracy: 0.001)
        XCTAssertEqual(PlaybackTimeline.resolveDuration(reported: .nan, expected: 214), 214, accuracy: 0.001)
        XCTAssertEqual(PlaybackTimeline.resolveDuration(reported: -5, expected: 214), 214, accuracy: 0.001)
        XCTAssertEqual(PlaybackTimeline.resolveDuration(reported: nil, expected: nil), 0, accuracy: 0.001)
    }

    func testAContainerAFewSecondsTooLongIsClamped() {
        // +8 and +15 seconds are padded containers, not longer songs.
        XCTAssertEqual(PlaybackTimeline.resolveDuration(reported: 222, expected: 214), 214, accuracy: 0.001)
        XCTAssertEqual(PlaybackTimeline.resolveDuration(reported: 229, expected: 214), 214, accuracy: 0.001)
        // Up to two seconds is rounding, and is believed.
        XCTAssertEqual(PlaybackTimeline.resolveDuration(reported: 216, expected: 214), 216, accuracy: 0.001)
        XCTAssertEqual(PlaybackTimeline.resolveDuration(reported: 217, expected: 214), 214, accuracy: 0.001)
    }

    func testTheStreamLengthStandsInForMissingMetadata() {
        // A song with no "3:34" text: the player passes the source's own length
        // as the expected one, so a doubled container still stops at the song.
        XCTAssertEqual(PlaybackTimeline.resolveDuration(reported: 428, expected: 214), 214, accuracy: 0.001)
    }

    func testHlsPlaylistLengthIsTheSumOfItsSegments() {
        let media = """
        #EXTM3U
        #EXT-X-VERSION:3
        #EXTINF:4.0,
        a.aac
        #EXTINF:4.0,
        b.aac
        #EXTINF:3.5,
        c.aac
        #EXT-X-ENDLIST
        """
        XCTAssertEqual(PlaybackTimeline.hlsDuration(media) ?? 0, 11.5, accuracy: 0.001)
        // A master playlist has no segment lengths.
        XCTAssertNil(PlaybackTimeline.hlsDuration("#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=128000\nlow.m3u8"))
    }

    func testPositionIsHeldInsideTheSong() {
        XCTAssertEqual(PlaybackTimeline.clamp(12.5, duration: 214), 12.5, accuracy: 0.001)
        XCTAssertEqual(PlaybackTimeline.clamp(400, duration: 214), 214, accuracy: 0.001)
        XCTAssertEqual(PlaybackTimeline.clamp(-3, duration: 214), 0, accuracy: 0.001)
        XCTAssertEqual(PlaybackTimeline.clamp(.nan, duration: 214), 0, accuracy: 0.001)
        // Nothing known of the length: keep the playhead, just not negative.
        XCTAssertEqual(PlaybackTimeline.clamp(12.5, duration: 0), 12.5, accuracy: 0.001)
    }

    func testEndOfSongIsReachedJustBeforeTheLastFrame() {
        XCTAssertFalse(PlaybackTimeline.reachedEnd(213.0, duration: 214))
        XCTAssertTrue(PlaybackTimeline.reachedEnd(213.8, duration: 214))
        XCTAssertTrue(PlaybackTimeline.reachedEnd(214, duration: 214))
        // A timeline of unknown length never reports an end by itself.
        XCTAssertFalse(PlaybackTimeline.reachedEnd(500, duration: 0))
        XCTAssertFalse(PlaybackTimeline.reachedEnd(500, duration: .nan))
    }
}
