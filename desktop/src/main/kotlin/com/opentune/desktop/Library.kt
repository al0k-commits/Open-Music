package com.opentune.desktop

import com.opentune.data.model.Song
import java.io.File
import java.sql.Connection
import java.sql.DriverManager
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json

/**
 * Liked songs, your playlists, every song played and the volume, kept in an
 * SQLite database in the user's own folder: ~/.opentune/library.db. Each
 * change is one transaction, so a crash mid-write never leaves it half
 * saved, and the full play history is kept rather than the last few.
 *
 * The library the desktop app kept before, ~/.opentune/desktop.json, is
 * read into it once and then kept as desktop.json.imported.
 */
object Library {
    @Serializable
    data class Saved(
        val id: String,
        val title: String,
        val artist: String,
        val cover: String? = null,
        val length: String? = null,
        val album: String? = null,
        val albumId: String? = null,
        val artistId: String? = null,
    ) {
        fun toSong() = Song(id, title, artist, cover, length, artistId = artistId, albumId = albumId, albumName = album)
    }

    @Serializable
    data class Playlist(
        val id: String,
        val name: String,
        val songs: List<Saved> = emptyList(),
        val keepDownloaded: Boolean = false,
        val spotifyId: String? = null,
        val updatedAt: Long = 0L,
    ) {
        /** Up to four different covers, for the playlist's tile. */
        val covers: List<String> get() = songs.mapNotNull { it.cover }.distinct().take(4)
    }

    /** The old JSON file's shape, for reading it in once. */
    @Serializable
    private data class Legacy(
        val liked: List<Saved> = emptyList(),
        val recent: List<Saved> = emptyList(),
        val volume: Double = 0.8,
        val playlists: List<Playlist> = emptyList(),
    )

    /** How many recent songs the pages list; the history itself keeps every play. */
    private const val RECENT = 50
    private val json = Json { ignoreUnknownKeys = true }
    private var legacy = DataDir.file("desktop.json")
    private var db: Connection = open(legacy)

    private val _liked = MutableStateFlow<List<Song>>(emptyList())
    val liked: StateFlow<List<Song>> = _liked.asStateFlow()
    private val _recent = MutableStateFlow<List<Song>>(emptyList())
    val recent: StateFlow<List<Song>> = _recent.asStateFlow()
    private val _playlists = MutableStateFlow<List<Playlist>>(emptyList())
    val playlists: StateFlow<List<Playlist>> = _playlists.asStateFlow()
    @Volatile private var volume = 0.8

    init { publish() }

    /** For tests: keeps the library beside [at] (the old JSON file's place) instead. */
    internal fun useFile(at: File) {
        settle()
        synchronized(this) {
            runCatching { db.close() }
            legacy = at
            db = open(at)
            publish()
        }
    }

    /** Plays being saved, one at a time and in order, off the window's thread. */
    private val plays = java.util.concurrent.Executors.newSingleThreadExecutor { Thread(it, "library-plays").apply { isDaemon = true } }

    /** Waits for the plays already recorded to be saved. Not from [plays]' own thread. */
    internal fun settle() {
        runCatching { plays.submit {}.get() }
    }

    fun isLiked(id: String) = _liked.value.any { it.videoId == id }

    fun setLiked(song: Song, liked: Boolean) {
        val now = System.currentTimeMillis()
        val saved = song.saved()
        write {
            if (liked) {
                keep(saved)
                exec("INSERT OR REPLACE INTO liked(id, at) VALUES (?, ?)", song.videoId, now)
            } else {
                exec("DELETE FROM liked WHERE id = ?", song.videoId)
            }
        }
        DesktopCloudSync.onLikedChanged(saved, liked, now)
        // Signed in, the like reaches YouTube Music too, as on the phone and the web player, and
        // shows in the account's Liked songs at once.
        AccountLibrary.sendLike(song, liked)
    }

    /**
     * Records a play: saved in the background, then the song moved to the front of [recent]. Each
     * song start did this on the window's thread and read the whole library back, liked songs,
     * playlists and the recent list from every play; with a big library that was a stall each time.
     * Returns the play's time, which [heard] finds it by.
     */
    fun played(song: Song): Long {
        val at = System.currentTimeMillis()
        plays.execute { record(song, at) }
        return at
    }

    /** How much of the play of [id] at [at] was heard, saved once the listen ends (see reco.Recommender). */
    fun heard(id: String, at: Long, ms: Long) {
        plays.execute { saveHeard(id, at, ms) }
    }

