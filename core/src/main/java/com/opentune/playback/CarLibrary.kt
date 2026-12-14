package com.opentune.playback

import com.opentune.data.radio.Radio
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Bundle
import androidx.media3.common.MediaItem
import androidx.media3.common.MediaMetadata
import androidx.media3.common.util.UnstableApi
import androidx.media3.session.MediaConstants
import androidx.media3.session.MediaSession
import com.opentune.data.DebugLog as Log
import com.opentune.data.MusicRepository
import com.opentune.data.account.AccountStore
import com.opentune.data.download.Downloads
import com.opentune.data.history.History
import com.opentune.data.library.LibraryStore
import com.opentune.data.model.BrowseType
import com.opentune.data.model.CARD_ART_PX
import com.opentune.data.model.HomeShelf
import com.opentune.data.model.SearchFilter
import com.opentune.data.model.SearchResult
import com.opentune.data.model.ShelfItem
import com.opentune.data.model.Song
import com.opentune.data.model.artworkAt
import com.opentune.data.subsonic.Subsonic
import java.util.Locale
import java.util.concurrent.ConcurrentHashMap

/**
 * What Android Auto (and any other media browser) can browse and play:
 *
 *  - Home: YouTube Music's shelves, each shown as a titled group;
 *  - Recent: this device's listening history;
 *  - Library: Liked, Downloads, your own music server, playlists made in
 *    the app and the account's YouTube playlists;
 *  - search, typed or spoken.
 *
 * Albums, playlists and artists open as their own pages. A song carries the
 * list it was shown in (`<parent>|<videoId>`), so tapping it queues that list
 * from there, as tapping a song in the app does; [resolve] turns those back
 * into the plain queue items the rest of the app uses.
 */
