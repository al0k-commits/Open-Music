import Foundation
import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import OpenTuneCore

/// The JioSaavn fast path, without the network: the catalogue's DES stream
/// address, the 320 rendition, and the strict identity that keeps a remix,
/// an instrumental or a different song from playing under this one's name.
final class JioSaavnSourceTests: XCTestCase {
    private let key = Array("38346591".utf8)

    // MARK: Stream address

    func testStreamURLDecryptsToTheVerifiedFile() {
        // Produced by the same key in the Android (javax.crypto) and .NET DES
        // implementations, so a table error here would show at once.
        let info = json(#"{"320kbps":"true","encrypted_media_url":"ID2ieOjCrwfgWvL5sXl4B1ImC5QfbsDyQd+aqn5Yzr2CWldRMq984RgU7MasW8n/"}"#)
        XCTAssertEqual(JioSaavnSource.streamURL(info)?.absoluteString, "https://aac.saavncdn.com/123/abc_320.mp4")
    }

    func testDecryptMatchesTheAndroidCipher() {
        let cipher = Data(base64Encoded: "ID2ieOjCrwfgWvL5sXl4B1ImC5QfbsDyQd+aqn5Yzr2U+KewMUhPxQ==")!
        let plain = JioSaavnSource.decrypt(cipher, key: key)
        XCTAssertEqual(plain.map { String(decoding: $0, as: UTF8.self) }, "https://aac.saavncdn.com/123/abc_96.mp4")
    }

    func testRenditionIsForcedTo320() {
        XCTAssertEqual(
            JioSaavnSource.rendition320("https://aac.saavncdn.com/123/abc_96.mp4")?.absoluteString,
            "https://aac.saavncdn.com/123/abc_320.mp4"
        )
        XCTAssertEqual(
            JioSaavnSource.rendition320("https://aac.saavncdn.com/123/abc_160.mp4")?.absoluteString,
            "https://aac.saavncdn.com/123/abc_320.mp4"
        )
    }

    func testRenditionRefusesForeignHostsAndMissingRenditions() {
        XCTAssertNil(JioSaavnSource.rendition320("https://evil.example.com/123/abc_320.mp4"))
        XCTAssertNil(JioSaavnSource.rendition320("https://aac.saavncdn.com/123/abc.mp4"))
        XCTAssertNil(JioSaavnSource.rendition320("http://aac.saavncdn.com/123/abc_320.mp4"))
    }

    func testStreamURLRefusesANon320Flag() {
        let info = json(#"{"320kbps":"false","encrypted_media_url":"ID2ieOjCrwfgWvL5sXl4B1ImC5QfbsDyQd+aqn5Yzr2CWldRMq984RgU7MasW8n/"}"#)
        XCTAssertNil(JioSaavnSource.streamURL(info))
    }

    func testTotalBytesComesFromContentRange() {
        let response = HTTPURLResponse(
            url: URL(string: "https://aac.saavncdn.com/123/abc_320.mp4")!, statusCode: 206, httpVersion: nil,
            headerFields: ["Content-Range": "bytes 0-63/10500000"]
        )
        XCTAssertEqual(JioSaavnSource.totalBytes(response), 10_500_000)
    }

    func testTotalBytesFallsBackToContentLength() {
        let response = HTTPURLResponse(
            url: URL(string: "https://aac.saavncdn.com/123/abc_320.mp4")!, statusCode: 200, httpVersion: nil,
            headerFields: ["Content-Length": "10500000"]
        )
        XCTAssertEqual(JioSaavnSource.totalBytes(response), 10_500_000)
    }

    func testVerificationWantsAnAacFileAtAbout320kbps() {
        var bytes = Data([0, 0, 0, 0])
        bytes.append(contentsOf: Array("ftyp".utf8))
        bytes.append(contentsOf: [0, 0, 0, 0])
        // 10.5 MB over 262 s is ~320 kbps.
        XCTAssertTrue(JioSaavnSource.verified320(bytes, totalBytes: 10_500_000, durationMs: 262_000))
        // A 96 kbps file is too small for the length.
        XCTAssertFalse(JioSaavnSource.verified320(bytes, totalBytes: 3_200_000, durationMs: 262_000))
        // Not an MP4.
        XCTAssertFalse(JioSaavnSource.verified320(Data(repeating: 0, count: 32), totalBytes: 10_500_000, durationMs: 262_000))
        // No size to check.
        XCTAssertFalse(JioSaavnSource.verified320(bytes, totalBytes: nil, durationMs: 262_000))
    }

    // MARK: Strict matching

    func testExactRecordingMatches() {
        XCTAssertEqual(JioSaavnSource.match(track(), identity: identity()), "abc123")
    }

    func testAnotherTitleDoesNotMatch() {
        XCTAssertNil(JioSaavnSource.match(track(title: "Tum Hi Ho (Reprise)"), identity: identity()))
    }

    func testAnotherArtistDoesNotMatch() {
        XCTAssertNil(JioSaavnSource.match(track(artist: "Someone Else"), identity: identity()))
    }

    func testALengthMoreThanThreeSecondsOffDoesNotMatch() {
        XCTAssertNil(JioSaavnSource.match(track(duration: 280), identity: identity()))
        XCTAssertEqual(JioSaavnSource.match(track(duration: 265), identity: identity()), "abc123")
    }

    func testAnInstrumentalFiledUnderTheTitleDoesNotMatch() {
        // The song has no album of its own, so only the version word gives the
        // instrumental away.
        let identity = JioSaavnSource.Identity(title: "Tum Hi Ho", artist: "Arijit Singh", album: nil, durationMs: 262_000)
        XCTAssertNil(JioSaavnSource.match(track(album: "Aashiqui 2 (Instrumental)"), identity: identity))
    }

    func testANon320ResultIsSkipped() {
        XCTAssertNil(JioSaavnSource.match(track(flag: "false"), identity: identity()))
    }

    func testTheBoolean320FlagCountsToo() {
        XCTAssertEqual(JioSaavnSource.match(track(flag: "true", boolean: true), identity: identity()), "abc123")
    }

    func testCreditsKeepPerformersAndDropActors() {
        let info = json(#"{"artistMap":{"primary_artists":[{"name":"Arijit Singh"}],"featured_artists":[],"artists":[{"name":"Mithoon","role":"music"},{"name":"Aditya Roy Kapur","role":"actor"}]}}"#)
        XCTAssertEqual(JioSaavnSource.credits(info), ["Arijit Singh", "Mithoon"])
    }

    // MARK: Text

    func testEntitiesAreUnescaped() {
        XCTAssertEqual(JioSaavnSource.unescape("Rock &amp; Roll &quot;Live&quot; &#039;90s"), #"Rock & Roll "Live" '90s"#)
    }

    func testKeyIgnoresCaseAndPunctuation() {
        XCTAssertEqual(JioSaavnSource.key("  Beyonce — Halo! "), "beyonce halo")
        XCTAssertEqual(JioSaavnSource.key("Simon & Garfunkel"), "simon garfunkel")
    }

    func testKeyFoldsFullWidthTextButKeepsAccents() {
        // NFKC, as Android's: full-width Latin becomes ASCII, and a name's
        // accent is part of the name, not punctuation.
        XCTAssertEqual(JioSaavnSource.key("Ｄａｉ"), "dai")
        XCTAssertEqual(JioSaavnSource.key("Beyoncé"), "beyoncé")
    }

    // MARK: Helpers

    private func identity() -> JioSaavnSource.Identity {
        JioSaavnSource.Identity(title: "Tum Hi Ho", artist: "Arijit Singh", album: "Aashiqui 2", durationMs: 262_000)
    }

    private func track(
        title: String = "Tum Hi Ho", artist: String = "Arijit Singh", album: String = "Aashiqui 2",
        duration: Int = 262, flag: String = "true", boolean: Bool = false
    ) -> JSON {
        let flagValue = boolean ? "true" : "\"\(flag)\""
        let text = """
        {"results":[{"id":"abc123","title":"\(title)","more_info":{"320kbps":\(flagValue),"duration":\(duration),"album":"\(album)","artistMap":{"primary_artists":[{"name":"\(artist)"}],"featured_artists":[],"artists":[]}}}]}
        """
        return json(text)
    }

    private func json(_ text: String) -> JSON {
        guard let parsed = JSON.parse(Data(text.utf8)) else {
            XCTFail("The fixture is not JSON: \(text)")
            return .null
        }
        return parsed
    }
}