    @Synchronized
    private fun saveHeard(id: String, at: Long, ms: Long) {
        runCatching { db.exec("UPDATE plays SET heard = ? WHERE id = ? AND at = ?", ms, id, at) }
            .onFailure { System.err.println("Library: couldn't save how much was heard: $it") }
    }

    @Synchronized
    private fun record(song: Song, at: Long) {
        runCatching {
            db.autoCommit = false
            try {
                db.keep(song.saved())
                db.exec("INSERT INTO plays(id, at) VALUES (?, ?)", song.videoId, at)
                db.commit()
            } catch (e: Exception) {
                db.rollback()
                throw e
            } finally {
                db.autoCommit = true
            }
            // Only what changed: the song as saved now (details it lacked kept from before), at the front.
            val now = db.query("SELECT $SONG FROM songs s WHERE s.id = ?", song.videoId, row = ::song).firstOrNull() ?: return
            _recent.value = (listOf(now) + _recent.value.filter { it.videoId != now.videoId }).take(RECENT)
            if (_liked.value.any { it.videoId == now.videoId && it != now }) {
                _liked.value = _liked.value.map { if (it.videoId == now.videoId) now else it }
            }
            val saved = now.saved()
            if (_playlists.value.any { p -> p.songs.any { it.id == saved.id && it != saved } }) {
                _playlists.value = _playlists.value.map { p -> if (p.songs.none { it.id == saved.id }) p else p.copy(songs = p.songs.map { if (it.id == saved.id) saved else it }) }
            }
        }.onFailure { System.err.println("Library: couldn't save a play: $it") }
    }

    /** A new, empty playlist; its id is returned. */
    fun createPlaylist(name: String, spotifyId: String? = null): String {
        val id = "pl-" + java.util.UUID.randomUUID().toString().take(8)
        val now = System.currentTimeMillis()
        val clean = name.trim().ifEmpty { "New playlist" }
        var pos = 0
        write {
            val next = query("SELECT COALESCE(MAX(position), -1) + 1 FROM playlists") { it.getInt(1) }.first()
            pos = next
            exec("INSERT INTO playlists(id, name, position, keep_downloaded, spotify_id, updated_at) VALUES (?, ?, ?, 0, ?, ?)", id, clean, next, spotifyId, now)
        }
        _playlists.value.firstOrNull { it.id == id }?.let { DesktopCloudSync.onPlaylistUpserted(it, pos) }
        return id
    }

    fun renamePlaylist(id: String, name: String) {
        val clean = name.trim().takeIf { it.isNotEmpty() } ?: return
        val now = System.currentTimeMillis()
        write { exec("UPDATE playlists SET name = ?, updated_at = ? WHERE id = ?", clean, now, id) }
        val idx = _playlists.value.indexOfFirst { it.id == id }.coerceAtLeast(0)
        _playlists.value.firstOrNull { it.id == id }?.let { DesktopCloudSync.onPlaylistUpserted(it, idx) }
    }

    fun deletePlaylist(id: String) {
        write {
            exec("DELETE FROM playlist_songs WHERE playlist = ?", id)
            exec("DELETE FROM playlists WHERE id = ?", id)
        }
        DesktopCloudSync.onPlaylistDeleted(id)
    }

    /** Adds [song] at the end, unless it's already there. */
    fun addToPlaylist(id: String, song: Song) {
        var added = false
        val now = System.currentTimeMillis()
        write {
            val there = query("SELECT 1 FROM playlist_songs WHERE playlist = ? AND id = ?", id, song.videoId) { 1 }.isNotEmpty()
            if (!there) {
                keep(song.saved())
                val next = query("SELECT COALESCE(MAX(position), -1) + 1 FROM playlist_songs WHERE playlist = ?", id) { it.getInt(1) }.first()
                exec("INSERT INTO playlist_songs(playlist, position, id) VALUES (?, ?, ?)", id, next, song.videoId)
                exec("UPDATE playlists SET updated_at = ? WHERE id = ?", now, id)
                added = true
            }
        }
        if (added) {
            _playlists.value.firstOrNull { it.id == id }?.let { p ->
                DesktopCloudSync.onPlaylistTracksChanged(p)
                DesktopDownloads.enqueuePlaylist(p)
            }
        }
    }

