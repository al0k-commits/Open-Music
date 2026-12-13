package com.opentune.desktop

import com.opentune.core.BuildConfig
import com.opentune.data.sync.CloudLikedSong
import com.opentune.data.sync.CloudPlaylist
import com.opentune.data.sync.CloudPlaylistTrack
import com.opentune.data.sync.CloudRealtimeEvent
import com.opentune.data.sync.OkHttpSupabaseTransport
import com.opentune.data.sync.SupabaseConfig
import com.opentune.data.sync.SupabaseSession
import com.opentune.data.sync.SupabaseSyncClient
import java.io.File
import java.util.Properties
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

data class DesktopCloudSyncState(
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
 * Coordinates cross-device Supabase Postgres + Realtime sync on Windows/macOS/Linux Desktop.
 */
object DesktopCloudSync {
    private val json = Json { ignoreUnknownKeys = true; encodeDefaults = true }
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private val syncMutex = Mutex()

    private val dir = DataDir.root.apply { mkdirs() }
    private val configFile = File(dir, "supabase.properties")
    private val sessionFile = File(dir, "supabase-session.json")

    @Volatile private var session: SupabaseSession? = null
    @Volatile private var client: SupabaseSyncClient? = null
    @Volatile private var realtime: SupabaseSyncClient.RealtimeHandle? = null

    private val _state = MutableStateFlow(DesktopCloudSyncState())
    val state: StateFlow<DesktopCloudSyncState> = _state.asStateFlow()

    fun start() {
        session = sessionFile.takeIf { it.isFile }?.let { f ->
            runCatching { json.decodeFromString(SupabaseSession.serializer(), f.readText()) }.getOrNull()
        }
        rebuildClient()
        if (client != null && session != null) {
            scope.launch {
                runCatching { syncInternal() }
                    .onFailure { System.err.println("DesktopCloudSync: initial sync failed: $it") }
            }
        }
    }

    fun configure(url: String, anonKey: String) {
        val props = Properties().apply {
            setProperty("SUPABASE_URL", url.trim())
            setProperty("SUPABASE_ANON_KEY", anonKey.trim())
        }
        runCatching { configFile.outputStream().use { props.store(it, "OpenMusic Supabase config") } }
        rebuildClient()
    }

    suspend fun signIn(email: String, password: String): Result<Unit> = runCatching {
        val c = client ?: error("Configure SUPABASE_URL and SUPABASE_ANON_KEY first")
        val s = c.signIn(email, password)
        saveSession(s)
        _state.update { it.copy(signedIn = true, email = s.user.email, error = null) }
        syncInternal()
        connectRealtime()
    }.onFailure { e ->
        _state.update { it.copy(error = e.message ?: "Sign-in failed") }
    }

    suspend fun signUp(email: String, password: String): Result<Boolean> = runCatching {
        val c = client ?: error("Configure SUPABASE_URL and SUPABASE_ANON_KEY first")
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
                    _state.update { it.copy(syncing = false, error = e.message ?: "Sync failed") }
                }
        }
    }

    // ---- Hooks called by Library on local mutations -----------------------------

    fun onPlaylistUpserted(playlist: Library.Playlist, position: Int) {
        scope.launch {
            withValidSession { c, s ->
                c.upsertPlaylist(s, playlist.toCloud(position))
                if (playlist.songs.isNotEmpty()) c.upsertPlaylistTracks(s, playlist.toCloudTracks())
            }
        }
    }

    fun onPlaylistDeleted(playlistId: String) {
        scope.launch {
            withValidSession { c, s ->
                c.softDeletePlaylist(s, playlistId, System.currentTimeMillis())
            }
        }
    }

    fun onPlaylistTracksChanged(playlist: Library.Playlist) {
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

    fun onLikedChanged(song: Library.Saved, liked: Boolean, likedAt: Long) {
        scope.launch {
            withValidSession { c, s ->
                val now = System.currentTimeMillis()
                if (liked) {
                    c.upsertLikedSong(
                        s,
                        CloudLikedSong(
                            videoId = song.id,
                            title = song.title,
                            artist = song.artist,
                            thumbnailUrl = song.cover,
                            durationText = song.length,
                            albumName = song.album,
                            likedAt = likedAt,
                            updatedAt = now,
                            deleted = false,
                        ),
                    )
                } else {
                    c.softDeleteLikedSong(s, song.id, now)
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
            Library.mergeCloudSnapshot(remote)

            val remotePlaylists = remote.playlists.associateBy { it.id }
            Library.playlists.value.forEachIndexed { idx, p ->
                val rp = remotePlaylists[p.id]
                if (rp == null || p.updatedAt > rp.updatedAt) {
                    c.upsertPlaylist(s, p.toCloud(idx))
                    if (p.songs.isNotEmpty()) c.upsertPlaylistTracks(s, p.toCloudTracks())
                }
            }
            val remoteLiked = remote.likedSongs.associateBy { it.videoId }
            Library.liked.value.forEach { song ->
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
                            likedAt = System.currentTimeMillis(),
                            updatedAt = System.currentTimeMillis(),
                            deleted = false,
                        ),
                    )
                }
            }

            Library.playlists.value.forEach { DesktopDownloads.enqueuePlaylist(it) }
            _state.update { it.copy(syncing = false, lastSyncedAt = System.currentTimeMillis(), error = null) }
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
                Library.applyCloudPlaylist(r)
                if (r.keepDownloaded && !r.deleted) {
                    Library.playlists.value.firstOrNull { it.id == r.id }?.let { DesktopDownloads.enqueuePlaylist(it) }
                }
            }
            is CloudRealtimeEvent.TrackChanged -> {
                Library.applyCloudTrackEvent(ev.eventType, ev.record, ev.oldRecord)
                val pid = ev.record?.playlistId ?: return
                Library.playlists.value.firstOrNull { it.id == pid }?.let { DesktopDownloads.enqueuePlaylist(it) }
            }
            is CloudRealtimeEvent.LikedChanged -> {
                val r = ev.record ?: return
                Library.applyCloudLiked(r)
            }
        }
    }

    private fun rebuildClient() {
        val cfg = SupabaseConfig.resolve(
            buildUrl = BuildConfig.SUPABASE_URL,
            buildAnonKey = BuildConfig.SUPABASE_ANON_KEY,
            localFile = configFile,
        )
        client = cfg?.let { SupabaseSyncClient(it, OkHttpSupabaseTransport) }
        _state.update {
            it.copy(
                configured = cfg != null,
                signedIn = session != null,
                email = session?.user?.email,
                supabaseUrl = cfg?.normalizedUrl.orEmpty(),
                supabaseAnonKey = cfg?.anonKey.orEmpty(),
            )
        }
    }

    private fun saveSession(s: SupabaseSession?) {
        session = s
        if (s == null) sessionFile.delete()
        else runCatching { sessionFile.writeText(json.encodeToString(s)) }
    }

    private suspend inline fun withValidSession(block: (SupabaseSyncClient, SupabaseSession) -> Unit) {
        val c = client ?: return
        val raw = session ?: return
        runCatching {
            val s = c.ensureValidSession(raw)
            if (s != raw) saveSession(s)
            block(c, s)
        }.onFailure { e ->
            System.err.println("DesktopCloudSync: push failed: $e")
        }
    }

    private fun Library.Playlist.toCloud(position: Int) = CloudPlaylist(
        id = id,
        name = name,
        keepDownloaded = keepDownloaded,
        position = position,
        updatedAt = updatedAt.takeIf { it > 0L } ?: System.currentTimeMillis(),
        deleted = false,
    )

    private fun Library.Playlist.toCloudTracks(): List<CloudPlaylistTrack> {
        val now = System.currentTimeMillis()
        return songs.mapIndexed { idx, s ->
            CloudPlaylistTrack(
                playlistId = id,
                videoId = s.id,
                title = s.title,
                artist = s.artist,
                thumbnailUrl = s.cover,
                durationText = s.length,
                albumName = s.album,
                position = idx,
                addedAt = now,
                updatedAt = now,
            )
        }
    }
}
