package com.opentune.data.sync

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class SpotifyLinkParserTest {
    @Test
    fun extractsPlaylistIdsFromLinksAndUris() {
        assertEquals(
            "37i9dQZF1DXcBWIGoYBM5M",
            SpotifyLinkParser.extractPlaylistId("https://open.spotify.com/playlist/37i9dQZF1DXcBWIGoYBM5M?si=abc123"),
        )
        assertEquals(
            "37i9dQZF1DXcBWIGoYBM5M",
            SpotifyLinkParser.extractPlaylistId("https://open.spotify.com/intl-en/embed/playlist/37i9dQZF1DXcBWIGoYBM5M"),
        )
        assertEquals(
            "5ABHKGoOzxkaa28ttQV9sE",
            SpotifyLinkParser.extractPlaylistId("spotify:playlist:5ABHKGoOzxkaa28ttQV9sE"),
        )
        assertNull(SpotifyLinkParser.extractPlaylistId("https://open.spotify.com/track/12345"))
        assertNull(SpotifyLinkParser.extractPlaylistId("not a link"))
    }

    @Test
    fun parsesEmbedNextDataFixture() {
        val html = """
            <!doctype html>
            <html>
            <head><title>Spotify</title></head>
            <body>
            <script id="__NEXT_DATA__" type="application/json">
            {
              "props": {
                "pageProps": {
                  "state": {
                    "data": {
                      "entity": {
                        "name": "Late Night Drive",
                        "totalCount": 2,
                        "coverArt": {
                          "sources": [
                            { "url": "https://i.scdn.co/image/cover123" }
                          ]
                        },
                        "trackList": [
                          {
                            "title": "Blinding Lights",
                            "subtitle": "The Weeknd",
                            "duration": 200040
                          },
                          {
                            "title": "Midnight City",
                            "subtitle": "M83",
                            "duration": 243960
                          }
                        ]
                      }
                    }
                  }
                }
              }
            }
            </script>
            </body>
            </html>
        """.trimIndent()

        val parsed = SpotifyLinkParser.parseEmbedHtml(html, "37i9dQZF1DXcBWIGoYBM5M")
        assertEquals("Late Night Drive", parsed.name)
        assertEquals("https://i.scdn.co/image/cover123", parsed.coverUrl)
        assertFalse(parsed.hasMoreThan100)
        assertEquals(2, parsed.tracks.size)
        assertEquals("Blinding Lights", parsed.tracks[0].title)
        assertEquals("The Weeknd", parsed.tracks[0].artist)
        assertEquals(200040L, parsed.tracks[0].durationMs)
    }

    @Test
    fun marksPlaylistsWithMoreThan100TracksAndRejectsPrivate() {
        val over100Html = """
            <script id="__NEXT_DATA__" type="application/json">
            {
              "props": { "pageProps": { "state": { "data": { "entity": {
                "name": "Huge Mix",
                "totalCount": 145,
                "trackList": [
                  { "title": "Song 1", "subtitle": "Artist 1", "duration": 180000 }
                ]
              } } } } }
            }
            </script>
        """.trimIndent()

        val parsed = SpotifyLinkParser.parseEmbedHtml(over100Html, "abc123")
        assertTrue(parsed.hasMoreThan100)
        assertEquals(145, parsed.totalCount)

        val err = runCatching {
            SpotifyLinkParser.parseEmbedHtml("<html><body>Unavailable</body></html>", "priv123")
        }.exceptionOrNull()
        assertTrue(err is SpotifyImportException)
        assertTrue(err?.message?.contains("CSV", ignoreCase = true) == true)
    }
}
