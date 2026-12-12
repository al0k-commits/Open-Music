import XCTest
@testable import OpenTuneCore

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
}
