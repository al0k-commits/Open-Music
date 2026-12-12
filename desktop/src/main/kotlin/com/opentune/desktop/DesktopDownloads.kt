package com.opentune.desktop

import com.opentune.data.Http
import com.opentune.data.isYouTubeId
import com.opentune.data.model.Song
import java.io.File
import java.util.concurrent.ConcurrentHashMap
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withPermit
import okhttp3.Request

/**
 * Offline audio downloads for Desktop (`~/.opentune/downloads/`).
 * Used automatically when a playlist has `keep_downloaded` enabled.
 */
object DesktopDownloads {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private val gate = Semaphore(2)
    private val active = ConcurrentHashMap.newKeySet<String>()
    private val rootDir = DataDir.file("downloads").apply { mkdirs() }

    private val _downloaded = MutableStateFlow<Set<String>>(scanExisting())
    val downloaded: StateFlow<Set<String>> = _downloaded.asStateFlow()

    private val _downloading = MutableStateFlow<Set<String>>(emptySet())
    val downloading: StateFlow<Set<String>> = _downloading.asStateFlow()

    fun fileFor(videoId: String): File? {
        if (!isYouTubeId(videoId)) return null
        return listOf("webm", "m4a").map { File(rootDir, "$videoId.$it") }.firstOrNull { it.isFile && it.length() > 0L }
    }

    fun isDownloaded(videoId: String): Boolean = fileFor(videoId) != null

    fun enqueue(song: Song) {
        val id = song.videoId
        if (!isYouTubeId(id) || isDownloaded(id) || !active.add(id)) return
        _downloading.value = active.toSet()
        scope.launch {
            try {
                gate.withPermit {
                    val stream = runCatching { Streams.resolve(id, kind = Streams.Kind.OPUS) }
                        .getOrElse { Streams.resolve(id, kind = Streams.Kind.AAC) }
                    val ext = if (stream.mimeType.contains("webm")) "webm" else "m4a"
                    val target = File(rootDir, "$id.$ext")
                    val temp = File(rootDir, "$id.$ext.part")
                    val req = Request.Builder().url(stream.url).build()
                    Http.client.newCall(req).execute().use { res ->
                        if (!res.isSuccessful) error("HTTP ${res.code}")
                        val body = res.body ?: error("Empty download body")
                        temp.outputStream().use { out -> body.byteStream().copyTo(out) }
                    }
                    if (!temp.renameTo(target)) {
                        temp.copyTo(target, overwrite = true)
                        temp.delete()
                    }
                    _downloaded.value = scanExisting()
                }
            } catch (e: Exception) {
                System.err.println("DesktopDownloads: failed for $id: $e")
            } finally {
                active.remove(id)
                _downloading.value = active.toSet()
            }
        }
    }

    fun enqueuePlaylist(playlist: Library.Playlist) {
        if (!playlist.keepDownloaded) return
        playlist.songs.forEach { enqueue(it.toSong()) }
    }

    private fun scanExisting(): Set<String> =
        rootDir.listFiles()
            ?.filter { it.isFile && it.length() > 0L && (it.name.endsWith(".webm") || it.name.endsWith(".m4a")) }
            ?.map { it.nameWithoutExtension }
            ?.toSet()
            ?: emptySet()
}
