package com.opentune.playback

import android.content.ComponentName
import android.content.Context
import android.content.Intent
import androidx.core.content.ContextCompat
import com.opentune.data.model.Song

/**
 * The start command a home-screen widget, the Assistant or a voice request sends the player
 * service to play songs without waiting for a screen (see PlaybackService.onStartCommand):
 * the songs as four parallel arrays, or a list the service knows by name.
 */
object PlaySongs {
    const val ACTION = "com.opentune.PLAY_SONGS"
    const val EXTRA_IDS = "ids"
    const val EXTRA_TITLES = "titles"
    const val EXTRA_ARTISTS = "artists"
    const val EXTRA_THUMBS = "thumbs"
    const val EXTRA_LIST = "list"
    /** The liked songs, in a random order. */
    const val LIST_LIKED = "liked"

    /** The most songs one start command carries; the service keeps the same cap. */
    const val MAX_SONGS = 300

    /**
     * A start command for the player service: play [songs], or with none, carry
     * on with the queue as it was (which is what "resume" asks for).
     */
    fun intent(context: Context, songs: List<Song> = emptyList()): Intent {
        val intent = Intent(ACTION).setComponent(ComponentName(context, PlaybackService::class.java))
        if (songs.isNotEmpty()) {
            val played = songs.take(MAX_SONGS)
            intent.putExtra(EXTRA_IDS, played.map { it.videoId }.toTypedArray())
            intent.putExtra(EXTRA_TITLES, played.map { it.title }.toTypedArray())
            intent.putExtra(EXTRA_ARTISTS, played.map { it.artist }.toTypedArray())
            intent.putExtra(EXTRA_THUMBS, played.map { it.thumbnailUrl.orEmpty() }.toTypedArray())
        }
        return intent
    }

    /**
     * Starts the player on [songs] from a place that has the foreground (the
     * Assistant's voice request opens the app). Playing at once is what puts
     * the service in the foreground, as it is for the widget's play key.
     */
    fun play(context: Context, songs: List<Song> = emptyList()) {
        ContextCompat.startForegroundService(context, intent(context, songs))
    }
}