@UnstableApi
class CarLibrary(
    private val context: Context,
    /** Where a typed or spoken search goes; a test hands in its own. */
    private val searchMusic: suspend (String, SearchFilter) -> List<SearchResult> = { query, filter ->
        MusicRepository.search(query, filter)
    },
) {
    /** The songs last listed under each node, for queueing a tapped song's list. */
    private val listed = ConcurrentHashMap<String, List<Song>>()

    /** Every item handed out, so a browser can look one up again by id. */
    private val known = ConcurrentHashMap<String, MediaItem>()

    private var homeCache: Pair<Long, List<HomeShelf>>? = null

    fun root(): MediaItem = folder(ROOT, "OpenMusic", browsableStyle = MediaConstants.EXTRAS_VALUE_CONTENT_STYLE_GRID_ITEM)

    /** Extras for the root: search is supported, folders show as a grid and songs as a list. */
    fun rootExtras(): Bundle = Bundle().apply {
        putBoolean(EXTRA_SEARCH_SUPPORTED, true)
        putInt(MediaConstants.EXTRAS_KEY_CONTENT_STYLE_BROWSABLE, MediaConstants.EXTRAS_VALUE_CONTENT_STYLE_GRID_ITEM)
        putInt(MediaConstants.EXTRAS_KEY_CONTENT_STYLE_PLAYABLE, MediaConstants.EXTRAS_VALUE_CONTENT_STYLE_LIST_ITEM)
    }

    fun item(mediaId: String): MediaItem? = known[mediaId] ?: if (mediaId == ROOT) root() else null

    suspend fun children(parentId: String, browser: MediaSession.ControllerInfo?): List<MediaItem> {
        val items = when {
            parentId == ROOT -> listOf(
                folder(HOME, "Home", browsableStyle = MediaConstants.EXTRAS_VALUE_CONTENT_STYLE_GRID_ITEM),
                folder(RECENT, "Recent"),
                folder(LIBRARY, "Library", browsableStyle = MediaConstants.EXTRAS_VALUE_CONTENT_STYLE_LIST_ITEM),
            )
            parentId == HOME -> homeItems()
            parentId == RECENT -> songs(RECENT, History.recents(History.records.value, MAX_SONGS))
            parentId == LIBRARY -> libraryItems()
            parentId == LIKED -> songs(LIKED, LibraryStore.liked.value.map { it.toSong() })
            parentId == DOWNLOADS -> songs(DOWNLOADS, Downloads.doneNow().map { it.song.toSong() })
            // Favourite stations, then others played lately; next and previous change station.
            parentId == RADIO -> songs(RADIO, radioStations().map { it.toSong() })
            parentId.startsWith(PLAYLIST) -> {
                val playlist = LibraryStore.playlists.value.firstOrNull { it.id == parentId.removePrefix(PLAYLIST) }
                songs(parentId, playlist?.songs.orEmpty().map { it.toSong() })
            }
            parentId.startsWith(COLLECTION) ->
                songs(parentId, MusicRepository.collection(parentId.removePrefix(COLLECTION)).songs)
            parentId.startsWith(ARTIST) -> artistItems(parentId)
            parentId == SERVER -> serverItems()
            parentId.startsWith(SERVER_ALBUM) -> songs(parentId, Subsonic.album(parentId.removePrefix(SERVER_ALBUM)).second)
            parentId.startsWith(SERVER_PLAYLIST) -> songs(parentId, Subsonic.playlist(parentId.removePrefix(SERVER_PLAYLIST)).second)
            else -> emptyList()
        }
        grantArtwork(items, browser)
        return items
    }

    suspend fun search(query: String, browser: MediaSession.ControllerInfo): List<MediaItem> {
        val asked = query.trim()
        val lower = asked.lowercase(Locale.ROOT)
        // What the phone itself has comes first — its playlists, its liked and
        // recently played songs — and YouTube Music's matches after.
        val localLists = if (lower.isEmpty()) emptyList() else {
            LibraryStore.playlists.value
                .filter { it.name.lowercase(Locale.ROOT).contains(lower) }
                .map { p ->
                    folder(
                        "$PLAYLIST${p.id}", p.name, com.opentune.i18n.Tr.f("{0} songs", p.songs.size),
                        p.songs.firstOrNull()?.thumbnailUrl, MediaMetadata.MEDIA_TYPE_PLAYLIST,
                    )
                }
        }
        val localTracks = if (lower.isEmpty()) emptyList() else localSongs(lower)
        val results = runCatching { searchMusic(asked, SearchFilter.ALL) }.getOrDefault(emptyList())
        val tracks = (localTracks + results.mapNotNull(::songOf)).distinctBy { it.videoId }
        listed[SEARCH] = tracks
        val items = localLists + tracks.map { song(SEARCH, it) } + results.mapNotNull { result ->
            when (result) {
                is SearchResult.TopTrack, is SearchResult.Track -> null
                is SearchResult.Browse -> browseFolder(result.item.browseId, result.item.title, result.item.subtitle, result.item.thumbnailUrl, null)
            }
        }
        val all = items.take(MAX_SONGS)
        grantArtwork(all, browser)
        return all
    }

    /**
     * Items a browser asked to play, as queue items. A single tapped song
     * brings its list with it (see [queueFor]); a spoken request ("play … on OpenTune")
     * plays the best match, and autoplay carries on after it.
     */
    suspend fun resolve(items: List<MediaItem>, startIndex: Int, startPositionMs: Long): MediaSession.MediaItemsWithStartPosition {
        val single = items.singleOrNull()
        if (single != null) {
            val query = single.requestMetadata.searchQuery
            // Media3 turns the Assistant's play-from-search into an item whose
            // search query says what was asked; a blank one with no id means
            // "play some music". Both resolve here, before any browsing.
            if (query != null && (query.isNotBlank() || single.mediaId.isEmpty())) return voice(query)
            val (parent, videoId) = split(single.mediaId) ?: (null to single.mediaId)
            if (parent != null) {
                val songs = listed[parent] ?: run {
                    runCatching { children(parent, null) }
                    listed[parent]
                }
                val at = songs?.indexOfFirst { it.videoId == videoId } ?: -1
                if (songs != null && at >= 0) {
                    val (queue, start) = queueFor(parent, songs, at)
                    return MediaSession.MediaItemsWithStartPosition(queue.map { it.toMediaItem() }, start, startPositionMs)
                }
            }
        }
        return MediaSession.MediaItemsWithStartPosition(items.map(::toQueueItem), startIndex, startPositionMs)
    }

    /**
     * The queue for the song at [at] in [songs], tapped in the list [parent]: a list of its own
     * (an album, a playlist, Liked songs, an artist's top songs, the radio stations) plays on from
     * there, in its order. Home's rows of songs (Quick picks, Listen again), Recent and search
     * results only sit together loosely: the song plays alone, and its radio follows it, as on
     * YouTube Music and in the app. Queued with the rest of such a row, the songs after it had
     * nothing to do with the song playing.
     */
    internal fun queueFor(parent: String, songs: List<Song>, at: Int): Pair<List<Song>, Int> =
        if (parent.startsWith(HOME_SHELF) || parent == RECENT || parent == SEARCH) listOf(songs[at]) to 0
        else songs to at

    /** A queue item for anything a controller sends: the app's own, or a browsed song. */
    fun toQueueItem(item: MediaItem): MediaItem {
        val videoId = split(item.mediaId)?.second ?: item.mediaId
        if (videoId == item.mediaId) return item.buildUpon().setUri(trackUri(videoId)).build()
        val known = listed.values.firstNotNullOfOrNull { list -> list.firstOrNull { it.videoId == videoId } }
        val song = known ?: Song(
            videoId = videoId,
            title = item.mediaMetadata.title?.toString().orEmpty(),
            artist = item.mediaMetadata.artist?.toString().orEmpty(),
            thumbnailUrl = null,
        )
        return song.toMediaItem()
    }

    private suspend fun voice(query: String): MediaSession.MediaItemsWithStartPosition {
        val songs = voiceQueue(query)
        Log.d(TAG, "voice request \"$query\": ${songs.size} song(s)")
        return MediaSession.MediaItemsWithStartPosition(songs.map { it.toMediaItem() }, 0, 0L)
    }

    /**
     * What a spoken request plays, the phone's own lists first: "liked songs",
     * a playlist by its name, a song it already knows, and YouTube Music after.
     * A blank request is "play music": where the person left off, or the liked
     * songs when there is no history.
     *
     * @param focus what the Assistant said it was looking for
     * (`MediaStore.EXTRA_MEDIA_FOCUS`), so "play <name>" prefers a playlist
     * over a song that shares the name.
     */
    suspend fun voiceQueue(query: String, focus: String? = null): List<Song> {
        val spoken = query.trim()
        if (spoken.isEmpty()) {
            return History.recents(History.records.value, MAX_SONGS).ifEmpty {
                LibraryStore.liked.value.shuffled().map { it.toSong() }
            }
        }
        val asked = spoken.lowercase(Locale.ROOT)
        if (likedRequest(asked)) return LibraryStore.liked.value.map { it.toSong() }
        playlistNamed(asked, wanted = focus?.contains("playlist") == true)?.let { return it }
        localSong(asked)?.let { return listOf(it) }
        // The mixed search leads with YouTube's best match; songs only if it has none.
        return searchMusic(spoken, SearchFilter.ALL).firstNotNullOfOrNull(::songOf)?.let(::listOf)
            ?: searchMusic(spoken, SearchFilter.SONGS).mapNotNull(::songOf).take(1)
    }

    /** "Play my liked songs", "play favourites": the one list with no page of its own to name. */
    private fun likedRequest(asked: String): Boolean =
        asked == "liked" || asked == "my likes" || asked == "liked songs" || asked == "my liked songs" ||
            asked == "favorites" || asked == "favourites" || asked.contains("liked songs")

    /** The person's own playlist a request names, if one does. */
    private fun playlistNamed(asked: String, wanted: Boolean): List<Song>? {
        val playlists = LibraryStore.playlists.value
        val match = playlists.firstOrNull { it.name.lowercase(Locale.ROOT) == asked }
            ?: playlists.firstOrNull {
                val name = it.name.lowercase(Locale.ROOT)
                name.length >= 3 && (name.contains(asked) || asked.contains(name))
            }
            ?: return null
        // A vague word ("mix", "the") shouldn't take a request away from the song search.
        if (!wanted && match.name.length < 3) return null
        return match.songs.map { it.toSong() }.ifEmpty { null }
    }

    /** A song already on the phone that the request names by title and artist. */
    private fun localSong(asked: String): Song? = localSongs(asked).firstOrNull()

    /** Songs in the liked list and the recent history that match every asked word. */
    private fun localSongs(asked: String): List<Song> {
        val words = asked.split(Regex("\\s+")).filter { it.isNotBlank() && it !in FILLER_WORDS }
        if (words.isEmpty()) return emptyList()
        return (LibraryStore.liked.value.map { it.toSong() } + History.recents(History.records.value, MAX_SONGS))
            .distinctBy { it.videoId }
            .filter { song ->
                val text = "${song.title} ${song.artist}".lowercase(Locale.ROOT)
                words.all { text.contains(it) }
            }
    }

    private suspend fun homeItems(): List<MediaItem> {
        val now = System.currentTimeMillis()
        val shelves = homeCache?.takeIf { now - it.first < HOME_FRESH_MS }?.second
            ?: com.opentune.data.ContentFilter.shelves(MusicRepository.home() + MusicRepository.homeMore.value).also { homeCache = now to it }
        // Hidden songs are taken off on every read, so hiding one shows at once rather than when the cache runs out.
        return LibraryStore.hidden.value.shelves(shelves).take(MAX_SHELVES).flatMapIndexed { index, shelf ->
            val parent = "$HOME_SHELF$index"
            val shelfSongs = shelf.items.mapNotNull { it.toSongOrNull() }
            listed[parent] = shelfSongs
            shelf.items.take(PER_SHELF).mapNotNull { item ->
                val browseId = item.browseId
                val built = if (browseId != null) {
                    browseFolder(browseId, item.title, item.subtitle, item.thumbnailUrl, shelf.title)
                } else {
                    item.toSongOrNull()?.let { song(parent, it, group = shelf.title) }
                }
                built
            }
        }
    }

    private suspend fun libraryItems(): List<MediaItem> = buildList {
        val liked = LibraryStore.liked.value
        add(folder(LIKED, "Liked songs", subtitle = com.opentune.i18n.Tr.f("{0} songs", liked.size), artwork = liked.firstOrNull()?.thumbnailUrl))
        val downloads = Downloads.doneNow()
        add(folder(DOWNLOADS, "Downloads", subtitle = com.opentune.i18n.Tr.f("{0} songs", downloads.size), artwork = downloads.firstOrNull()?.song?.thumbnailUrl))
        LibraryStore.playlists.value.forEach { p ->
            add(folder("$PLAYLIST${p.id}", p.name, subtitle = com.opentune.i18n.Tr.f("{0} songs", p.songs.size), artwork = p.songs.firstOrNull()?.thumbnailUrl, type = MediaMetadata.MEDIA_TYPE_PLAYLIST))
        }
        if (radioStations().isNotEmpty()) {
            add(folder(RADIO, "Radio", subtitle = "Your stations", artwork = radioStations().firstOrNull()?.favicon))
        }
        Subsonic.server.value?.let { server ->
            add(folder(SERVER, "Your music server", subtitle = server.url.substringAfter("://"), browsableStyle = MediaConstants.EXTRAS_VALUE_CONTENT_STYLE_GRID_ITEM))
        }
        if (AccountStore.signedIn.value) {
            // One linked to a playlist above is already listed, as that one.
            val account = runCatching { MusicRepository.libraryPlaylists() }.getOrDefault(emptyList())
            com.opentune.data.library.PlaylistLinks.unlinked(account, LibraryStore.playlists.value).forEach { p ->
                p.browseId?.let { add(browseFolder(it, p.title, p.subtitle, p.thumbnailUrl, null)) }
            }
        }
    }

    /** Your own server: its newest albums, then its playlists. */
    private suspend fun serverItems(): List<MediaItem> {
        val albums = runCatching { Subsonic.albums("newest", PER_SHELF * 4) }.getOrDefault(emptyList()).map { a ->
            folder("$SERVER_ALBUM${a.id}", a.name, a.artist, a.cover, MediaMetadata.MEDIA_TYPE_ALBUM, group = "Recently added")
        }
        val playlists = runCatching { Subsonic.playlists() }.getOrDefault(emptyList()).map { p ->
            folder("$SERVER_PLAYLIST${p.id}", p.name, com.opentune.i18n.Tr.f("{0} songs", p.songCount), p.cover, MediaMetadata.MEDIA_TYPE_PLAYLIST, group = "Playlists")
        }
        return albums + playlists
    }

    private suspend fun artistItems(parentId: String): List<MediaItem> {
        val page = MusicRepository.artist(parentId.removePrefix(ARTIST))
        val top = songs(parentId, page.songs.take(MAX_SONGS), group = "Top songs")
        val more = page.sections.flatMap { section ->
            section.items.take(PER_SHELF).mapNotNull { item ->
                item.browseId?.let { browseFolder(it, item.title, item.subtitle, item.thumbnailUrl, section.title) }
            }
        }
        return top + more
    }

    private fun radioStations() = (Radio.favourites.value + Radio.recent.value).distinctBy { it.uuid }

    private fun songs(parent: String, songs: List<Song>, group: String? = null): List<MediaItem> {
        listed[parent] = songs
        return songs.take(MAX_SONGS).map { song(parent, it, group) }
    }

    private fun song(parent: String, song: Song, group: String? = null): MediaItem {
        val id = "$parent$SEP${song.videoId}"
        return MediaItem.Builder()
            .setMediaId(id)
            .setMediaMetadata(
                MediaMetadata.Builder()
                    .setTitle(song.title)
                    .setArtist(song.artist)
                    .setAlbumTitle(song.albumName)
                    .setArtworkUri(CarArtwork.uriFor(context, song.videoId, song.thumbnailUrl))
                    .setIsPlayable(true)
                    .setIsBrowsable(false)
                    .setMediaType(MediaMetadata.MEDIA_TYPE_MUSIC)
                    .setExtras(groupExtras(group))
                    .build(),
            )
            .build()
            .also { known[id] = it }
    }

    /** An album, playlist or artist: a page of its own. */
    private fun browseFolder(browseId: String, title: String, subtitle: String, art: String?, group: String?): MediaItem =
        when (MusicRepository.typeOf(browseId)) {
            BrowseType.ARTIST -> folder("$ARTIST$browseId", title, subtitle, art, MediaMetadata.MEDIA_TYPE_ARTIST, group)
            BrowseType.ALBUM -> folder("$COLLECTION$browseId", title, subtitle, art, MediaMetadata.MEDIA_TYPE_ALBUM, group)
            else -> folder("$COLLECTION$browseId", title, subtitle, art, MediaMetadata.MEDIA_TYPE_PLAYLIST, group)
        }

    private fun folder(
        id: String,
        title: String,
        subtitle: String? = null,
        artwork: String? = null,
        type: Int = MediaMetadata.MEDIA_TYPE_FOLDER_MIXED,
        group: String? = null,
        browsableStyle: Int? = null,
    ): MediaItem = MediaItem.Builder()
        .setMediaId(id)
        .setMediaMetadata(
            MediaMetadata.Builder()
                // The car draws these itself, so they're put in the app's language here.
                .setTitle(com.opentune.i18n.Tr.t(title))
                .setSubtitle(subtitle?.takeIf { it.isNotBlank() }?.let(com.opentune.i18n.Tr::t))
                .setArtworkUri(CarArtwork.uriFor(context, null, artwork))
                .setIsPlayable(false)
                .setIsBrowsable(true)
                .setMediaType(type)
                .setExtras(
                    groupExtras(group?.let(com.opentune.i18n.Tr::t)).apply {
                        browsableStyle?.let { putInt(MediaConstants.EXTRAS_KEY_CONTENT_STYLE_BROWSABLE, it) }
                    },
                )
                .build(),
        )
        .build()
        .also { known[id] = it }

    private fun groupExtras(group: String?) = Bundle().apply {
        group?.takeIf { it.isNotBlank() }?.let { putString(MediaConstants.EXTRAS_KEY_CONTENT_STYLE_GROUP_TITLE, it) }
    }

    /** Lets the browser that asked read the artwork this app serves it. */
    private fun grantArtwork(items: List<MediaItem>, browser: MediaSession.ControllerInfo?) {
        val pkg = browser?.packageName?.takeIf { it.isNotBlank() && it != context.packageName } ?: return
        items.mapNotNull { it.mediaMetadata.artworkUri }.filter { it.scheme == "content" }.forEach { uri ->
            runCatching { context.grantUriPermission(pkg, uri, Intent.FLAG_GRANT_READ_URI_PERMISSION) }
        }
    }

    private fun ShelfItem.toSongOrNull(): Song? = videoId?.takeIf { browseId == null }?.let {
        Song(videoId = it, title = title, artist = com.opentune.data.innertube.InnertubeParser.artistFromSubtitle(subtitle), thumbnailUrl = thumbnailUrl)
    }

    private fun songOf(result: SearchResult): Song? = when (result) {
        is SearchResult.TopTrack -> result.song
        is SearchResult.Track -> result.song
        is SearchResult.Browse -> null
    }

    private fun split(mediaId: String): Pair<String, String>? {
        val at = mediaId.lastIndexOf(SEP)
        return if (at <= 0) null else mediaId.substring(0, at) to mediaId.substring(at + 1)
    }

    companion object {
        private const val TAG = "CarLibrary"
        const val ROOT = "root"
        const val HOME = "home"
        const val RECENT = "recent"
        const val LIBRARY = "library"
        const val LIKED = "liked"
        const val DOWNLOADS = "downloads"
        const val SEARCH = "search"
        internal const val HOME_SHELF = "home:"
        private const val PLAYLIST = "playlist:"
        private const val COLLECTION = "collection:"
        private const val ARTIST = "artist:"
        const val SERVER = "server"
        const val RADIO = "radio"
        private const val SERVER_ALBUM = "server-album:"
        private const val SERVER_PLAYLIST = "server-playlist:"
        private const val SEP = '|'
        private const val MAX_SONGS = 100
        private const val MAX_SHELVES = 12
        private const val PER_SHELF = 8
        private const val HOME_FRESH_MS = 10 * 60 * 1000L
        /** Android Auto shows its search box when the root says so. */
        private const val EXTRA_SEARCH_SUPPORTED = "android.media.browse.SEARCH_SUPPORTED"
        /** Words in a spoken request that say what to do, not what to find. */
        private val FILLER_WORDS = setOf(
            "play", "some", "a", "an", "the", "my", "by", "on", "of", "from",
            "openmusic", "opentune", "music", "song", "songs",
        )
    }
}

/**
 * Artwork URIs Android Auto can load. It won't fetch web addresses for the
 * items it browses, so covers go through [ArtworkProvider] as content URIs:
 * a download's own cover file when there is one, the web image otherwise.
 */
object CarArtwork {
    fun uriFor(context: Context, videoId: String?, url: String?): Uri? {
        val authority = "${context.packageName}.artwork"
        if (videoId != null && Downloads.artFor(videoId) != null) {
            return Uri.Builder().scheme("content").authority(authority).appendPath("download").appendPath(videoId).build()
        }
        val web = Subsonic.resolveCover(url, CARD_ART_PX)?.artworkAt(CARD_ART_PX) ?: return null
        return Uri.Builder().scheme("content").authority(authority).appendPath("web").appendQueryParameter("u", web).build()
    }
}
