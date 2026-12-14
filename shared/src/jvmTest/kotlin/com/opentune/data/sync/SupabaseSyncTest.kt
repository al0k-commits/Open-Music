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

    /** A transport that records what was asked and answers from [answer]. */
    private class StubTransport(private val answer: (String, String) -> SupabaseTransport.HttpResponse) : SupabaseTransport {
        val calls = mutableListOf<Pair<String, String>>()
        override suspend fun request(method: String, url: String, headers: Map<String, String>, body: String?): SupabaseTransport.HttpResponse {
            calls += method to url
            return answer(url, body.orEmpty())
        }

        override fun connectWebSocket(url: String, headers: Map<String, String>, listener: SupabaseTransport.WebSocketListener) =
            object : SupabaseTransport.WebSocketConnection {
                override fun send(text: String) = true
                override fun close(code: Int, reason: String) = Unit
            }
    }

    @Test
    fun signUpWithoutSessionAsksForTheEmailedCode() = runBlocking {
        val transport = StubTransport { url, _ ->
            when {
                url.endsWith("/auth/v1/signup") -> SupabaseTransport.HttpResponse(
                    200,
                    """{"user":{"id":"u-2","email":"new@b.com"}}""",
                )
                else -> SupabaseTransport.HttpResponse(404, "{}")
            }
        }
        val client = SupabaseSyncClient(SupabaseConfig("https://proj.supabase.co", "anon"), transport)
        val result = client.signUp("new@b.com", "secret", "Alok")
        assertTrue(result is SignUpResult.NeedsEmailConfirmation)
        assertEquals("new@b.com", (result as SignUpResult.NeedsEmailConfirmation).email)
    }

    @Test
    fun signUpWithSessionSignsStraightIn() = runBlocking {
        val transport = StubTransport { _, _ ->
            SupabaseTransport.HttpResponse(
                200,
                """{"access_token":"jwt-2","refresh_token":"ref-2","expires_in":3600,"user":{"id":"u-3","email":"done@b.com"}}""",
            )
        }
        val client = SupabaseSyncClient(SupabaseConfig("https://proj.supabase.co", "anon"), transport)
        val result = client.signUp("done@b.com", "secret")
        assertTrue(result is SignUpResult.SignedIn)
        assertEquals("u-3", (result as SignUpResult.SignedIn).session.user.id)
    }

    @Test
    fun verifyPostsTheSixDigitCodeAndReturnsASession() = runBlocking {
        val transport = StubTransport { url, body ->
            when {
                url.endsWith("/auth/v1/verify") -> SupabaseTransport.HttpResponse(
                    200,
                    """{"access_token":"jwt-3","refresh_token":"ref-3","expires_in":3600,"user":{"id":"u-4","email":"new@b.com"}}""",
                )
                else -> SupabaseTransport.HttpResponse(404, "{}")
            }
        }
        val client = SupabaseSyncClient(SupabaseConfig("https://proj.supabase.co", "anon"), transport)
        val session = client.verifyEmailOtp("new@b.com", " 123456 ")
        assertEquals("u-4", session.user.id)
        assertEquals("/auth/v1/verify", transport.calls.first().second.substringAfter("proj.supabase.co"))
        assertTrue(transport.calls.isNotEmpty())
    }

    @Test
    fun verifyRetriesWithEmailTypeWhenSignupIsRefused() = runBlocking {
        var verifies = 0
        val transport = StubTransport { url, body ->
            when {
                url.endsWith("/auth/v1/verify") -> {
                    verifies++
                    if (body.contains("\"type\":\"signup\"")) {
                        SupabaseTransport.HttpResponse(400, """{"error":"invalid type"}""")
                    } else {
                        SupabaseTransport.HttpResponse(
                            200,
                            """{"access_token":"jwt-4","refresh_token":"ref-4","expires_in":3600,"user":{"id":"u-5","email":"new@b.com"}}""",
                        )
                    }
                }
                else -> SupabaseTransport.HttpResponse(404, "{}")
            }
        }
        val client = SupabaseSyncClient(SupabaseConfig("https://proj.supabase.co", "anon"), transport)
        val session = client.verifyEmailOtp("new@b.com", "654321")
        assertEquals("u-5", session.user.id)
        assertEquals(2, verifies)
    }

    @Test
    fun aWrongCodeSaysSoPlainly() = runBlocking {
        val transport = StubTransport { url, _ ->
            if (url.endsWith("/auth/v1/verify")) SupabaseTransport.HttpResponse(403, """{"error":"token expired"}""")
            else SupabaseTransport.HttpResponse(404, "{}")
        }
        val client = SupabaseSyncClient(SupabaseConfig("https://proj.supabase.co", "anon"), transport)
        val failure = runCatching { client.verifyEmailOtp("new@b.com", "000000") }.exceptionOrNull()
        assertTrue(failure is SupabaseException)
        assertEquals(INVALID_CODE_MESSAGE, (failure as SupabaseException).message?.removePrefix("Supabase (403): "))
    }

    @Test
    fun resendAsksForAnotherSignUpCode() = runBlocking {
        val transport = StubTransport { _, _ -> SupabaseTransport.HttpResponse(200, "{}") }
        val client = SupabaseSyncClient(SupabaseConfig("https://proj.supabase.co", "anon"), transport)
        client.resendSignUpOtp("new@b.com")
        assertEquals("/auth/v1/resend", transport.calls.single().second.substringAfter("proj.supabase.co"))
    }

    @Test
    fun signingInToAnUnconfirmedAccountAsksForTheCode() = runBlocking {
        val transport = StubTransport { url, _ ->
            if (url.contains("/auth/v1/token")) {
                SupabaseTransport.HttpResponse(400, """{"error":"email_not_confirmed","error_description":"Email not confirmed"}""")
            } else {
                SupabaseTransport.HttpResponse(404, "{}")
            }
        }
        val client = SupabaseSyncClient(SupabaseConfig("https://proj.supabase.co", "anon"), transport)
        val failure = runCatching { client.signIn("new@b.com", "secret") }.exceptionOrNull()
        assertTrue(failure is EmailNotConfirmed)
        assertEquals("new@b.com", (failure as EmailNotConfirmed).email)
    }
}
