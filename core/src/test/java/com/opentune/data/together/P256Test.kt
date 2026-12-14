package com.opentune.data.together

import java.util.Base64
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class P256Test {
    private val code = RoomCode.parse("K7QX-M2PA-9DTE")!!

    @Test fun bothSidesDeriveTheSameSharedSecret() {
        val a = P256.newPair()
        val b = P256.newPair()
        assertArrayEquals(P256.sharedSecret(a.private, b.public), P256.sharedSecret(b.private, a.public))
        assertEquals(32, P256.sharedSecret(a.private, b.public)!!.size)
    }

    @Test fun roomKeyTravelsWrappedForAP256Guest() {
        val room = RoomKey.random(code.tag)
        val guest = P256.newPair()
        val ephemeral = P256.newPair()
        val wrapped = room.wrapForP256(guest.public, ephemeral)!!
        assertTrue(wrapped.startsWith(RoomKey.P256_HEADER))
        val opened = RoomKey.unwrapWithP256(wrapped, guest.private, ephemeral.public, code.tag)
        assertNotNull(opened)
        assertEquals("hello", opened!!.open(room.seal("hello")))
    }

    @Test fun anotherGuestsKeyOpensNothing() {
        val room = RoomKey.random(code.tag)
        val guest = P256.newPair()
        val other = P256.newPair()
        val ephemeral = P256.newPair()
        val wrapped = room.wrapForP256(guest.public, ephemeral)!!
        assertNull(RoomKey.unwrapWithP256(wrapped, other.private, ephemeral.public, code.tag))
        // A key wrapped for another room's tag opens nothing either.
        val elsewhere = RoomCode.parse("AAAA-BBBB-CCCC")
        if (elsewhere != null) assertNull(RoomKey.unwrapWithP256(wrapped, guest.private, ephemeral.public, elsewhere.tag))
    }

    @Test fun thePublicHalfIsAnUncompressedPoint() {
        val pair = P256.newPair()
        assertEquals(65, pair.public.size)
        assertEquals(4, pair.public[0].toInt())
        assertEquals(65, Base64.getDecoder().decode(Base64.getEncoder().encodeToString(pair.public)).size)
        assertNull(P256.point(byteArrayOf(1, 2, 3)))
    }
}
