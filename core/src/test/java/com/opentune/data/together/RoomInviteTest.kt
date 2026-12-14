package com.opentune.data.together

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class RoomInviteTest {
    private val code = RoomCode.parse("K7QX-M2PA-9DTE")!!

    @Test fun webAppAndLegacyLinksAllOpenTheSameRoom() {
        assertEquals(code, RoomCode.parse(code.link))
        assertEquals(code, RoomCode.find("Listen with me\n${code.link}"))
        assertEquals(code, RoomCode.parse(code.appLink))
        assertEquals(code, RoomCode.find("Listen with me\n${code.appLink}"))
        // The link every install shares now, and the one older ones did.
        assertEquals("openmusic://together?code=${code.raw}", code.appLink)
        assertEquals(code, RoomCode.parse("openmusic://together?code=${code.raw}"))
        assertEquals(code, RoomCode.parse("opentune://together/${code.raw}"))
        assertEquals(code, RoomCode.parse("openmusic://together/${code.raw}"))
        assertEquals(code, RoomCode.parse("k7qx m2pa 9dte"))
    }

    @Test fun refusesUnrelatedHostsPathsAndPartialCodes() {
        assertNull(RoomCode.parse("https://evil.test/together/${code.raw}"))
        assertNull(RoomCode.parse("https://al0k-commits.github.io.evil.test/Open-Music/together/#code=${code.raw}"))
        assertNull(RoomCode.parse("https://al0k-commits.github.io/Other/together/#code=${code.raw}"))
        assertNull(RoomCode.parse("${code.appLink}AAAA"))
        assertNull(RoomCode.parse("https://al0k-commits.github.io/Open-Music/together/"))
        assertNull(RoomCode.parse("openmusic://elsewhere?code=${code.raw}"))
        assertNull(RoomCode.parse("openmusic://together?room=${code.raw}"))
    }
}
