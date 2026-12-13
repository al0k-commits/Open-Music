package com.opentune.data.library

import android.content.Context
import android.content.SharedPreferences
import com.opentune.core.BuildConfig
import com.opentune.data.DebugLog as Log
import com.opentune.data.download.Downloads
import com.opentune.data.sync.CloudLikedSong
import com.opentune.data.sync.CloudLibrarySnapshot
import com.opentune.data.sync.CloudPlaylist
import com.opentune.data.sync.CloudPlaylistTrack
import com.opentune.data.sync.CloudRealtimeEvent
import com.opentune.data.sync.OkHttpSupabaseTransport
import com.opentune.data.sync.SupabaseConfig
import com.opentune.data.sync.SupabaseSession
import com.opentune.data.sync.SupabaseSyncClient
import java.io.File
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json

data class CloudSyncState(
    val configured: Boolean = false,
    val signedIn: Boolean = false,
    val email: String? = null,
    val syncing: Boolean = false,
    val realtimeConnected: Boolean = false,
    val lastSyncedAt: Long = 0L,
    val error: String? = null,
    val supabaseUrl: String = "",
    val supabaseAnonKey: String = "",
)

/**
 * Coordinates cross-device Supabase Postgres + Realtime sync on Android.
 * Never blocks playback or local library operations when offline or unconfigured.
 */
object CloudSync {
    private const val TAG = "CloudSync"
    private const val PREFS = "cloud_sync"
    private const val KEY_URL = "supabase_url"
    private const val KEY_ANON = "supabase_anon_key"
    private const val KEY_LAST = "last_synced_at"

    private val json = Json { ignoreUnknownKeys = true; encodeDefaults = true }
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private val syncMutex = Mutex()

    private var appContext: Context? = null
    private var prefs: SharedPreferences? = null
    private var sessionFile: File? = null
    @Volatile private var session: SupabaseSession? = null
    @Volatile private var client: SupabaseSyncClient? = null
    @Volatile private var realtime: SupabaseSyncClient.RealtimeHandle? = null

    private val _state = MutableStateFlow(CloudSyncState())
    val state: StateFlow<CloudSyncState> = _state.asStateFlow()

    fun init(context: Context) {
        val ctx = context.applicationContext
        appContext = ctx
        prefs = ctx.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
        sessionFile = File(ctx.filesDir, "supabase-session.json")
        session = sessionFile?.takeIf { it.isFile }?.let { f ->
            runCatching { json.decodeFromString(SupabaseSession.serializer(), f.readText()) }.getOrNull()
        }
        rebuildClient()
        if (client != null && session != null) {
            scope.launch {
                runCatching { syncInternal() }
                    .onFailure { Log.w(TAG, "Initial cloud sync failed", it) }
            }
        }
    }

    fun configure(url: String, anonKey: String) {
        prefs?.edit()
            ?.putString(KEY_URL, url.trim())
            ?.putString(KEY_ANON, anonKey.trim())
            ?.apply()
        rebuildClient()
    }

    suspend fun signIn(email: String, password: String): Result<Unit> = runCatching {
        val c = client ?: error("Configure Supabase URL and Anon Key first")
        val s = c.signIn(email, password)
        saveSession(s)
        _state.update { it.copy(signedIn = true, email = s.user.email, error = null) }
        syncInternal()
        connectRealtime()
    }.onFailure { e ->
        _state.update { it.copy(error = e.message ?: "Sign-in failed") }
    }

    suspend fun signUp(email: String, password: String): Result<Boolean> = runCatching {
        val c = client ?: error("Configure Supabase URL and Anon Key first")
        val s = c.signUp(email, password)
        if (s != null) {
            saveSession(s)
            _state.update { it.copy(signedIn = true, email = s.user.email, error = null) }
            syncInternal()
            connectRealtime()
            true
        } else {
            _state.update { it.copy(error = "Check your email to confirm your account, then sign in.") }
            false
        }
    }.onFailure { e ->
        _state.update { it.copy(error = e.message ?: "Sign-up failed") }
    }

    fun signOut() {
        realtime?.close()
        realtime = null
        saveSession(null)
        _state.update { it.copy(signedIn = false, email = null, realtimeConnected = false, error = null) }
    }