    fun removeFromPlaylist(id: String, videoId: String) {
        val now = System.currentTimeMillis()
        write {
            exec("DELETE FROM playlist_songs WHERE playlist = ? AND id = ?", id, videoId)
            exec("UPDATE playlists SET updated_at = ? WHERE id = ?", now, id)
        }
        DesktopCloudSync.onPlaylistTrackRemoved(id, videoId)
    }

    fun movePlaylistItem(id: String, from: Int, to: Int) {
        val p = _playlists.value.firstOrNull { it.id == id } ?: return
        if (from !in p.songs.indices || to !in p.songs.indices || from == to) return
        val reordered = p.songs.toMutableList().apply { add(to, removeAt(from)) }
        val now = System.currentTimeMillis()
        write {
            exec("DELETE FROM playlist_songs WHERE playlist = ?", id)
            reordered.forEachIndexed { idx, s ->
                exec("INSERT INTO playlist_songs(playlist, position, id) VALUES (?, ?, ?)", id, idx, s.id)
            }
            exec("UPDATE playlists SET updated_at = ? WHERE id = ?", now, id)
        }
        _playlists.value.firstOrNull { it.id == id }?.let { DesktopCloudSync.onPlaylistTracksChanged(it) }
    }

    fun setKeepDownloaded(id: String, enabled: Boolean) {
        val now = System.currentTimeMillis()
        write {
            exec("UPDATE playlists SET keep_downloaded = ?, updated_at = ? WHERE id = ?", if (enabled) 1 else 0, now, id)
        }
        val idx = _playlists.value.indexOfFirst { it.id == id }.coerceAtLeast(0)
        _playlists.value.firstOrNull { it.id == id }?.let { p ->
            DesktopCloudSync.onPlaylistUpserted(p, idx)
            if (enabled) DesktopDownloads.enqueuePlaylist(p)
        }
    }

    internal fun mergeCloudSnapshot(snapshot: com.opentune.data.sync.CloudLibrarySnapshot) {
        val tracksByPlaylist = snapshot.tracks.groupBy { it.playlistId }
        write {
            val localUpdated = query("SELECT id, updated_at FROM playlists") { it.getString(1) to it.getLong(2) }.toMap()
            snapshot.playlists.forEach { rp ->
                if (rp.deleted) {
                    exec("DELETE FROM playlist_songs WHERE playlist = ?", rp.id)
                    exec("DELETE FROM playlists WHERE id = ?", rp.id)
                    return@forEach
                }
                val lu = localUpdated[rp.id]
                if (lu == null || rp.updatedAt >= lu) {
                    exec(
                        "INSERT INTO playlists(id, name, position, keep_downloaded, spotify_id, updated_at) VALUES (?, ?, ?, ?, ?, ?) " +
                            "ON CONFLICT(id) DO UPDATE SET name = excluded.name, position = excluded.position, keep_downloaded = excluded.keep_downloaded, spotify_id = COALESCE(excluded.spotify_id, spotify_id), updated_at = excluded.updated_at",
                        rp.id, rp.name, rp.position, if (rp.keepDownloaded) 1 else 0, rp.spotifyId, rp.updatedAt,
                    )
                    val remoteTracks = tracksByPlaylist[rp.id].orEmpty().sortedBy { it.position }
                    if (remoteTracks.isNotEmpty() || lu == null) {
                        exec("DELETE FROM playlist_songs WHERE playlist = ?", rp.id)
                        remoteTracks.forEachIndexed { idx, t ->
                            keep(Saved(t.videoId, t.title, t.artist, t.thumbnailUrl, t.durationText, t.albumName))
                            exec("INSERT INTO playlist_songs(playlist, position, id) VALUES (?, ?, ?)", rp.id, idx, t.videoId)
                        }
                    }
                }
            }
            snapshot.likedSongs.forEach { rl ->
                if (rl.deleted) {
                    exec("DELETE FROM liked WHERE id = ?", rl.videoId)
                } else {
                    keep(Saved(rl.videoId, rl.title, rl.artist, rl.thumbnailUrl, rl.durationText, rl.albumName))
                    exec("INSERT OR REPLACE INTO liked(id, at) VALUES (?, ?)", rl.videoId, rl.likedAt)
                }
            }
        }
    }

