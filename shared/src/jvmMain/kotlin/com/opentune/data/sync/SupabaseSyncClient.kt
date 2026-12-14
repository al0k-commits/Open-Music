package com.opentune.data.sync

import java.net.URLEncoder
import java.nio.charset.StandardCharsets
import java.util.concurrent.atomic.AtomicInteger
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.async
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.buildJsonArray
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.decodeFromJsonElement
import kotlinx.serialization.json.encodeToJsonElement
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.put

/**
 * Supabase Auth + PostgREST + Phoenix Realtime client shared by Android and Desktop.
 * Uses [SupabaseTransport] (OkHttp-backed) so it contains no `java.net.http` dependency.
 */
class SupabaseSyncClient(
    private val config: SupabaseConfig,
    private val transport: SupabaseTransport,
) {
    private val json = Json {
        ignoreUnknownKeys = true
        encodeDefaults = true
        explicitNulls = false
    }
    private val refCounter = AtomicInteger(1)

    // ---- Auth (/auth/v1) ---------------------------------------------------------

    suspend fun signIn(email: String, password: String): SupabaseSession {
        val body = buildJsonObject {
            put("email", email.trim())
            put("password", password)
        }.toString()
        val res = transport.request(
            method = "POST",
            url = "${config.normalizedUrl}/auth/v1/token?grant_type=password",
            headers = baseHeaders(),
            body = body,
        )
        // The account exists but its email was never confirmed: the app asks
        // for the 6-digit code instead of calling this wrong credentials.
        if (!res.isSuccessful && looksUnconfirmed(res.body)) throw EmailNotConfirmed(email.trim())
        return parseSession(res)
    }

    suspend fun signUp(email: String, password: String, displayName: String? = null): SignUpResult {
        val cleanName = displayName?.trim()?.takeIf { it.isNotEmpty() }
        val body = buildJsonObject {
            put("email", email.trim())
            put("password", password)
            if (cleanName != null) {
                put("data", buildJsonObject { put("display_name", cleanName) })
            }
        }.toString()
        val res = transport.request(
            method = "POST",
            url = "${config.normalizedUrl}/auth/v1/signup",
            headers = baseHeaders(),
            body = body,
        )
        if (!res.isSuccessful) {
            throw SupabaseException(res.code, extractError(res.body))
        }
        val parsed = json.decodeFromString(AuthTokenResponse.serializer(), res.body)
        if (parsed.accessToken == null || parsed.refreshToken == null) {
            // "Confirm email" is on: Supabase mailed a 6-digit code instead
            // of handing back a session.
            return SignUpResult.NeedsEmailConfirmation(parsed.user?.email ?: email.trim())
        }
        val user = parsed.user ?: throw SupabaseException(res.code, "Missing user")
        return SignUpResult.SignedIn(
            SupabaseSession(
                accessToken = parsed.accessToken,
                refreshToken = parsed.refreshToken,
                expiresAtEpochSec = parsed.expiresAt ?: ((System.currentTimeMillis() / 1000L) + (parsed.expiresIn ?: 3600L)),
                user = user,
            ),
        )
    }

    /**
     * Confirms a sign-up with the 6-digit code Supabase emailed, and signs in.
     * Throws [SupabaseException] with a message to show if the code is wrong.
     */
    suspend fun verifyEmailOtp(email: String, code: String): SupabaseSession {
        val clean = email.trim()
        val token = code.filter { it.isDigit() }
        if (token.length !in 4..10) throw SupabaseException(400, INVALID_CODE_MESSAGE)
        var res = verifyRequest(clean, token, "signup")
        // Some projects record a sign-up's code as "email" rather than "signup".
        if (!res.isSuccessful && res.code in 400..422) {
            val retried = verifyRequest(clean, token, "email")
            if (retried.isSuccessful || retried.code < 500) res = retried
        }
        if (!res.isSuccessful) {
            val message = if (res.code in 400..499) INVALID_CODE_MESSAGE else extractError(res.body)
            throw SupabaseException(res.code, message)
        }
        // A verified sign-up comes back as a full session; an already
        // confirmed address can answer with just the user, so sign in after.
        val parsed = runCatching { json.decodeFromString(AuthTokenResponse.serializer(), res.body) }.getOrNull()
        if (parsed?.accessToken != null && parsed.refreshToken != null && parsed.user != null) {
            return SupabaseSession(
                accessToken = parsed.accessToken,
                refreshToken = parsed.refreshToken,
                expiresAtEpochSec = parsed.expiresAt ?: ((System.currentTimeMillis() / 1000L) + (parsed.expiresIn ?: 3600L)),
                user = parsed.user,
            )
        }
        throw SupabaseException(res.code, INVALID_CODE_MESSAGE)
    }

    /** Sends a fresh sign-up code to [email]. */
    suspend fun resendSignUpOtp(email: String) {
        val res = transport.request(
            method = "POST",
            url = "${config.normalizedUrl}/auth/v1/resend",
            headers = baseHeaders(),
            body = buildJsonObject {
                put("email", email.trim())
                put("type", "signup")
            }.toString(),
        )
        requireSuccess(res)
    }

    private suspend fun verifyRequest(email: String, token: String, type: String) = transport.request(
        method = "POST",
        url = "${config.normalizedUrl}/auth/v1/verify",
        headers = baseHeaders(),
        body = buildJsonObject {
            put("email", email)
            put("token", token)
            put("type", type)
        }.toString(),
    )

    /** Whether an auth error says the address exists but was never confirmed. */
    private fun looksUnconfirmed(body: String) =
        body.contains("email_not_confirmed", ignoreCase = true) ||
            body.contains("email not confirmed", ignoreCase = true) ||
            body.contains("email_not_verified", ignoreCase = true)

    suspend fun refreshSession(refreshToken: String): SupabaseSession {
        val body = buildJsonObject {
            put("refresh_token", refreshToken)
        }.toString()
        val res = transport.request(
            method = "POST",
            url = "${config.normalizedUrl}/auth/v1/token?grant_type=refresh_token",
            headers = baseHeaders(),
            body = body,
        )
        return parseSession(res)
    }

    suspend fun ensureValidSession(session: SupabaseSession): SupabaseSession =
        if (session.isExpired()) refreshSession(session.refreshToken) else session

    // ---- PostgREST (/rest/v1) ----------------------------------------------------

    suspend fun fetchSnapshot(session: SupabaseSession): CloudLibrarySnapshot = coroutineScope {
        val uid = encode(session.user.id)
        val headers = authHeaders(session)
        val playlistsDef = async {
            val res = transport.request(
                "GET",
                "${config.normalizedUrl}/rest/v1/playlists?user_id=eq.$uid&select=*&order=position.asc",
                headers,
            )
            requireSuccess(res)
            json.decodeFromString<List<CloudPlaylist>>(res.body)
        }
        val tracksDef = async {
            val res = transport.request(
                "GET",
                "${config.normalizedUrl}/rest/v1/playlist_tracks?user_id=eq.$uid&select=*&order=position.asc",
                headers,
            )
            requireSuccess(res)
            json.decodeFromString<List<CloudPlaylistTrack>>(res.body)
        }
        val likedDef = async {
            val res = transport.request(
                "GET",
                "${config.normalizedUrl}/rest/v1/liked_songs?user_id=eq.$uid&select=*&order=liked_at.desc",
                headers,
            )
            requireSuccess(res)
            json.decodeFromString<List<CloudLikedSong>>(res.body)
        }
        val profileDef = async {
            runCatching {
                val res = transport.request(
                    "GET",
                    "${config.normalizedUrl}/rest/v1/user_profiles?user_id=eq.$uid&select=*&limit=1",
                    headers,
                )
                if (!res.isSuccessful) return@runCatching null
                json.decodeFromString<List<CloudUserProfile>>(res.body).firstOrNull()
            }.getOrNull()
        }
        val settingsDef = async {
            runCatching {
                val res = transport.request(
                    "GET",
                    "${config.normalizedUrl}/rest/v1/user_settings?user_id=eq.$uid&select=*&limit=1",
                    headers,
                )
                if (!res.isSuccessful) return@runCatching null
                json.decodeFromString<List<CloudUserSettings>>(res.body).firstOrNull()
            }.getOrNull()
        }
        val historyDef = async {
            runCatching {
                val res = transport.request(
                    "GET",
                    "${config.normalizedUrl}/rest/v1/play_history?user_id=eq.$uid&select=*&order=played_at.desc&limit=500",
                    headers,
                )
                if (!res.isSuccessful) return@runCatching emptyList()
                json.decodeFromString<List<CloudPlayHistoryEntry>>(res.body)
            }.getOrDefault(emptyList())
        }
        CloudLibrarySnapshot(
            playlists = playlistsDef.await(),
            tracks = tracksDef.await(),
            likedSongs = likedDef.await(),
            profile = profileDef.await(),
            settings = settingsDef.await(),
            playHistory = historyDef.await(),
        )
    }

    suspend fun upsertPlaylist(session: SupabaseSession, playlist: CloudPlaylist) {
        val payload = playlist.copy(userId = session.user.id)
        val res = transport.request(
            method = "POST",
            url = "${config.normalizedUrl}/rest/v1/playlists?on_conflict=user_id,id",
            headers = authHeaders(session, prefer = "resolution=merge-duplicates,return=minimal"),
            body = json.encodeToString(listOf(payload)),
        )
        requireSuccess(res)
    }

    suspend fun softDeletePlaylist(session: SupabaseSession, playlistId: String, updatedAt: Long) {
        val body = buildJsonObject {
            put("deleted", true)
            put("updated_at", updatedAt)
        }.toString()
        val res = transport.request(
            method = "PATCH",
            url = "${config.normalizedUrl}/rest/v1/playlists?user_id=eq.${encode(session.user.id)}&id=eq.${encode(playlistId)}",
            headers = authHeaders(session, prefer = "return=minimal"),
            body = body,
        )
        requireSuccess(res)
    }

    suspend fun upsertPlaylistTracks(session: SupabaseSession, tracks: List<CloudPlaylistTrack>) {
        if (tracks.isEmpty()) return
        val payload = tracks.map { it.copy(userId = session.user.id) }
        val res = transport.request(
            method = "POST",
            url = "${config.normalizedUrl}/rest/v1/playlist_tracks?on_conflict=user_id,playlist_id,video_id",
            headers = authHeaders(session, prefer = "resolution=merge-duplicates,return=minimal"),
            body = json.encodeToString(payload),
        )
        requireSuccess(res)
    }

    suspend fun deletePlaylistTrack(session: SupabaseSession, playlistId: String, videoId: String) {
        val res = transport.request(
            method = "DELETE",
            url = "${config.normalizedUrl}/rest/v1/playlist_tracks?user_id=eq.${encode(session.user.id)}&playlist_id=eq.${encode(playlistId)}&video_id=eq.${encode(videoId)}",
            headers = authHeaders(session, prefer = "return=minimal"),
        )
        requireSuccess(res)
    }

    suspend fun upsertLikedSong(session: SupabaseSession, liked: CloudLikedSong) {
        val payload = liked.copy(userId = session.user.id)
        val res = transport.request(
            method = "POST",
            url = "${config.normalizedUrl}/rest/v1/liked_songs?on_conflict=user_id,video_id",
            headers = authHeaders(session, prefer = "resolution=merge-duplicates,return=minimal"),
            body = json.encodeToString(listOf(payload)),
        )
        requireSuccess(res)
    }

    suspend fun softDeleteLikedSong(session: SupabaseSession, videoId: String, updatedAt: Long) {
        val body = buildJsonObject {
            put("deleted", true)
            put("updated_at", updatedAt)
        }.toString()
        val res = transport.request(
            method = "PATCH",
            url = "${config.normalizedUrl}/rest/v1/liked_songs?user_id=eq.${encode(session.user.id)}&video_id=eq.${encode(videoId)}",
            headers = authHeaders(session, prefer = "return=minimal"),
            body = body,
        )
        requireSuccess(res)
    }

    suspend fun upsertProfile(session: SupabaseSession, displayName: String?, avatarUrl: String? = null) {
        val payload = CloudUserProfile(
            userId = session.user.id,
            displayName = displayName?.trim()?.takeIf { it.isNotEmpty() },
            avatarUrl = avatarUrl,
        )
        val res = transport.request(
            method = "POST",
            url = "${config.normalizedUrl}/rest/v1/user_profiles?on_conflict=user_id",
            headers = authHeaders(session, prefer = "resolution=merge-duplicates,return=minimal"),
            body = json.encodeToString(listOf(payload)),
        )
        requireSuccess(res)
    }

    suspend fun upsertSettings(session: SupabaseSession, settings: CloudSettingsPayload) {
        val obj = json.encodeToJsonElement(settings).jsonObject
        val row = CloudUserSettings(userId = session.user.id, settingsJson = obj)
        val res = transport.request(
            method = "POST",
            url = "${config.normalizedUrl}/rest/v1/user_settings?on_conflict=user_id",
            headers = authHeaders(session, prefer = "resolution=merge-duplicates,return=minimal"),
            body = json.encodeToString(listOf(row)),
        )
        requireSuccess(res)
    }

    fun decodeSettingsPayload(settings: CloudUserSettings?): CloudSettingsPayload? {
        val raw = settings?.settingsJson ?: return null
        return runCatching { json.decodeFromJsonElement<CloudSettingsPayload>(raw) }.getOrNull()
    }

    suspend fun upsertPlayHistory(session: SupabaseSession, entries: List<CloudPlayHistoryEntry>) {
        if (entries.isEmpty()) return
        val capped = entries.take(500).map { it.copy(id = null, userId = session.user.id) }
        val res = transport.request(
            method = "POST",
            url = "${config.normalizedUrl}/rest/v1/play_history?on_conflict=user_id,track_id,played_at",
            headers = authHeaders(session, prefer = "resolution=ignore-duplicates,return=minimal"),
            body = json.encodeToString(capped),
        )
        requireSuccess(res)
    }

    // ---- Phoenix Realtime WebSocket (/realtime/v1) -------------------------------

    fun connectRealtime(
        session: SupabaseSession,
        scope: CoroutineScope,
        onEvent: (CloudRealtimeEvent) -> Unit,
        onStateChanged: (Boolean) -> Unit = {},
    ): RealtimeHandle {
        val wsBase = config.normalizedUrl
            .replaceFirst("https://", "wss://")
            .replaceFirst("http://", "ws://")
        val wsUrl = "$wsBase/realtime/v1/websocket?apikey=${encode(config.anonKey)}&vsn=1.0.0"

        var heartbeatJob: Job? = null
        val conn = transport.connectWebSocket(
            url = wsUrl,
            headers = mapOf("apikey" to config.anonKey),
            listener = object : SupabaseTransport.WebSocketListener {
                override fun onOpen(connection: SupabaseTransport.WebSocketConnection) {
                    val join = buildJoinPayload(session.user.id, session.accessToken, refCounter.getAndIncrement().toString())
                    connection.send(join)
                    onStateChanged(true)
                    heartbeatJob?.cancel()
                    heartbeatJob = scope.launch {
                        while (isActive) {
                            delay(25_000L)
                            val hb = buildJsonObject {
                                put("topic", "phoenix")
                                put("event", "heartbeat")
                                put("payload", buildJsonObject {})
                                put("ref", refCounter.getAndIncrement().toString())
                            }.toString()
                            if (!connection.send(hb)) break
                        }
                    }
                }

                override fun onMessage(text: String) {
                    parseRealtimeEvent(text)?.let(onEvent)
                }

                override fun onClosed(code: Int, reason: String) {
                    heartbeatJob?.cancel()
                    onStateChanged(false)
                }

                override fun onFailure(error: Throwable) {
                    heartbeatJob?.cancel()
                    onStateChanged(false)
                }
            },
        )
        return RealtimeHandle {
            heartbeatJob?.cancel()
            conn.close()
        }
    }

    internal fun buildJoinPayload(userId: String, accessToken: String, ref: String): String {
        val filter = "user_id=eq.$userId"
        val changes = buildJsonArray {
            for (table in listOf("playlists", "playlist_tracks", "liked_songs", "user_profiles", "user_settings", "play_history")) {
                add(buildJsonObject {
                    put("event", "*")
                    put("schema", "public")
                    put("table", table)
                    put("filter", filter)
                })
            }
        }
        return buildJsonObject {
            put("topic", "realtime:public:cloud-sync")
            put("event", "phx_join")
            put("payload", buildJsonObject {
                put("config", buildJsonObject {
                    put("postgres_changes", changes)
                })
                put("access_token", accessToken)
            })
            put("ref", ref)
        }.toString()
    }

    internal fun parseRealtimeEvent(raw: String): CloudRealtimeEvent? {
        val root = runCatching { json.parseToJsonElement(raw).jsonObject }.getOrNull() ?: return null
        if (root["event"]?.jsonPrimitive?.content != "postgres_changes") return null
        val data = root["payload"]?.jsonObject?.get("data")?.jsonObject ?: return null
        val table = data["table"]?.jsonPrimitive?.content ?: return null
        val eventType = data["type"]?.jsonPrimitive?.content ?: return null
        val recordEl: JsonElement? = data["record"]
        val oldEl: JsonObject? = data["old_record"] as? JsonObject
        return when (table) {
            "playlists" -> CloudRealtimeEvent.PlaylistChanged(
                eventType,
                recordEl?.takeIf { it is JsonObject }?.let { json.decodeFromJsonElement<CloudPlaylist>(it) },
            )
            "playlist_tracks" -> CloudRealtimeEvent.TrackChanged(
                eventType,
                recordEl?.takeIf { it is JsonObject }?.let { json.decodeFromJsonElement<CloudPlaylistTrack>(it) },
                oldEl,
            )
            "liked_songs" -> CloudRealtimeEvent.LikedChanged(
                eventType,
                recordEl?.takeIf { it is JsonObject }?.let { json.decodeFromJsonElement<CloudLikedSong>(it) },
            )
            "user_profiles" -> CloudRealtimeEvent.ProfileChanged(
                eventType,
                recordEl?.takeIf { it is JsonObject }?.let { json.decodeFromJsonElement<CloudUserProfile>(it) },
            )
            "user_settings" -> CloudRealtimeEvent.SettingsChanged(
                eventType,
                recordEl?.takeIf { it is JsonObject }?.let { json.decodeFromJsonElement<CloudUserSettings>(it) },
            )
            "play_history" -> CloudRealtimeEvent.HistoryChanged(
                eventType,
                recordEl?.takeIf { it is JsonObject }?.let { json.decodeFromJsonElement<CloudPlayHistoryEntry>(it) },
            )
            else -> null
        }
    }

    fun interface RealtimeHandle {
        fun close()
    }

    private fun parseSession(res: SupabaseTransport.HttpResponse): SupabaseSession {
        if (!res.isSuccessful) {
            throw SupabaseException(res.code, extractError(res.body))
        }
        val parsed = json.decodeFromString(AuthTokenResponse.serializer(), res.body)
        val access = parsed.accessToken ?: throw SupabaseException(res.code, "Missing access_token")
        val refresh = parsed.refreshToken ?: throw SupabaseException(res.code, "Missing refresh_token")
        val user = parsed.user ?: throw SupabaseException(res.code, "Missing user")
        val expiresAt = parsed.expiresAt ?: ((System.currentTimeMillis() / 1000L) + (parsed.expiresIn ?: 3600L))
        return SupabaseSession(
            accessToken = access,
            refreshToken = refresh,
            expiresAtEpochSec = expiresAt,
            user = user,
        )
    }

    private fun extractError(body: String): String {
        val obj = runCatching { json.parseToJsonElement(body).jsonObject }.getOrNull()
        return obj?.get("error_description")?.jsonPrimitive?.content
            ?: obj?.get("msg")?.jsonPrimitive?.content
            ?: obj?.get("message")?.jsonPrimitive?.content
            ?: obj?.get("error")?.jsonPrimitive?.content
            ?: body.ifBlank { "Supabase request failed" }
    }

    private fun requireSuccess(res: SupabaseTransport.HttpResponse) {
        if (!res.isSuccessful) throw SupabaseException(res.code, extractError(res.body))
    }

    private fun baseHeaders(): Map<String, String> = mapOf(
        "apikey" to config.anonKey,
        "Content-Type" to "application/json",
    )

    private fun authHeaders(session: SupabaseSession, prefer: String? = null): Map<String, String> = buildMap {
        put("apikey", config.anonKey)
        put("Authorization", "Bearer ${session.accessToken}")
        put("Content-Type", "application/json")
        if (prefer != null) put("Prefer", prefer)
    }

    private fun encode(v: String): String = URLEncoder.encode(v, StandardCharsets.UTF_8.name())
}

class SupabaseException(val statusCode: Int, message: String) : Exception("Supabase ($statusCode): $message")

/** The message shown for a wrong, used or expired 6-digit code. */
const val INVALID_CODE_MESSAGE = "Invalid or expired code. Double-check the 6-digit code or tap Resend."

/** The account exists but its email hasn't been confirmed yet. */
class EmailNotConfirmed(val email: String) : Exception("Email not confirmed")

/** What a sign-up gave back: a session, or a mailed code still to enter. */
sealed interface SignUpResult {
    data class SignedIn(val session: SupabaseSession) : SignUpResult
    data class NeedsEmailConfirmation(val email: String) : SignUpResult
}
