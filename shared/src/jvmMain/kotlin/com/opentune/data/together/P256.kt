package com.opentune.data.together

import java.math.BigInteger
import java.security.KeyFactory
import java.security.KeyPairGenerator
import java.security.PrivateKey
import java.security.SecureRandom
import java.security.interfaces.ECPublicKey
import java.security.spec.ECFieldFp
import java.security.spec.ECGenParameterSpec
import java.security.spec.ECParameterSpec
import java.security.spec.ECPoint
import java.security.spec.ECPublicKeySpec
import javax.crypto.KeyAgreement

/**
 * ECDH on NIST P-256, the curve every platform has built in: CryptoKit on
 * Apple's systems, the JDK's own provider everywhere else. Listen Together
 * hands the room key over with it whenever both phones can do it, since a
 * phone without secp256k1 (an iPhone) can't take part in the older
 * Schnorr-based handoff.
 *
 * A public key travels as the 65 bytes `0x04 || X || Y`, base64'd in the
 * messages. Both sides end up with the same 32-byte shared X, which is hashed
 * into the AES key that seals the room key.
 */
object P256 {
    private val random = SecureRandom()
    private val generator = KeyPairGenerator.getInstance("EC").apply { initialize(ECGenParameterSpec("secp256r1"), random) }
    private val factory = KeyFactory.getInstance("EC")
    private val params: ECParameterSpec by lazy { (generator.generateKeyPair().public as ECPublicKey).params }

    /** A throwaway key pair; its [public] half is the 65-byte point to send along. */
    class KeyPair(val private: PrivateKey, val public: ByteArray)

    fun newPair(): KeyPair {
        val pair = generator.generateKeyPair()
        return KeyPair(pair.private, (pair.public as ECPublicKey).toPoint())
    }

    /** The point [bytes] names, or null if it isn't a P-256 point. */
    fun point(bytes: ByteArray): ECPoint? {
        if (bytes.size != 65 || bytes[0] != 4.toByte()) return null
        val prime = (params.curve.field as? ECFieldFp)?.p ?: return null
        val x = BigInteger(1, bytes.copyOfRange(1, 33))
        val y = BigInteger(1, bytes.copyOfRange(33, 65))
        if (x >= prime || y >= prime) return null
        return ECPoint(x, y)
    }

    /** The x coordinate of [mine] times the point [theirs]: the shared secret, 32 bytes. */
    fun sharedSecret(mine: PrivateKey, theirs: ByteArray): ByteArray? {
        val point = point(theirs) ?: return null
        return runCatching {
            val agreement = KeyAgreement.getInstance("ECDH")
            agreement.init(mine)
            agreement.doPhase(factory.generatePublic(ECPublicKeySpec(point, params)), true)
            agreement.generateSecret().let { if (it.size == 32) it else ByteArray(32 - it.size) + it }
        }.getOrNull()
    }

    private fun ECPublicKey.toPoint(): ByteArray = byteArrayOf(4) + fixed32(w.affineX) + fixed32(w.affineY)

    private fun fixed32(value: BigInteger): ByteArray {
        val raw = value.toByteArray()
        return when {
            raw.size == 32 -> raw
            raw.size > 32 -> raw.copyOfRange(raw.size - 32, raw.size)
            else -> ByteArray(32 - raw.size) + raw
        }
    }
}