    fun syncNow() {
        scope.launch {
            runCatching { syncInternal() }
                .onFailure { e ->
                    Log.w(TAG, "Manual sync failed", e)
                    _state.update { it.copy(syncing = false, error = e.message ?: "Sync failed") }
                }
        }
    }

    // ---- Hooks called by LibraryStore on local mutations ------------------------

    fun onPlaylistUpserted(playlist: LocalPlaylist, position: Int) {
        scope.launch {
            withValidSession { c, s ->
                c.upsertPlaylist(s, playlist.toCloud(position))
                if (playlist.songs.isNotEmpty()) {
                    c.upsertPlaylistTracks(s, playlist.toCloudTracks())
                }
            }
        }
    }

    fun onPlaylistDeleted(playlistId: String, updatedAt: Long = System.currentTimeMillis()) {
        scope.launch {
            withValidSession { c, s ->
                c.softDeletePlaylist(s, playlistId, updatedAt)
            }
        }
    }

    fun onPlaylistTracksChanged(playlist: LocalPlaylist) {
        scope.launch {
            withValidSession { c, s ->
                c.upsertPlaylist(s, playlist.toCloud(0))
                c.upsertPlaylistTracks(s, playlist.toCloudTracks())
            }
        }
    }

    fun onPlaylistTrackRemoved(playlistId: String, videoId: String) {
        scope.launch {
            withValidSession { c, s ->
                c.deletePlaylistTrack(s, playlistId, videoId)
            }
        }
    }

    fun onLikedChanged(song: SongRef, liked: Boolean, likedAt: Long) {
        scope.launch {
            withValidSession { c, s ->
                val now = System.currentTimeMillis()
                if (liked) {
                    c.upsertLikedSong(
                        s,
                        CloudLikedSong(
                            videoId = song.videoId,
                            title = song.title,
                            artist = song.artist,
                            thumbnailUrl = song.thumbnailUrl,
                            durationText = song.durationText,
                            albumName = song.albumName,
                            likedAt = likedAt,
                            updatedAt = now,
                            deleted = false,
                        ),
                    )
                } else {
                    c.softDeleteLikedSong(s, song.videoId, now)
                }
            }
        }
    }

    // ---- Sync & Realtime --------------------------------------------------------

    private suspend fun syncInternal() {
        syncMutex.withLock {
            val c = client ?: return@withLock
            val raw = session ?: return@withLock
            _state.update { it.copy(syncing = true, error = null) }
            val s = c.ensureValidSession(raw)
            if (s != raw) saveSession(s)

            val remote = c.fetchSnapshot(s)
            val merged = LibraryStore.mergeCloudSnapshot(remote)

            // Push local-only or newer items to cloud
            val remotePlaylists = remote.playlists.associateBy { it.id }
            merged.playlists.forEachIndexed { idx, p ->
                val rp = remotePlaylists[p.id]
                if (rp == null || p.updatedAt > rp.updatedAt) {
                    c.upsertPlaylist(s, p.toCloud(idx))
                    if (p.songs.isNotEmpty()) c.upsertPlaylistTracks(s, p.toCloudTracks())
                }
            }
            val remoteLiked = remote.likedSongs.associateBy { it.videoId }
            merged.liked.forEach { song ->
                val rl = remoteLiked[song.videoId]
                if (rl == null || rl.deleted) {
                    c.upsertLikedSong(
                        s,
                        CloudLikedSong(
                            videoId = song.videoId,
                            title = song.title,
                            artist = song.artist,
                            thumbnailUrl = song.thumbnailUrl,
                            durationText = song.durationText,
                            albumName = song.albumName,
                            likedAt = song.likedAt,
                            updatedAt = System.currentTimeMillis(),
                            deleted = false,
                        ),
                    )
                }
            }

            queueKeepDownloadedPlaylists(merged.playlists)
            val now = System.currentTimeMillis()
            prefs?.edit()?.putLong(KEY_LAST, now)?.apply()
            _state.update { it.copy(syncing = false, lastSyncedAt = now, error = null) }
            if (realtime == null) connectRealtime()
        }
    }

