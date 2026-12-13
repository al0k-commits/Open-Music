package com.opentune.desktop

import com.opentune.core.BuildConfig
import com.opentune.data.settings.AppSettings
import com.opentune.data.settings.AudioQuality
import com.opentune.data.settings.PlayerBackground
import com.opentune.data.settings.ThemeMode
import com.opentune.data.sync.CloudLikedSong
import com.opentune.data.sync.CloudPlayHistoryEntry
import com.opentune.data.sync.CloudPlaylist
import com.opentune.data.sync.CloudPlaylistTrack
import com.opentune.data.sync.CloudRealtimeEvent
import com.opentune.data.sync.CloudSettingsPayload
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
    val buildConfigured: Boolean = false,
    val signedIn: Boolean = false,
    val email: String? = null,
    val displayName: String? = null,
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
    private val metaFile = File(dir, "supabase-meta.properties")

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
        val name = s.user.displayName ?: readMeta("display_name")
        if (!name.isNullOrBlank()) writeMeta("display_name", name)
        _state.update { it.copy(signedIn = true, email = s.user.email, displayName = name, error = null) }
        syncInternal()
        connectRealtime()
    }.onFailure { e ->
        _state.update { it.copy(error = e.message ?: "Sign-in failed") }
    }

    suspend fun signUp(email: String, password: String, displayName: String? = null): Result<Boolean> = runCatching {
        val c = client ?: error("Configure SUPABASE_URL and SUPABASE_ANON_KEY first")
        val cleanName = displayName?.trim()?.takeIf { it.isNotEmpty() }
        if (cleanName != null) writeMeta("display_name", cleanName)
        val s = c.signUp(email, password, cleanName)
        if (s != null) {
            saveSession(s)
            val resolvedName = cleanName ?: s.user.displayName
            _state.update { it.copy(signedIn = true, email = s.user.email, displayName = resolvedName, error = null) }
            if (resolvedName != null) runCatching { c.upsertProfile(s, resolvedName) }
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
        _state.update { it.copy(signedIn = false, email = null, displayName = null, realtimeConnected = false, error = null) }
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

            // Sync user_profiles
            val localName = readMeta("display_name")?.takeIf { it.isNotBlank() } ?: s.user.displayName
            val remoteName = remote.profile?.displayName?.takeIf { it.isNotBlank() }
            val resolvedName = remoteName ?: localName
            if (resolvedName != null) {
                writeMeta("display_name", resolvedName)
                _state.update { it.copy(displayName = resolvedName) }
            }
            if (remoteName == null && localName != null) {
                runCatching { c.upsertProfile(s, localName) }
            }

            // Sync user_settings
            val localSettingsAt = readMeta("settings_at")?.toLongOrNull() ?: 0L
            val remoteSettings = c.decodeSettingsPayload(remote.settings)
            if (remoteSettings != null && remoteSettings.updatedAtMs > localSettingsAt) {
                applyRemoteSettings(remoteSettings)
                writeMeta("settings_at", remoteSettings.updatedAtMs.toString())
            } else {
                val payload = buildLocalSettingsPayload()
                runCatching { c.upsertSettings(s, payload) }
                writeMeta("settings_at", payload.updatedAtMs.toString())
            }

            // Sync play_history (latest 500 plays)
            val localHistory = Library.history(500).map { r ->
                CloudPlayHistoryEntry(
                    trackId = r.videoId,
                    title = r.title,
                    artist = r.artist,
                    album = r.albumName,
                    thumbnailUrl = r.thumbnailUrl,
                    durationMs = r.listenedMs.takeIf { it > 0L },
                    playedAt = java.time.Instant.ofEpochMilli(r.playedAt).toString(),
                )
            }
            if (localHistory.isNotEmpty()) {
                runCatching { c.upsertPlayHistory(s, localHistory) }
            }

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
            is CloudRealtimeEvent.ProfileChanged -> {
                val name = ev.record?.displayName?.takeIf { it.isNotBlank() } ?: return
                writeMeta("display_name", name)
                _state.update { it.copy(displayName = name) }
            }
            is CloudRealtimeEvent.SettingsChanged -> {
                val c = client ?: return
                val payload = c.decodeSettingsPayload(ev.record) ?: return
                applyRemoteSettings(payload)
                writeMeta("settings_at", payload.updatedAtMs.toString())
            }
            is CloudRealtimeEvent.HistoryChanged -> Unit
        }
    }

    private fun buildLocalSettingsPayload(): CloudSettingsPayload {
        val theme = AppSettings.theme.value
        val pb = AppSettings.playback.value
        val lyrics = AppSettings.lyrics.value
        return CloudSettingsPayload(
            themeMode = theme.mode.name,
            accentColor = theme.seedColor.toLong(),
            layout = theme.playerBackground.name,
            audioQuality = pb.wifiQuality.name,
            lyricsSourceOrder = lyrics.sources.map { it.source.name },
            lyricsSynced = lyrics.preferWordSynced,
            updatedAtMs = System.currentTimeMillis(),
        )
    }

    private fun applyRemoteSettings(payload: CloudSettingsPayload) {
        val mode = payload.themeMode?.let { m -> ThemeMode.entries.firstOrNull { it.name.equals(m, ignoreCase = true) } }
        val seed = payload.accentColor?.toInt()
        if (mode != null || seed != null) {
            AppSettings.updateTheme { t -> t.copy(mode = mode ?: t.mode, seedColor = seed ?: t.seedColor) }
        }
        val bg = payload.layout?.let { l -> PlayerBackground.entries.firstOrNull { it.name.equals(l, ignoreCase = true) } }
        if (bg != null) AppSettings.updateTheme { it.copy(playerBackground = bg) }
        val quality = payload.audioQuality?.let { q -> AudioQuality.entries.firstOrNull { it.name.equals(q, ignoreCase = true) } }
        if (quality != null) AppSettings.updatePlayback { it.copy(wifiQuality = quality) }
        if (payload.lyricsSynced != null) AppSettings.updateLyrics { it.copy(preferWordSynced = payload.lyricsSynced) }
    }

    private fun readMeta(key: String): String? {
        if (!metaFile.isFile) return null
        val p = Properties()
        runCatching { metaFile.inputStream().use { p.load(it) } }
        return p.getProperty(key)
    }

    private fun writeMeta(key: String, value: String) {
        val p = Properties()
        if (metaFile.isFile) runCatching { metaFile.inputStream().use { p.load(it) } }
        p.setProperty(key, value)
        runCatching { metaFile.outputStream().use { p.store(it, "OpenMusic cloud sync metadata") } }
    }

    private fun rebuildClient() {
        val cfg = SupabaseConfig.resolve(
            buildUrl = BuildConfig.SUPABASE_URL,
            buildAnonKey = BuildConfig.SUPABASE_ANON_KEY,
            localFile = configFile,
        )
        client = cfg?.let { SupabaseSyncClient(it, OkHttpSupabaseTransport) }
        val localProps = Properties().apply {
            if (configFile.isFile) runCatching { configFile.inputStream().use(::load) }
        }
        val buildConfigured = BuildConfig.SUPABASE_URL.isNotBlank() && BuildConfig.SUPABASE_ANON_KEY.isNotBlank()
        _state.update {
            it.copy(
                configured = cfg != null,
                buildConfigured = buildConfigured,
                signedIn = session != null,
                email = session?.user?.email,
                displayName = session?.user?.displayName ?: readMeta("display_name"),
                lastSyncedAt = System.currentTimeMillis(),
                supabaseUrl = localProps.getProperty("SUPABASE_URL").orEmpty(),
                supabaseAnonKey = localProps.getProperty("SUPABASE_ANON_KEY").orEmpty(),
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