    internal fun applyCloudPlaylist(rp: com.opentune.data.sync.CloudPlaylist) {
        write {
            if (rp.deleted) {
                exec("DELETE FROM playlist_songs WHERE playlist = ?", rp.id)
                exec("DELETE FROM playlists WHERE id = ?", rp.id)
            } else {
                exec(
                    "INSERT INTO playlists(id, name, position, keep_downloaded, spotify_id, updated_at) VALUES (?, ?, ?, ?, ?, ?) " +
                        "ON CONFLICT(id) DO UPDATE SET name = excluded.name, keep_downloaded = excluded.keep_downloaded, updated_at = excluded.updated_at",
                    rp.id, rp.name, rp.position, if (rp.keepDownloaded) 1 else 0, rp.spotifyId, rp.updatedAt,
                )
            }
        }
    }

    internal fun applyCloudTrackEvent(
        eventType: String,
        record: com.opentune.data.sync.CloudPlaylistTrack?,
        oldRecord: kotlinx.serialization.json.JsonObject?,
    ) {
        write {
            if (eventType.equals("DELETE", ignoreCase = true)) {
                val pid = oldRecord?.get("playlist_id")?.let { (it as? kotlinx.serialization.json.JsonPrimitive)?.content } ?: return@write
                val vid = oldRecord["video_id"]?.let { (it as? kotlinx.serialization.json.JsonPrimitive)?.content } ?: return@write
                exec("DELETE FROM playlist_songs WHERE playlist = ? AND id = ?", pid, vid)
            } else {
                val t = record ?: return@write
                keep(Saved(t.videoId, t.title, t.artist, t.thumbnailUrl, t.durationText, t.albumName))
                exec("DELETE FROM playlist_songs WHERE playlist = ? AND id = ?", t.playlistId, t.videoId)
                exec("INSERT INTO playlist_songs(playlist, position, id) VALUES (?, ?, ?)", t.playlistId, t.position, t.videoId)
                exec("UPDATE playlists SET updated_at = ? WHERE id = ?", t.updatedAt, t.playlistId)
            }
        }
    }

    internal fun applyCloudLiked(rl: com.opentune.data.sync.CloudLikedSong) {
        write {
            if (rl.deleted) {
                exec("DELETE FROM liked WHERE id = ?", rl.videoId)
            } else {
                keep(Saved(rl.videoId, rl.title, rl.artist, rl.thumbnailUrl, rl.durationText, rl.albumName))
                exec("INSERT OR REPLACE INTO liked(id, at) VALUES (?, ?)", rl.videoId, rl.likedAt)
            }
        }
    }

    /**
     * Every play, newest first, as the phone's history keeps them, for the
     * stats, mixes and speed dial the shared code makes from it. At most
     * [limit], read fresh each time.
     */
    fun history(limit: Int = 10_000): List<com.opentune.data.history.PlayRecord> {
        // The plays just recorded included.
        settle()
        return synchronized(this) { readHistory(limit) }
    }

    private fun readHistory(limit: Int): List<com.opentune.data.history.PlayRecord> = runCatching {
        db.query(
            "SELECT s.id, s.title, s.artist, s.cover, s.length, p.at, COALESCE(p.heard, 0) FROM plays p JOIN songs s ON s.id = p.id ORDER BY p.at DESC, p.rowid DESC LIMIT ?",
            limit,
        ) { r ->
            com.opentune.data.history.PlayRecord(r.getString(1), r.getString(2), r.getString(3), r.getString(4), r.getString(5), playedAt = r.getLong(6), listenedMs = r.getLong(7))
        }
    }.getOrDefault(emptyList())

    fun volume(): Double = volume
    /** Keeps the volume. Nothing on the pages changes with it, so the library isn't read back afterwards. */
    @Synchronized
    fun setVolume(v: Double) {
        volume = v
        runCatching { db.exec("INSERT OR REPLACE INTO settings(key, value) VALUES ('volume', ?)", v.toString()) }
            .onFailure { System.err.println("Library: couldn't save the volume: $it") }
    }

    private fun Song.saved() = Saved(videoId, title, artist, thumbnailUrl, durationText, albumName?.takeIf { it.isNotBlank() }, albumId, artistId)

    // ---- The database -------------------------------------------------------------

    /** Runs [change] as one transaction, then shows the result. A failed write leaves the library as it was. */
    @Synchronized
    private fun write(change: Connection.() -> Unit) {
        runCatching {
            db.autoCommit = false
            try {
                db.change()
                db.commit()
            } catch (e: Exception) {
                db.rollback()
                throw e
            } finally {
                db.autoCommit = true
            }
        }.onFailure { System.err.println("Library: couldn't save: $it") }
        publish()
    }

