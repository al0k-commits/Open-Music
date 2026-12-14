import XCTest
@testable import OpenTuneCore
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/** Answers HTTP from a closure, so the auth tests never touch the network. */
final class StubURLProtocol: URLProtocol {
    static var handler: ((URLRequest) throws -> (Int, Data))?
    static var seen: [URLRequest] = []

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.seen.append(request)
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        do {
            let (code, data) = try handler(request)
            let response = HTTPURLResponse(
                url: request.url ?? URL(string: "https://proj.supabase.co")!,
                statusCode: code,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

func stubbedClient() -> SupabaseSyncClient {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [StubURLProtocol.self]
    return SupabaseSyncClient(
        config: SupabaseConfig(url: "https://proj.supabase.co", anonKey: "anon"),
        urlSession: URLSession(configuration: config)
    )
}

final class SupabaseSyncTests: XCTestCase {
    func testConfigResolveRespectsPriorityAndNeverHardcodes() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("supabase.json")
        try JSONEncoder().encode(SupabaseConfig(url: "https://file.supabase.co", anonKey: "file-key")).write(to: file)

        XCTAssertNil(SupabaseConfig.resolve(localFile: nil, environment: [:], infoDictionary: nil))

        let fromFile = SupabaseConfig.resolve(localFile: file, environment: [:], infoDictionary: nil)
        XCTAssertEqual(fromFile?.normalizedUrl, "https://file.supabase.co")
        XCTAssertEqual(fromFile?.anonKey, "file-key")

        let fromEnv = SupabaseConfig.resolve(
            localFile: file,
            environment: ["SUPABASE_URL": "https://env.supabase.co/", "SUPABASE_ANON_KEY": "env-key"],
            infoDictionary: nil
        )
        XCTAssertEqual(fromEnv?.normalizedUrl, "https://env.supabase.co")
        XCTAssertEqual(fromEnv?.anonKey, "env-key")

        let fromOverride = SupabaseConfig.resolve(
            overrideUrl: "https://ui.supabase.co",
            overrideAnonKey: "ui-key",
            localFile: file,
            environment: ["SUPABASE_URL": "https://env.supabase.co", "SUPABASE_ANON_KEY": "env-key"],
            infoDictionary: nil
        )
        XCTAssertEqual(fromOverride?.normalizedUrl, "https://ui.supabase.co")
        XCTAssertEqual(fromOverride?.anonKey, "ui-key")
    }

    func testParsesRealtimePostgresChanges() {
        let client = SupabaseSyncClient(config: SupabaseConfig(url: "https://proj.supabase.co", anonKey: "anon"))
        let raw = """
        {
          "topic": "realtime:public:cloud-sync",
          "event": "postgres_changes",
          "payload": {
            "data": {
              "table": "playlist_tracks",
              "type": "INSERT",
              "record": {
                "playlist_id": "pl-1",
                "user_id": "u-1",
                "video_id": "vid-9",
                "title": "New Track",
                "artist": "Act",
                "position": 2,
                "added_at": 123,
                "updated_at": 124
              }
            }
          }
        }
        """
        let ev = client.parseRealtimeEvent(raw)
        if case let .trackChanged(eventType, record, _, _) = ev {
            XCTAssertEqual(eventType, "INSERT")
            XCTAssertEqual(record?.videoId, "vid-9")
        } else {
            XCTFail("Expected trackChanged event")
        }
    }

    // MARK: 6-digit email OTP

    private func json(_ text: String) -> Data { Data(text.utf8) }

    override func setUp() {
        super.setUp()
        StubURLProtocol.seen = []
        StubURLProtocol.handler = nil
    }

    func testSignUpWithoutSessionNeedsTheEmailedCode() async throws {
        StubURLProtocol.handler = { _ in
            (200, self.json(#"{"user":{"id":"u-2","email":"new@b.com"}}"#))
        }
        let outcome = try await stubbedClient().signUp(email: "new@b.com", password: "secret", displayName: "Alok")
        guard case let .needsEmailConfirmation(email) = outcome else {
            return XCTFail("Expected needsEmailConfirmation")
        }
        XCTAssertEqual(email, "new@b.com")
        XCTAssertEqual(StubURLProtocol.seen.first?.url?.path, "/auth/v1/signup")
    }

    func testSignUpWithSessionSignsStraightIn() async throws {
        StubURLProtocol.handler = { _ in
            (200, self.json(#"{"access_token":"jwt-2","refresh_token":"ref-2","expires_in":3600,"user":{"id":"u-3","email":"done@b.com"}}"#))
        }
        let outcome = try await stubbedClient().signUp(email: "done@b.com", password: "secret")
        guard case let .signedIn(session) = outcome else {
            return XCTFail("Expected signedIn")
        }
        XCTAssertEqual(session.user.id, "u-3")
    }

    func testVerifyPostsTheSixDigitCodeAndReturnsASession() async throws {
        StubURLProtocol.handler = { _ in
            (200, self.json(#"{"access_token":"jwt-3","refresh_token":"ref-3","expires_in":3600,"user":{"id":"u-4","email":"new@b.com"}}"#))
        }
        let session = try await stubbedClient().verifyEmailOtp(email: "new@b.com", code: " 123456 ")
        XCTAssertEqual(session.user.id, "u-4")
        XCTAssertEqual(StubURLProtocol.seen.first?.url?.path, "/auth/v1/verify")
        let body = StubURLProtocol.seen.first.map { Self.body($0) } ?? ""
        XCTAssertTrue(body.contains("\"token\":\"123456\""), body)
        XCTAssertTrue(body.contains("\"type\":\"signup\""), body)
    }

    func testVerifyRetriesWithEmailTypeWhenSignupIsRefused() async throws {
        var calls = 0
        StubURLProtocol.handler = { _ in
            calls += 1
            if calls == 1 {
                return (400, self.json(#"{"error":"invalid type"}"#))
            }
            return (200, self.json(#"{"access_token":"jwt-4","refresh_token":"ref-4","expires_in":3600,"user":{"id":"u-5","email":"new@b.com"}}"#))
        }
        let session = try await stubbedClient().verifyEmailOtp(email: "new@b.com", code: "654321")
        XCTAssertEqual(session.user.id, "u-5")
        XCTAssertEqual(calls, 2)
        let secondBody = StubURLProtocol.seen.last.map { Self.body($0) } ?? ""
        XCTAssertTrue(secondBody.contains("\"type\":\"email\""), secondBody)
    }

    func testAWrongCodeSaysSoPlainly() async {
        StubURLProtocol.handler = { _ in (403, self.json(#"{"error":"token expired"}"#)) }
        do {
            _ = try await stubbedClient().verifyEmailOtp(email: "new@b.com", code: "000000")
            XCTFail("Expected a failure")
        } catch let error as SupabaseError {
            XCTAssertEqual(error.message, invalidCodeMessage)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testResendAsksForAnotherSignUpCode() async throws {
        StubURLProtocol.handler = { _ in (200, self.json("{}")) }
        try await stubbedClient().resendSignUpOtp(email: "new@b.com")
        XCTAssertEqual(StubURLProtocol.seen.single()?.url?.path, "/auth/v1/resend")
    }

    func testSigningInToAnUnconfirmedAccountAsksForTheCode() async {
        StubURLProtocol.handler = { _ in
            (400, self.json(#"{"error":"email_not_confirmed","error_description":"Email not confirmed"}"#))
        }
        do {
            _ = try await stubbedClient().signIn(email: "new@b.com", password: "secret")
            XCTFail("Expected EmailNotConfirmedError")
        } catch let error as EmailNotConfirmedError {
            XCTAssertEqual(error.email, "new@b.com")
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    /// The request's body, which URLSession hands over as a stream.
    private static func body(_ request: URLRequest) -> String {
        if let body = request.httpBody { return String(decoding: body, as: UTF8.self) }
        guard let stream = request.httpBodyStream else { return "" }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 1024)
        while stream.hasBytesAvailable {
            let read = stream.read(&buffer, maxLength: buffer.count)
            if read <= 0 { break }
            data.append(buffer, count: read)
        }
        return String(decoding: data, as: UTF8.self)
    }
}

private extension Array {
    func single() -> Element? { count == 1 ? first : nil }
}
