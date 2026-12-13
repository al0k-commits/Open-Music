package com.opentune.desktop

import com.opentune.data.innertube.Innertube
import com.opentune.data.innertube.InnertubeParser
import com.opentune.data.model.SearchFilter
import com.opentune.data.model.SearchResult
import com.opentune.data.model.Song
import com.opentune.data.sync.OkHttpSupabaseTransport
import com.opentune.data.sync.SpotifyImportException
import com.opentune.data.sync.SpotifyLinkParser
import java.io.File
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch

/**
 * Imports Exportify / Spotify / TuneMyMusic / Soundiiz CSV playlists on Desktop,
 * matching each track on YouTube Music and saving as a permanent, editable,
 * Supabase-synced playlist.
 */
object DesktopCsvImport {
    data class CsvRow(val title: String, val artist: String, val durationMs: Long = 0L)
    data class Progress(
        val name: String,
        val total: Int,
        val done: Int = 0,
        val matched: Int = 0,
        val playlistId: String? = null,
        val finished: Boolean = false,
        val error: String? = null,
        val note: String? = null,
    )

    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private val _progress = MutableStateFlow<Progress?>(null)
    val progress: StateFlow<Progress?> = _progress.asStateFlow()

    fun importSpotifyLink(linkOrUri: String) {
        if (_progress.value?.finished == false) return
        _progress.value = Progress("Spotify Playlist", total = 0, note = "Reading Spotify playlist…")
        scope.launch {
            try {
                val parsed = SpotifyLinkParser.fetchPublicPlaylist(linkOrUri, OkHttpSupabaseTransport)
                val limitNote = if (parsed.hasMoreThan100) {
                    "Spotify link preview supports up to 100 tracks (${parsed.totalCount} total). Use CSV Import for the full playlist."
                } else null
                _progress.value = Progress(parsed.name, total = parsed.tracks.size, note = limitNote)
                val found = mutableListOf<Song>()
                parsed.tracks.forEach { t ->
                    val song = runCatching { matchSong(CsvRow(t.title, t.artist, t.durationMs)) }.getOrNull()
                    if (song != null) found += song
                    _progress.update { p ->
                        p?.copy(done = p.done + 1, matched = p.matched + if (song != null) 1 else 0)
                    }
                }
                if (found.isEmpty()) {
                    _progress.update { it?.copy(finished = true, error = "No matching songs found on YouTube Music") }
                    return@launch
                }
                val id = Library.createPlaylist(parsed.name, spotifyId = "spotify:playlist:${parsed.id}")
                found.forEach { Library.addToPlaylist(id, it) }
                DesktopCloudSync.syncNow()
                _progress.update { it?.copy(playlistId = id, finished = true) }
            } catch (e: SpotifyImportException) {
                _progress.update { it?.copy(finished = true, error = e.message) }
            } catch (e: Exception) {
                _progress.update { it?.copy(finished = true, error = e.message ?: "Spotify link import failed") }
            }
        }
    }

    fun importCsvFile(file: File, playlistName: String = file.nameWithoutExtension) {
        if (_progress.value?.finished == false) return
        val text = runCatching { file.readText() }.getOrElse { e ->
            _progress.value = Progress(playlistName, 0, finished = true, error = e.message ?: "Couldn't read CSV")
            return
        }
        val tracks = parseCsv(text)
        if (tracks.isEmpty()) {
            _progress.value = Progress(playlistName, 0, finished = true, error = "No tracks found in CSV")
            return
        }
        _progress.value = Progress(playlistName, total = tracks.size)
        scope.launch {
            val found = mutableListOf<Song>()
            tracks.forEach { row ->
                val song = runCatching { matchSong(row) }.getOrNull()
                if (song != null) found += song
                _progress.update { p ->
                    p?.copy(done = p.done + 1, matched = p.matched + if (song != null) 1 else 0)
                }
            }
            if (found.isEmpty()) {
                _progress.update { it?.copy(finished = true, error = "No matching songs found on YouTube Music") }
                return@launch
            }
            val id = Library.createPlaylist(playlistName, spotifyId = "csv:${file.nameWithoutExtension}")
            found.forEach { Library.addToPlaylist(id, it) }
            DesktopCloudSync.syncNow()
            _progress.update { it?.copy(playlistId = id, finished = true) }
        }
    }