    /**
     * Every song's details, once, however many lists it's on. Saved again from somewhere that knows
     * less (no album, say), it keeps what was known before rather than losing it.
     */
    private fun Connection.keep(s: Saved) =
        exec(
            "INSERT INTO songs(id, title, artist, cover, length, album, album_id, artist_id) VALUES (?, ?, ?, ?, ?, ?, ?, ?) " +
                "ON CONFLICT(id) DO UPDATE SET title = excluded.title, artist = excluded.artist, cover = COALESCE(excluded.cover, cover), " +
                "length = COALESCE(excluded.length, length), album = COALESCE(excluded.album, album), " +
                "album_id = COALESCE(excluded.album_id, album_id), artist_id = COALESCE(excluded.artist_id, artist_id)",
            s.id, s.title, s.artist, s.cover, s.length, s.album, s.albumId, s.artistId,
        )

    /** The columns a song is read back from, in [song]'s order. */
    private const val SONG = "s.id, s.title, s.artist, s.cover, s.length, s.album, s.album_id, s.artist_id"

    @Synchronized
    private fun publish() {
        runCatching {
            _liked.value = db.query("SELECT $SONG FROM liked l JOIN songs s ON s.id = l.id ORDER BY l.at DESC, l.rowid DESC", row = ::song)
            _recent.value = db.query(
                "SELECT $SONG FROM (SELECT id, MAX(rowid) AS last FROM plays GROUP BY id) p " +
                    "JOIN songs s ON s.id = p.id ORDER BY p.last DESC LIMIT $RECENT",
                row = ::song,
            )
            val lists = db.query("SELECT id, name, COALESCE(keep_downloaded, 0), spotify_id, COALESCE(updated_at, 0) FROM playlists ORDER BY position") {
                listOf(it.getString(1), it.getString(2), it.getInt(3) != 0, it.getString(4), it.getLong(5))
            }
            _playlists.value = lists.map { row ->
                val id = row[0] as String
                val name = row[1] as String
                val keepDownloaded = row[2] as Boolean
                val spotifyId = row[3] as String?
                val updatedAt = row[4] as Long
                Playlist(
                    id, name,
                    db.query(
                        "SELECT $SONG FROM playlist_songs p JOIN songs s ON s.id = p.id WHERE p.playlist = ? ORDER BY p.position",
                        id,
                    ) { r -> Saved(r.getString(1), r.getString(2), r.getString(3), r.getString(4), r.getString(5), r.getString(6), r.getString(7), r.getString(8)) },
                    keepDownloaded = keepDownloaded,
                    spotifyId = spotifyId,
                    updatedAt = updatedAt,
                )
            }
            volume = db.query("SELECT value FROM settings WHERE key = 'volume'") { it.getString(1).toDoubleOrNull() }.firstOrNull() ?: 0.8
        }.onFailure { System.err.println("Library: couldn't read: $it") }
    }

    private fun song(r: java.sql.ResultSet) =
        Song(r.getString(1), r.getString(2), r.getString(3), r.getString(4), r.getString(5), artistId = r.getString(8), albumId = r.getString(7), albumName = r.getString(6))