    private fun connectRealtime() {
        val c = client ?: return
        val s = session ?: return
        realtime?.close()
        realtime = c.connectRealtime(
            session = s,
            scope = scope,
            onEvent = { ev -> handleRealtimeEvent(ev) },
            onStateChanged = { connected -> _state.update { it.copy(realtimeConnected = connected) } },
        )
    }

    private fun handleRealtimeEvent(ev: CloudRealtimeEvent) {
        when (ev) {
            is CloudRealtimeEvent.PlaylistChanged -> {
                val r = ev.record ?: return
                LibraryStore.applyCloudPlaylist(r)
                if (r.keepDownloaded && !r.deleted) {
                    LibraryStore.playlist(r.id)?.let { queueKeepDownloadedPlaylists(listOf(it)) }
                }
            }
            is CloudRealtimeEvent.TrackChanged -> {
                LibraryStore.applyCloudTrackEvent(ev.eventType, ev.record, ev.oldRecord)
                val pid = ev.record?.playlistId ?: return
                val playlist = LibraryStore.playlist(pid) ?: return
                if (playlist.keepDownloaded) {
                    queueKeepDownloadedPlaylists(listOf(playlist))
                }
            }
            is CloudRealtimeEvent.LikedChanged -> {
                val r = ev.record ?: return
                LibraryStore.applyCloudLiked(r)
            }
        }
    }

    fun queueKeepDownloadedPlaylists(playlists: List<LocalPlaylist>) {
        val ctx = appContext ?: return
        playlists.filter { it.keepDownloaded }.forEach { playlist ->
            playlist.songs.forEach { ref ->
                Downloads.enqueue(ctx, ref.toSong())
            }
        }
    }

    private fun rebuildClient() {
        val savedUrl = prefs?.getString(KEY_URL, null)
        val savedKey = prefs?.getString(KEY_ANON, null)
        val cfg = SupabaseConfig.resolve(
            overrideUrl = savedUrl,
            overrideAnonKey = savedKey,
            buildUrl = BuildConfig.SUPABASE_URL,
            buildAnonKey = BuildConfig.SUPABASE_ANON_KEY,
        )
        client = cfg?.let { SupabaseSyncClient(it, OkHttpSupabaseTransport) }
        _state.update {
            it.copy(
                configured = cfg != null,
                signedIn = session != null,
                email = session?.user?.email,
                lastSyncedAt = prefs?.getLong(KEY_LAST, 0L) ?: 0L,
                supabaseUrl = cfg?.normalizedUrl ?: savedUrl.orEmpty(),
                supabaseAnonKey = cfg?.anonKey ?: savedKey.orEmpty(),
            )
        }
    }

    private fun saveSession(s: SupabaseSession?) {
        session = s
        val f = sessionFile ?: return
        if (s == null) {
            f.delete()
        } else {
            runCatching { f.writeText(json.encodeToString(s)) }
        }
    }

    private suspend inline fun withValidSession(block: (SupabaseSyncClient, SupabaseSession) -> Unit) {
        val c = client ?: return
        val raw = session ?: return
        runCatching {
            val s = c.ensureValidSession(raw)
            if (s != raw) saveSession(s)
            block(c, s)
        }.onFailure { e ->
            Log.w(TAG, "Cloud sync push failed", e)
        }
    }

    private fun LocalPlaylist.toCloud(position: Int) = CloudPlaylist(
        id = id,
        name = name,
        coverUrl = coverUrl,
        spotifyId = spotifyId,
        keepDownloaded = keepDownloaded,
        position = position,
        updatedAt = updatedAt.takeIf { it > 0L } ?: createdAt,
        deleted = false,
    )

    private fun LocalPlaylist.toCloudTracks(): List<CloudPlaylistTrack> {
        val now = System.currentTimeMillis()
        return songs.mapIndexed { idx, s ->
            CloudPlaylistTrack(
                playlistId = id,
                videoId = s.videoId,
                title = s.title,
                artist = s.artist,
                thumbnailUrl = s.thumbnailUrl,
                durationText = s.durationText,
                albumName = s.albumName,
                position = idx,
                addedAt = s.addedAt,
                updatedAt = now,
            )
        }
    }
}
