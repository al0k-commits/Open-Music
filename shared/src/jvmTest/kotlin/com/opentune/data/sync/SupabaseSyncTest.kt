package com.opentune.data.sync

import java.io.File
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class SupabaseSyncTest {
    @Test
    fun configResolveRespectsPriorityAndNeverHardcodes() {
        val temp = File.createTempFile("supabase", ".properties").apply {
            deleteOnExit()
            writeText("SUPABASE_URL=https://file.supabase.co\nSUPABASE_ANON_KEY=file-key\n")
        }
        assertNull(SupabaseConfig.resolve(localFile = null, env = { null }, prop = { null }))

        val fromFile = SupabaseConfig.resolve(localFile = temp, env = { null }, prop = { null })
        assertEquals("https://file.supabase.co", fromFile?.normalizedUrl)
        assertEquals("file-key", fromFile?.anonKey)

        val fromEnv = SupabaseConfig.resolve(
            localFile = temp,
            env = { k -> if (k == "SUPABASE_URL") "https://env.supabase.co/" else if (k == "SUPABASE_ANON_KEY") "env-key" else null },
            prop = { null },
        )
        assertEquals("https://env.supabase.co", fromEnv?.normalizedUrl)
        assertEquals("env-key", fromEnv?.anonKey)

        val fromOverride = SupabaseConfig.resolve(
            overrideUrl = "https://ui.supabase.co",
            overrideAnonKey = "ui-key",
            localFile = temp,
            env = { "https://env.supabase.co" },
            prop = { null },
        )
        assertEquals("https://ui.supabase.co", fromOverride?.normalizedUrl)
        assertEquals("ui-key", fromOverride?.anonKey)
    }

    @Test
    fun signInAndFetchSnapshotUseTransport() = runBlocking {
        val requests = mutableListOf<Pair<String, String>>()
        val transport = object : SupabaseTransport {
            override suspend fun request(method: String, url: String, headers: Map<String, String>, body: String?): SupabaseTransport.HttpResponse {
                requests += method to url
                return when {
                    url.contains("/auth/v1/token") -> SupabaseTransport.HttpResponse(
                        200,
                        """{"access_token":"jwt-1","refresh_token":"ref-1","expires_in":3600,"user":{"id":"u-1","email":"a@b.com"}}""",
                    )
                    url.contains("/rest/v1/playlists") -> SupabaseTransport.HttpResponse(
                        200,
                        """[{"id":"pl-1","user_id":"u-1","name":"Roadtrip","keep_downloaded":true,"position":0,"updated_at":100,"deleted":false}]""",
                    )
                    url.contains("/rest/v1/playlist_tracks") -> SupabaseTransport.HttpResponse(
                        200,
                        """[{"playlist_id":"pl-1","user_id":"u-1","video_id":"vid-1","title":"Song","artist":"Artist","position":0,"added_at":50,"updated_at":100}]""",
                    )
                    url.contains("/rest/v1/liked_songs") -> SupabaseTransport.HttpResponse(
                        200,
                        """[{"user_id":"u-1","video_id":"vid-2","title":"Liked","artist":"Singer","liked_at":90,"updated_at":95,"deleted":false}]""",
                    )
                    url.contains("/rest/v1/user_profiles") -> SupabaseTransport.HttpResponse(
                        200,
                        """[{"user_id":"u-1","display_name":"Alok"}]""",
                    )
                    url.contains("/rest/v1/user_settings") -> SupabaseTransport.HttpResponse(
                        200,
                        """[{"user_id":"u-1","settings_json":{"theme_mode":"DARK","audio_quality":"HIGH","updated_at_ms":500}}]""",
                    )
                    url.contains("/rest/v1/play_history") -> SupabaseTransport.HttpResponse(
                        200,
                        """[{"id":"h-1","user_id":"u-1","track_id":"vid-1","title":"Song","artist":"Artist","played_at":"2026-12-13T10:00:00Z"}]""",
                    )
                    else -> SupabaseTransport.HttpResponse(404, "{}")
                }
            }

            override fun connectWebSocket(url: String, headers: Map<String, String>, listener: SupabaseTransport.WebSocketListener) =
                object : SupabaseTransport.WebSocketConnection {
                    override fun send(text: String) = true
                    override fun close(code: Int, reason: String) = Unit
                }
        }
        val client = SupabaseSyncClient(SupabaseConfig("https://proj.supabase.co", "anon"), transport)
        val session = client.signIn("a@b.com", "secret")
        assertEquals("u-1", session.user.id)
        assertFalse(session.isExpired())

        val snapshot = client.fetchSnapshot(session)
        assertEquals(1, snapshot.playlists.size)
        assertTrue(snapshot.playlists.first().keepDownloaded)
        assertEquals(1, snapshot.tracks.size)
        assertEquals("vid-1", snapshot.tracks.first().videoId)
        assertEquals(1, snapshot.likedSongs.size)
        assertEquals("vid-2", snapshot.likedSongs.first().videoId)
        assertEquals("Alok", snapshot.profile?.displayName)
        assertEquals("DARK", client.decodeSettingsPayload(snapshot.settings)?.themeMode)
        assertEquals(1, snapshot.playHistory.size)
        assertEquals("vid-1", snapshot.playHistory.first().trackId)
    }

    @Test
    fun parsesRealtimePostgresChanges() {
        val transport = object : SupabaseTransport {
            override suspend fun request(method: String, url: String, headers: Map<String, String>, body: String?) =
                SupabaseTransport.HttpResponse(200, "")

            override fun connectWebSocket(url: String, headers: Map<String, String>, listener: SupabaseTransport.WebSocketListener) =
                object : SupabaseTransport.WebSocketConnection {
                    override fun send(text: String) = true
                    override fun close(code: Int, reason: String) = Unit
                }
        }
        val client = SupabaseSyncClient(SupabaseConfig("https://proj.supabase.co", "anon"), transport)
        val raw = """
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
        """.trimIndent()
        val ev = client.parseRealtimeEvent(raw)
        assertTrue(ev is CloudRealtimeEvent.TrackChanged)
        val tc = ev as CloudRealtimeEvent.TrackChanged
        assertEquals("INSERT", tc.eventType)
        assertNotNull(tc.record)
        assertEquals("vid-9", tc.record?.videoId)
    }
}