    private fun open(legacyFile: File): Connection {
        val folder = legacyFile.absoluteFile.parentFile.apply { mkdirs() }
        val c = DriverManager.getConnection("jdbc:sqlite:" + File(folder, "library.db").absolutePath)
        c.createStatement().use { st ->
            st.executeUpdate("PRAGMA journal_mode = WAL")
            st.executeUpdate("CREATE TABLE IF NOT EXISTS songs(id TEXT PRIMARY KEY, title TEXT NOT NULL, artist TEXT NOT NULL, cover TEXT, length TEXT)")
            st.executeUpdate("CREATE TABLE IF NOT EXISTS liked(id TEXT PRIMARY KEY, at INTEGER NOT NULL)")
            st.executeUpdate("CREATE TABLE IF NOT EXISTS plays(id TEXT NOT NULL, at INTEGER NOT NULL)")
            st.executeUpdate("CREATE INDEX IF NOT EXISTS plays_by_id ON plays(id)")
            st.executeUpdate("CREATE TABLE IF NOT EXISTS playlists(id TEXT PRIMARY KEY, name TEXT NOT NULL, position INTEGER NOT NULL)")
            st.executeUpdate("CREATE TABLE IF NOT EXISTS playlist_songs(playlist TEXT NOT NULL, position INTEGER NOT NULL, id TEXT NOT NULL)")
            st.executeUpdate("CREATE TABLE IF NOT EXISTS settings(key TEXT PRIMARY KEY, value TEXT)")
        }
        // What a library from before these were kept lacks: each song's album and its artist's page.
        val have = c.createStatement().use { st -> st.executeQuery("PRAGMA table_info(songs)").use { r -> buildSet { while (r.next()) add(r.getString("name")) } } }
        c.createStatement().use { st ->
            listOf("album", "album_id", "artist_id").filter { it !in have }.forEach { st.executeUpdate("ALTER TABLE songs ADD COLUMN $it TEXT") }
        }
        // How much of each play was heard, from when the desktop learned from it; null before.
        val playColumns = c.createStatement().use { st -> st.executeQuery("PRAGMA table_info(plays)").use { r -> buildSet { while (r.next()) add(r.getString("name")) } } }
        if ("heard" !in playColumns) c.createStatement().use { st -> st.executeUpdate("ALTER TABLE plays ADD COLUMN heard INTEGER") }
        val plColumns = c.createStatement().use { st -> st.executeQuery("PRAGMA table_info(playlists)").use { r -> buildSet { while (r.next()) add(r.getString("name")) } } }
        c.createStatement().use { st ->
            if ("keep_downloaded" !in plColumns) st.executeUpdate("ALTER TABLE playlists ADD COLUMN keep_downloaded INTEGER NOT NULL DEFAULT 0")
            if ("spotify_id" !in plColumns) st.executeUpdate("ALTER TABLE playlists ADD COLUMN spotify_id TEXT")
            if ("updated_at" !in plColumns) st.executeUpdate("ALTER TABLE playlists ADD COLUMN updated_at INTEGER NOT NULL DEFAULT 0")
        }
        importLegacy(c, legacyFile)
        return c
    }

    /** The old JSON library, read in once; the file is kept aside, not deleted. */
    private fun importLegacy(c: Connection, file: File) {
        if (!file.isFile) return
        val old = runCatching { json.decodeFromString(Legacy.serializer(), file.readText()) }.getOrNull() ?: return
        c.autoCommit = false
        try {
            val now = System.currentTimeMillis()
            fun keep(s: Saved) = c.exec("INSERT OR REPLACE INTO songs(id, title, artist, cover, length) VALUES (?, ?, ?, ?, ?)", s.id, s.title, s.artist, s.cover, s.length)
            // Newest first in the file: given falling times so the order holds.
            old.liked.forEachIndexed { i, s -> keep(s); c.exec("INSERT OR IGNORE INTO liked(id, at) VALUES (?, ?)", s.id, now - i) }
            old.recent.asReversed().forEachIndexed { i, s -> keep(s); c.exec("INSERT INTO plays(id, at) VALUES (?, ?)", s.id, now - old.recent.size + i) }
            old.playlists.forEachIndexed { at, p ->
                c.exec("INSERT OR IGNORE INTO playlists(id, name, position) VALUES (?, ?, ?)", p.id, p.name, at)
                p.songs.forEachIndexed { i, s -> keep(s); c.exec("INSERT INTO playlist_songs(playlist, position, id) VALUES (?, ?, ?)", p.id, i, s.id) }
            }
            c.exec("INSERT OR REPLACE INTO settings(key, value) VALUES ('volume', ?)", old.volume.toString())
            c.commit()
            file.renameTo(File(file.parentFile, file.name + ".imported"))
        } catch (e: Exception) {
            c.rollback()
            System.err.println("Library: couldn't read the old library in: $e")
        } finally {
            c.autoCommit = true
        }
    }

    private fun Connection.exec(sql: String, vararg args: Any?) {
        prepareStatement(sql).use { st ->
            args.forEachIndexed { i, a -> st.setObject(i + 1, a) }
            st.executeUpdate()
        }
    }

    private fun <T> Connection.query(sql: String, vararg args: Any?, row: (java.sql.ResultSet) -> T): List<T> =
        prepareStatement(sql).use { st ->
            args.forEachIndexed { i, a -> st.setObject(i + 1, a) }
            st.executeQuery().use { r -> buildList { while (r.next()) add(row(r)) } }
        }
}
