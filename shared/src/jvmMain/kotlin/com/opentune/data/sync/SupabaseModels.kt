package com.opentune.data.sync

import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.contentOrNull

/** Persisted Supabase Auth session (email/password sign-in + refresh token). */
@Serializable
data class SupabaseSession(
    @SerialName("access_token") val accessToken: String,
    @SerialName("refresh_token") val refreshToken: String,
    @SerialName("expires_at") val expiresAtEpochSec: Long = 0L,
    val user: SupabaseUser,
) {
    fun isExpired(nowEpochSec: Long = System.currentTimeMillis() / 1000L, skewSec: Long = 60L): Boolean =
        expiresAtEpochSec > 0L && nowEpochSec + skewSec >= expiresAtEpochSec
}

@Serializable
data class SupabaseUser(
    val id: String,
    val email: String? = null,
    @SerialName("user_metadata") val userMetadata: JsonObject? = null,
) {
    val displayName: String?
        get() = userMetadata?.get("display_name")
            ?.let { (it as? JsonPrimitive)?.contentOrNull }
            ?.trim()
            ?.takeIf { it.isNotEmpty() }
}

@Serializable
internal data class AuthTokenResponse(
    @SerialName("access_token") val accessToken: String? = null,
    @SerialName("refresh_token") val refreshToken: String? = null,
    @SerialName("expires_in") val expiresIn: Long? = null,
    @SerialName("expires_at") val expiresAt: Long? = null,
    val user: SupabaseUser? = null,
    val msg: String? = null,
    @SerialName("error_description") val errorDescription: String? = null,
    val error: String? = null,
)

@Serializable
data class CloudPlaylist(
    val id: String,
    @SerialName("user_id") val userId: String? = null,
    val name: String,
    @SerialName("cover_url") val coverUrl: String? = null,
    @SerialName("spotify_id") val spotifyId: String? = null,
    @SerialName("keep_downloaded") val keepDownloaded: Boolean = false,
    val position: Int = 0,
    @SerialName("updated_at") val updatedAt: Long = 0L,
    val deleted: Boolean = false,
)

@Serializable
data class CloudPlaylistTrack(
    @SerialName("playlist_id") val playlistId: String,
    @SerialName("user_id") val userId: String? = null,
    @SerialName("video_id") val videoId: String,
    val title: String,
    val artist: String,
    @SerialName("thumbnail_url") val thumbnailUrl: String? = null,
    @SerialName("duration_text") val durationText: String? = null,
    @SerialName("album_name") val albumName: String? = null,
    val position: Int = 0,
    @SerialName("added_at") val addedAt: Long = 0L,
    @SerialName("updated_at") val updatedAt: Long = 0L,
)

@Serializable
data class CloudLikedSong(
    @SerialName("user_id") val userId: String? = null,
    @SerialName("video_id") val videoId: String,
    val title: String,
    val artist: String,
    @SerialName("thumbnail_url") val thumbnailUrl: String? = null,
    @SerialName("duration_text") val durationText: String? = null,
    @SerialName("album_name") val albumName: String? = null,
    @SerialName("liked_at") val likedAt: Long = 0L,
    @SerialName("updated_at") val updatedAt: Long = 0L,
    val deleted: Boolean = false,
)

@Serializable
data class CloudUserProfile(
    @SerialName("user_id") val userId: String? = null,
    @SerialName("display_name") val displayName: String? = null,
    @SerialName("avatar_url") val avatarUrl: String? = null,
    @SerialName("updated_at") val updatedAt: String? = null,
)

@Serializable
data class CloudSettingsPayload(
    @SerialName("theme_mode") val themeMode: String? = null,
    @SerialName("accent_color") val accentColor: Long? = null,
    @SerialName("layout") val layout: String? = null,
    @SerialName("audio_quality") val audioQuality: String? = null,
    @SerialName("lyrics_source_order") val lyricsSourceOrder: List<String>? = null,
    @SerialName("lyrics_synced") val lyricsSynced: Boolean? = null,
    @SerialName("updated_at_ms") val updatedAtMs: Long = 0L,
)

@Serializable
data class CloudUserSettings(
    @SerialName("user_id") val userId: String? = null,
    @SerialName("settings_json") val settingsJson: JsonObject,
    @SerialName("updated_at") val updatedAt: String? = null,
)

@Serializable
data class CloudPlayHistoryEntry(
    val id: String? = null,
    @SerialName("user_id") val userId: String? = null,
    @SerialName("track_id") val trackId: String,
    val title: String,
    val artist: String,
    val album: String? = null,
    @SerialName("thumbnail_url") val thumbnailUrl: String? = null,
    @SerialName("duration_ms") val durationMs: Long? = null,
    @SerialName("played_at") val playedAt: String,
)

/** Full snapshot fetched from Supabase for initial/manual sync. */
@Serializable
data class CloudLibrarySnapshot(
    val playlists: List<CloudPlaylist> = emptyList(),
    val tracks: List<CloudPlaylistTrack> = emptyList(),
    val likedSongs: List<CloudLikedSong> = emptyList(),
    val profile: CloudUserProfile? = null,
    val settings: CloudUserSettings? = null,
    val playHistory: List<CloudPlayHistoryEntry> = emptyList(),
)

/** Realtime change event delivered from Supabase Postgres Changes over WebSocket. */
sealed interface CloudRealtimeEvent {
    data class PlaylistChanged(val eventType: String, val record: CloudPlaylist?) : CloudRealtimeEvent
    data class TrackChanged(val eventType: String, val record: CloudPlaylistTrack?, val oldRecord: JsonObject? = null) : CloudRealtimeEvent
    data class LikedChanged(val eventType: String, val record: CloudLikedSong?) : CloudRealtimeEvent
    data class ProfileChanged(val eventType: String, val record: CloudUserProfile?) : CloudRealtimeEvent
    data class SettingsChanged(val eventType: String, val record: CloudUserSettings?) : CloudRealtimeEvent
    data class HistoryChanged(val eventType: String, val record: CloudPlayHistoryEntry?) : CloudRealtimeEvent
}
