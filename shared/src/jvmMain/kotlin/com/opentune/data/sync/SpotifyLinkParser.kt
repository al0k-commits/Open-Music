package com.opentune.data.sync

import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.intOrNull
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.longOrNull

data class SpotifyImportTrack(
    val title: String,
    val artist: String,
    val durationMs: Long = 0L,
)

data class ParsedSpotifyPlaylist(
    val id: String,
    val name: String,
    val coverUrl: String? = null,
    val tracks: List<SpotifyImportTrack>,
    val totalCount: Int = tracks.size,
) {
    val hasMoreThan100: Boolean get() = totalCount > 100
}

class SpotifyImportException(message: String) : Exception(message)

/**
 * Parses public Spotify playlist links (`https://open.spotify.com/playlist/<id>` or
 * `spotify:playlist:<id>`) via Spotify's public embed page (`__NEXT_DATA__`),
 * requiring no Spotify API key.
 */
object SpotifyLinkParser {
    private val json = Json { ignoreUnknownKeys = true }
    private val urlRegex = Regex("""open\.spotify\.com/(?:intl-[a-z-]+/)?(?:embed/)?playlist/([A-Za-z0-9]+)""", RegexOption.IGNORE_CASE)
    private val uriRegex = Regex("""spotify:playlist:([A-Za-z0-9]+)""", RegexOption.IGNORE_CASE)
    private val nextDataRegex = Regex(
        """<script[^>]*id=["']__NEXT_DATA__["'][^>]*>(.*?)</script>""",
        setOf(RegexOption.DOT_MATCHES_ALL, RegexOption.IGNORE_CASE),
    )

    fun extractPlaylistId(input: String): String? {
        val trimmed = input.trim()
        if (trimmed.isEmpty()) return null
        urlRegex.find(trimmed)?.groupValues?.getOrNull(1)?.let { return it }
        uriRegex.find(trimmed)?.groupValues?.getOrNull(1)?.let { return it }
        return null
    }

    fun embedUrl(playlistId: String): String = "https://open.spotify.com/embed/playlist/$playlistId"

    suspend fun fetchPublicPlaylist(
        linkOrUri: String,
        transport: SupabaseTransport,
    ): ParsedSpotifyPlaylist {
        val id = extractPlaylistId(linkOrUri)
            ?: throw SpotifyImportException("Enter a valid Spotify playlist link (open.spotify.com/playlist/… or spotify:playlist:…).")
        val res = transport.request(
            method = "GET",
            url = embedUrl(id),
            headers = mapOf(
                "User-Agent" to "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36",
                "Accept" to "text/html,application/xhtml+xml",
            ),
        )
        if (!res.isSuccessful) {
            throw SpotifyImportException("This Spotify playlist is private or unavailable (HTTP ${res.code}). Export it as a CSV and use CSV Import instead.")
        }
        return parseEmbedHtml(res.body, id)
    }

    fun parseEmbedHtml(html: String, playlistId: String): ParsedSpotifyPlaylist {
        val match = nextDataRegex.find(html)
            ?: throw SpotifyImportException("This Spotify playlist is private or unavailable. Export it as a CSV and use CSV Import instead.")
        val rawJson = match.groupValues[1].trim()
        val root = runCatching { json.parseToJsonElement(rawJson).jsonObject }.getOrNull()
            ?: throw SpotifyImportException("Couldn't read Spotify playlist metadata. Try CSV Import instead.")

        val entity = root["props"]?.jsonObject
            ?.get("pageProps")?.jsonObject
            ?.get("state")?.jsonObject
            ?.get("data")?.jsonObject
            ?.get("entity")?.jsonObject
            ?: throw SpotifyImportException("This Spotify playlist is private or unavailable. Export it as a CSV and use CSV Import instead.")

        val name = (entity["name"] as? JsonPrimitive)?.contentOrNull?.trim()
            ?: (entity["title"] as? JsonPrimitive)?.contentOrNull?.trim()
            ?: "Spotify Playlist"

        val coverUrl = extractCoverUrl(entity)
        val totalCount = (entity["totalCount"] as? JsonPrimitive)?.intOrNull
            ?: (entity["length"] as? JsonPrimitive)?.intOrNull

        val rawTracks = (entity["trackList"] as? JsonArray)
            ?: throw SpotifyImportException("No tracks found in this Spotify playlist. If it is private, use CSV Import instead.")

        val tracks = rawTracks.mapNotNull { el ->
            val obj = el as? JsonObject ?: return@mapNotNull null
            val title = (obj["title"] as? JsonPrimitive)?.contentOrNull?.trim()
                ?: (obj["name"] as? JsonPrimitive)?.contentOrNull?.trim()
                ?: return@mapNotNull null
            if (title.isEmpty()) return@mapNotNull null
            val artist = (obj["subtitle"] as? JsonPrimitive)?.contentOrNull?.trim()
                ?: (obj["artists"] as? JsonArray)?.mapNotNull { a ->
                    ((a as? JsonObject)?.get("name") as? JsonPrimitive)?.contentOrNull?.trim()
                }?.joinToString(", ")
                ?: ""
            val durationMs = (obj["duration"] as? JsonPrimitive)?.longOrNull
                ?: (obj["durationMs"] as? JsonPrimitive)?.longOrNull
                ?: (obj["duration_ms"] as? JsonPrimitive)?.longOrNull
                ?: 0L
            SpotifyImportTrack(title = title, artist = artist, durationMs = durationMs)
        }

        if (tracks.isEmpty()) {
            throw SpotifyImportException("No playable tracks found in this Spotify playlist. Export it as a CSV and use CSV Import instead.")
        }

        return ParsedSpotifyPlaylist(
            id = playlistId,
            name = name,
            coverUrl = coverUrl,
            tracks = tracks,
            totalCount = totalCount ?: tracks.size,
        )
    }

    private fun extractCoverUrl(entity: JsonObject): String? {
        val coverSources = entity["coverArt"]?.jsonObject?.get("sources") as? JsonArray
        val firstCover = (coverSources?.firstOrNull() as? JsonObject)?.get("url") as? JsonPrimitive
        if (firstCover?.contentOrNull?.isNotBlank() == true) return firstCover.contentOrNull

        val images = entity["images"] as? JsonArray
        val firstImg = (images?.firstOrNull() as? JsonObject)?.get("url") as? JsonPrimitive
        if (firstImg?.contentOrNull?.isNotBlank() == true) return firstImg.contentOrNull

        val visual = entity["visualIdentity"]?.jsonObject?.get("image") as? JsonArray
        val firstVis = (visual?.firstOrNull() as? JsonObject)?.get("url") as? JsonPrimitive
        return firstVis?.contentOrNull?.takeIf { it.isNotBlank() }
    }
}
