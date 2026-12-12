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
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonArray
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.decodeFromJsonElement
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
        return parseSession(res)
    }

    suspend fun signUp(email: String, password: String): SupabaseSession? {
        val body = buildJsonObject {
            put("email", email.trim())
            put("password", password)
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
        if (parsed.accessToken == null || parsed.refreshToken == null || parsed.user == null) {
            // Email confirmation enabled on project: caller should inform user to verify email.
            return null
        }
        return SupabaseSession(
            accessToken = parsed.accessToken,
            refreshToken = parsed.refreshToken,
            expiresAtEpochSec = parsed.expiresAt ?: ((System.currentTimeMillis() / 1000L) + (parsed.expiresIn ?: 3600L)),
            user = parsed.user,
        )
    }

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
        CloudLibrarySnapshot(
            playlists = playlistsDef.await(),
            tracks = tracksDef.await(),
            likedSongs = likedDef.await(),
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
            for (table in listOf("playlists", "playlist_tracks", "liked_songs")) {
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
