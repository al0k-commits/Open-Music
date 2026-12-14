package com.opentune.data.library

import android.content.Context
import android.content.SharedPreferences
import com.opentune.core.BuildConfig
import com.opentune.data.DebugLog as Log
import com.opentune.data.download.Downloads
import com.opentune.data.history.History
import com.opentune.data.history.PlayRecord
import com.opentune.data.settings.AppSettings
import com.opentune.data.settings.AudioQuality
import com.opentune.data.settings.LyricsSource
import com.opentune.data.settings.PlayerBackground
import com.opentune.data.settings.ThemeMode
import com.opentune.data.sync.CloudLikedSong
import com.opentune.data.sync.CloudLibrarySnapshot
import com.opentune.data.sync.CloudPlayHistoryEntry
import com.opentune.data.sync.CloudPlaylist
import com.opentune.data.sync.CloudPlaylistTrack
import com.opentune.data.sync.CloudRealtimeEvent
import com.opentune.data.sync.CloudSettingsPayload
import com.opentune.data.sync.EmailNotConfirmed
import com.opentune.data.sync.INVALID_CODE_MESSAGE
import com.opentune.data.sync.OkHttpSupabaseTransport
import com.opentune.data.sync.SignUpResult
import com.opentune.data.sync.SupabaseConfig
import com.opentune.data.sync.SupabaseException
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
    /** Waiting for the 6-digit code Supabase emailed at sign-up. */
    val needsOtp: Boolean = false,
    val pendingEmail: String? = null,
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
    private const val KEY_SETTINGS_AT = "settings_synced_at"
    private const val KEY_DISPLAY_NAME = "display_name"

    private val json = Json { ignoreUnknownKeys = true; encodeDefaults = true }
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private val syncMutex = Mutex()

    private var appContext: Context? = null
    private var prefs: SharedPreferences? = null
    private var sessionFile: File? = null
    @Volatile private var session: SupabaseSession? = null
    @Volatile private var client: SupabaseSyncClient? = null
    @Volatile private var realtime: SupabaseSyncClient.RealtimeHandle? = null
    @Volatile private var resolved: SupabaseConfig? = null

    /**
     * The Supabase project this install is set up with, when it has one.
     * Listen Together carries its rooms over the same project's Realtime.
     */
    val supabaseConfig: SupabaseConfig? get() = resolved?.takeIf { it.isConfigured() }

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

    suspend fun signIn(email: String, password: String): Result<Boolean> = runCatching {
        val c = client ?: error("Configure Supabase URL and Anon Key first")
        val s = try {
            c.signIn(email, password)
        } catch (e: EmailNotConfirmed) {
            // The account is real, its email just isn't confirmed: go on to
            // the 6-digit code instead of calling this a wrong password.
            _state.update { it.copy(needsOtp = true, pendingEmail = e.email, email = e.email, error = null) }
            return@runCatching false
        }
        saveSession(s)
        val name = s.user.displayName ?: prefs?.getString(KEY_DISPLAY_NAME, null)
        if (!name.isNullOrBlank()) prefs?.edit()?.putString(KEY_DISPLAY_NAME, name)?.apply()
        _state.update {
            it.copy(signedIn = true, email = s.user.email, displayName = name, error = null, needsOtp = false, pendingEmail = null)
        }
        syncInternal()
        connectRealtime()
        true
    }.onFailure { e ->
        _state.update { it.copy(error = e.message ?: "Sign-in failed") }
    }

    suspend fun signUp(email: String, password: String, displayName: String? = null): Result<Boolean> = runCatching {
        val c = client ?: error("Configure Supabase URL and Anon Key first")
        val cleanName = displayName?.trim()?.takeIf { it.isNotEmpty() }
        if (cleanName != null) prefs?.edit()?.putString(KEY_DISPLAY_NAME, cleanName)?.apply()
        when (val result = c.signUp(email, password, cleanName)) {
            is SignUpResult.SignedIn -> {
                val s = result.session
                saveSession(s)
                val resolvedName = cleanName ?: s.user.displayName
                _state.update {
                    it.copy(signedIn = true, email = s.user.email, displayName = resolvedName, error = null, needsOtp = false, pendingEmail = null)
                }
                if (resolvedName != null) runCatching { c.upsertProfile(s, resolvedName) }
                syncInternal()
                connectRealtime()
                true
            }
            is SignUpResult.NeedsEmailConfirmation -> {
                _state.update {
                    it.copy(needsOtp = true, pendingEmail = result.email, email = result.email, error = null)
                }
                false
            }
        }
    }.onFailure { e ->
        _state.update { it.copy(error = e.message ?: "Sign-up failed") }
    }

    /** Confirms a sign-up with the code Supabase emailed, and signs in. */
    suspend fun verifyEmail(email: String, code: String): Result<Unit> = runCatching {
        val c = client ?: error("Configure Supabase URL and Anon Key first")
        val s = c.verifyEmailOtp(email, code)
        saveSession(s)
        val name = prefs?.getString(KEY_DISPLAY_NAME, null) ?: s.user.displayName
        if (name != null) runCatching { c.upsertProfile(s, name) }
        _state.update {
            it.copy(
                signedIn = true,
                email = s.user.email ?: email.trim(),
                displayName = name,
                needsOtp = false,
                pendingEmail = null,
                error = null,
            )
        }
        syncInternal()
        connectRealtime()
    }.onFailure { e ->
        val message = if (e is SupabaseException && e.statusCode in 400..499) INVALID_CODE_MESSAGE
        else e.message ?: INVALID_CODE_MESSAGE
        _state.update { it.copy(error = message) }
    }

    /** Sends another sign-up code to [email]. */
    suspend fun resendOtp(email: String): Result<Unit> = runCatching {
        val c = client ?: error("Configure Supabase URL and Anon Key first")
        c.resendSignUpOtp(email)
    }.onFailure { e ->
        _state.update { it.copy(error = e.message ?: "Couldn't resend the code") }
    }

    /** Leaves the code step, to correct the email address. */
    fun backFromOtp() {
        _state.update { it.copy(needsOtp = false, pendingEmail = null, error = null) }
    }

    fun signOut() {
        realtime?.close()
        realtime = null
        saveSession(null)
        _state.update {
            it.copy(
                signedIn = false, email = null, displayName = null, realtimeConnected = false, error = null,
                needsOtp = false, pendingEmail = null,
            )
        }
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

            // Sync user_profiles
            val localName = prefs?.getString(KEY_DISPLAY_NAME, null)?.takeIf { it.isNotBlank() } ?: s.user.displayName
            val remoteName = remote.profile?.displayName?.takeIf { it.isNotBlank() }
            val resolvedName = remoteName ?: localName
            if (resolvedName != null) {
                prefs?.edit()?.putString(KEY_DISPLAY_NAME, resolvedName)?.apply()
                _state.update { it.copy(displayName = resolvedName) }
            }
            if (remoteName == null && localName != null) {
                runCatching { c.upsertProfile(s, localName) }
            }

            // Sync user_settings
            val localSettingsAt = prefs?.getLong(KEY_SETTINGS_AT, 0L) ?: 0L
            val remoteSettings = c.decodeSettingsPayload(remote.settings)
            if (remoteSettings != null && remoteSettings.updatedAtMs > localSettingsAt) {
                applyRemoteSettings(remoteSettings)
                prefs?.edit()?.putLong(KEY_SETTINGS_AT, remoteSettings.updatedAtMs)?.apply()
            } else {
                val payload = buildLocalSettingsPayload()
                runCatching { c.upsertSettings(s, payload) }
                prefs?.edit()?.putLong(KEY_SETTINGS_AT, payload.updatedAtMs)?.apply()
            }

            // Sync play_history (latest 500 plays)
            if (remote.playHistory.isNotEmpty()) {
                val imported = remote.playHistory.mapNotNull { h ->
                    val at = runCatching { java.time.Instant.parse(h.playedAt).toEpochMilli() }.getOrNull() ?: return@mapNotNull null
                    PlayRecord(
                        videoId = h.trackId,
                        title = h.title,
                        artist = h.artist,
                        thumbnailUrl = h.thumbnailUrl,
                        durationText = null,
                        albumName = h.album,
                        playedAt = at,
                        listenedMs = h.durationMs ?: 0L,
                    )
                }
                if (imported.isNotEmpty()) History.addImported(imported)
            }
            val localHistory = History.records.value.take(500).map { r ->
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
            is CloudRealtimeEvent.ProfileChanged -> {
                val name = ev.record?.displayName?.takeIf { it.isNotBlank() } ?: return
                prefs?.edit()?.putString(KEY_DISPLAY_NAME, name)?.apply()
                _state.update { it.copy(displayName = name) }
            }
            is CloudRealtimeEvent.SettingsChanged -> {
                val c = client ?: return
                val payload = c.decodeSettingsPayload(ev.record) ?: return
                applyRemoteSettings(payload)
                prefs?.edit()?.putLong(KEY_SETTINGS_AT, payload.updatedAtMs)?.apply()
            }
            is CloudRealtimeEvent.HistoryChanged -> {
                val h = ev.record ?: return
                val at = runCatching { java.time.Instant.parse(h.playedAt).toEpochMilli() }.getOrNull() ?: return
                History.addImported(
                    listOf(
                        PlayRecord(
                            videoId = h.trackId,
                            title = h.title,
                            artist = h.artist,
                            thumbnailUrl = h.thumbnailUrl,
                            durationText = null,
                            albumName = h.album,
                            playedAt = at,
                            listenedMs = h.durationMs ?: 0L,
                        ),
                    ),
                )
            }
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
            AppSettings.updateTheme { t ->
                t.copy(
                    mode = mode ?: t.mode,
                    seedColor = seed ?: t.seedColor,
                )
            }
        }
        val bg = payload.layout?.let { l -> PlayerBackground.entries.firstOrNull { it.name.equals(l, ignoreCase = true) } }
        if (bg != null) {
            AppSettings.updateTheme { it.copy(playerBackground = bg) }
        }
        val quality = payload.audioQuality?.let { q -> AudioQuality.entries.firstOrNull { it.name.equals(q, ignoreCase = true) } }
        if (quality != null) {
            AppSettings.updatePlayback { it.copy(wifiQuality = quality) }
        }
        payload.lyricsSynced?.let { synced ->
            AppSettings.updateLyrics { it.copy(preferWordSynced = synced) }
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
        resolved = cfg
        val buildConfigured = BuildConfig.SUPABASE_URL.isNotBlank() && BuildConfig.SUPABASE_ANON_KEY.isNotBlank()
        _state.update {
            it.copy(
                configured = cfg != null,
                buildConfigured = buildConfigured,
                signedIn = session != null,
                email = session?.user?.email,
                displayName = session?.user?.displayName ?: prefs?.getString(KEY_DISPLAY_NAME, null),
                lastSyncedAt = prefs?.getLong(KEY_LAST, 0L) ?: 0L,
                supabaseUrl = savedUrl.orEmpty(),
                supabaseAnonKey = savedKey.orEmpty(),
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