    fun dismiss() {
        if (_progress.value?.finished != false) _progress.value = null
    }

    internal fun parseCsv(text: String): List<CsvRow> {
        val rows = parseRfc4180(text.removePrefix("\uFEFF"))
        if (rows.size < 2) return emptyList()
        val header = rows.first().map { it.trim().lowercase() }
        val titleIdx = listOf("track name", "track", "title", "song name", "song", "name").firstNotNullOfOrNull { k -> header.indexOf(k).takeIf { it >= 0 } } ?: return emptyList()
        val artistIdx = listOf("artist name(s)", "artist names", "artist name", "artists", "artist").firstNotNullOfOrNull { k -> header.indexOf(k).takeIf { it >= 0 } } ?: return emptyList()
        val durIdx = listOf("duration (ms)", "duration_ms", "duration ms", "track duration (ms)").firstNotNullOfOrNull { k -> header.indexOf(k).takeIf { it >= 0 } }
        return rows.drop(1).mapNotNull { r ->
            val title = r.getOrNull(titleIdx)?.trim()?.takeIf { it.isNotEmpty() } ?: return@mapNotNull null
            val artist = r.getOrNull(artistIdx)?.trim().orEmpty().replace(";", ",")
            val dur = durIdx?.let { r.getOrNull(it)?.trim()?.toLongOrNull() } ?: 0L
            CsvRow(title, artist, dur)
        }
    }

    private suspend fun matchSong(row: CsvRow): Song? {
        val firstArtist = row.artist.split(",").firstOrNull()?.trim().orEmpty()
        val query = "${row.title} $firstArtist".trim()
        val parsed = InnertubeParser.parseSearchPage(Innertube.search(query, SearchFilter.SONGS.params)).rows
        val songs = parsed.mapNotNull { (it as? SearchResult.Track)?.song ?: (it as? SearchResult.TopTrack)?.song }
        if (songs.isEmpty()) return null
        val exact = songs.filter { it.title.equals(row.title, ignoreCase = true) }.ifEmpty { songs }
        if (row.durationMs <= 0L) return exact.first()
        return exact.minByOrNull { s ->
            val ms = parseDurationMs(s.durationText) ?: return@minByOrNull Long.MAX_VALUE / 2
            kotlin.math.abs(ms - row.durationMs)
        } ?: exact.first()
    }

    private fun parseDurationMs(text: String?): Long? {
        val parts = text?.trim()?.split(":")?.mapNotNull { it.toLongOrNull() } ?: return null
        val sec = when (parts.size) {
            2 -> parts[0] * 60 + parts[1]
            3 -> parts[0] * 3600 + parts[1] * 60 + parts[2]
            else -> return null
        }
        return sec * 1000L
    }

    private fun parseRfc4180(text: String): List<List<String>> {
        val out = mutableListOf<List<String>>()
        var row = mutableListOf<String>()
        val field = StringBuilder()
        var quoted = false
        var i = 0
        while (i < text.length) {
            val c = text[i]
            when {
                quoted && c == '"' && text.getOrNull(i + 1) == '"' -> { field.append('"'); i++ }
                c == '"' -> quoted = !quoted
                !quoted && c == ',' -> { row += field.toString(); field.clear() }
                !quoted && (c == '\n' || c == '\r') -> {
                    if (c == '\r' && text.getOrNull(i + 1) == '\n') i++
                    row += field.toString(); field.clear()
                    if (row.any { it.isNotEmpty() }) out += row
                    row = mutableListOf()
                }
                else -> field.append(c)
            }
            i++
        }
        if (field.isNotEmpty() || row.isNotEmpty()) {
            row += field.toString()
            if (row.any { it.isNotEmpty() }) out += row
        }
        return out
    }
}
