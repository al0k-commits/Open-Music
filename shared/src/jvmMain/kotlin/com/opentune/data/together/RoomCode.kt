package com.opentune.data.together

import java.security.MessageDigest
import java.security.SecureRandom
import javax.crypto.Cipher
import javax.crypto.SecretKeyFactory
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.PBEKeySpec
import javax.crypto.spec.SecretKeySpec

/**
 * A room is named by a 12-character code, like K7QX-M2PA-9DTE. Everything
 * else comes from it: the tag relays file the room's messages under, and
 * the key they're encrypted with. Relays only ever see the tag and
 * ciphertext; whoever has the code can read and write.
 */
class RoomCode private constructor(val raw: String) {
    /** "K7QX-M2PA-9DTE" */
    val pretty: String get() = raw.chunked(4).joinToString("-")

    /** What relays index the room's events by; reveals nothing about the code. */
    val tag: String by lazy { sha256("opentune/together/tag/$raw").toHex().take(32) }

    /** AES-256 key for the room's messages, stretched so the code can't be guessed quickly from the tag. */
    private val key: SecretKeySpec by lazy {
        val spec = PBEKeySpec(raw.toCharArray(), "opentune/together/key".toByteArray(), ITERATIONS, 256)
        SecretKeySpec(SecretKeyFactory.getInstance("PBKDF2WithHmacSHA256").generateSecret(spec).encoded, "AES")
    }

    /** Encrypts [plain] as base64(iv || ciphertext), bound to this room's tag. */
    fun seal(plain: String): String = gcmSeal(key, tag, plain)

    /** The plain text of a [seal]ed message, or null if it isn't one of this room's. */
    fun open(sealed: String): String? = gcmOpen(key, tag, sealed)

    /** A link that opens the room in OpenMusic on any platform. */
    val appLink: String get() = "openmusic://together?code=$raw"
    val link: String get() = "https://al0k-commits.github.io/Open-Music/together/#code=$raw"

    override fun equals(other: Any?) = other is RoomCode && other.raw == raw
    override fun hashCode() = raw.hashCode()
    override fun toString() = pretty

    companion object {
        /** No 0/O or 1/I, so a code read aloud or off a screen can't be misread. */
        const val ALPHABET = "23456789ABCDEFGHJKLMNPQRSTUVWXYZ"
        const val LENGTH = 12
        private const val ITERATIONS = 40_000
        private val random = SecureRandom()

        fun generate() = RoomCode(String(CharArray(LENGTH) { ALPHABET[random.nextInt(ALPHABET.length)] }))

        /** A code typed or pasted in any form ("k7qx m2pa-9dte", or inside a link); null if it isn't one. */
        fun parse(text: String?): RoomCode? {
            text ?: return null
            val value = text.trim()
            val uri = runCatching { java.net.URI(value) }.getOrNull()
            val candidate = when {
                // openmusic://together?code=…, the link every platform's install takes.
                uri?.scheme.equals("openmusic", ignoreCase = true) && uri?.host == "together" ->
                    uri!!.query?.split('&')?.firstNotNullOfOrNull { part ->
                        part.takeIf { it.startsWith("code=") }?.removePrefix("code=")
                    } ?: uri.path.trim('/').takeIf { it.isNotEmpty() } ?: return null
                // opentune://together/<code>, the link older installs shared.
                uri?.scheme.equals("opentune", ignoreCase = true) && uri?.host == "together" -> uri.path.trim('/')
                uri?.scheme == "https" && uri.host == "al0k-commits.github.io" && uri.path.trimEnd('/') == "/Open-Music/together" ->
                    uri.fragment?.takeIf { it.startsWith("code=") }?.removePrefix("code=") ?: return null
                uri?.scheme != null -> return null
                else -> value
            }
            if (!candidate.matches(Regex("[A-Za-z0-9\\s-]+"))) return null
            val cleaned = candidate.uppercase().filter { it.isLetterOrDigit() }
            return cleaned.takeIf { it.length == LENGTH && it.all { c -> c in ALPHABET } }?.let(::RoomCode)
        }

        /** A valid invite URL or printed code in a shared message. */
        fun find(text: String?): RoomCode? {
            text ?: return null
            Regex("""(?:https://|opentune://|openmusic://)\S+""").findAll(text).forEach { match ->
                parse(match.value.trimEnd('.', ',', ')'))?.let { return it }
            }
            val group = "[$ALPHABET]{4}"
            return Regex("""\b$group-$group-$group\b""", RegexOption.IGNORE_CASE).find(text)?.value?.let(::parse)
        }

        internal fun sha256(s: String): ByteArray = MessageDigest.getInstance("SHA-256").digest(s.toByteArray())
    }
}

/**
 * The key a room's own messages travel under once someone is let in: random,
 * made by the host, and handed only to the people it approves (see
 * [wrapFor]). The code alone opens just the lobby, where people knock.
 */
class RoomKey(internal val bytes: ByteArray, private val tag: String) {
    private val spec = SecretKeySpec(bytes, "AES")
    fun seal(plain: String): String = gcmSeal(spec, tag, plain)
    fun open(sealed: String): String? = gcmOpen(spec, tag, sealed)

    /** This key, sealed so only the holder of the private key matching [theirPublic] can open it. */
    fun wrapFor(myPrivate: ByteArray, theirPublic: ByteArray): String? {
        val shared = Schnorr.sharedSecret(myPrivate, theirPublic) ?: return null
        return gcmSeal(admitKey(shared), tag, java.util.Base64.getEncoder().encodeToString(bytes))
    }

    /**
     * This key, sealed for [theirPublic] (a P-256 point) with a throwaway
     * [ephemeral] pair; its public half travels in the message, so the other
     * phone needs no key of ours on that curve.
     */
    fun wrapForP256(theirPublic: ByteArray, ephemeral: P256.KeyPair): String? {
        val shared = P256.sharedSecret(ephemeral.private, theirPublic) ?: return null
        return P256_HEADER + gcmSeal(p256Key(shared), tag, java.util.Base64.getEncoder().encodeToString(bytes))
    }

    companion object {
        /** Marks a room key wrapped with P-256 rather than the older Schnorr handoff. */
        const val P256_HEADER = "p256:"

        private val rng = SecureRandom()
        fun random(tag: String) = RoomKey(ByteArray(32).also(rng::nextBytes), tag)

        /** A key [wrapFor] sealed for us, from the host whose public key is [theirPublic]. */
        fun unwrap(wrapped: String, myPrivate: ByteArray, theirPublic: ByteArray, tag: String): RoomKey? {
            val shared = Schnorr.sharedSecret(myPrivate, theirPublic) ?: return null
            val plain = gcmOpen(admitKey(shared), tag, wrapped) ?: return null
            val bytes = runCatching { java.util.Base64.getDecoder().decode(plain) }.getOrNull()?.takeIf { it.size == 32 } ?: return null
            return RoomKey(bytes, tag)
        }

        /** A key [wrapForP256] sealed for us, from the host's throwaway [ephemeral] public half. */
        fun unwrapWithP256(wrapped: String, myPrivate: java.security.PrivateKey, ephemeral: ByteArray, tag: String): RoomKey? {
            if (!wrapped.startsWith(P256_HEADER)) return null
            val shared = P256.sharedSecret(myPrivate, ephemeral) ?: return null
            val plain = gcmOpen(p256Key(shared), tag, wrapped.removePrefix(P256_HEADER)) ?: return null
            val bytes = runCatching { java.util.Base64.getDecoder().decode(plain) }.getOrNull()?.takeIf { it.size == 32 } ?: return null
            return RoomKey(bytes, tag)
        }

        private fun admitKey(shared: ByteArray) =
            SecretKeySpec(MessageDigest.getInstance("SHA-256").digest("opentune/together/admit".toByteArray() + shared), "AES")

        private fun p256Key(shared: ByteArray) =
            SecretKeySpec(MessageDigest.getInstance("SHA-256").digest("opentune/together/admit/p256".toByteArray() + shared), "AES")
    }
}

private val gcmRandom = SecureRandom()

/** AES-GCM: base64(iv || ciphertext), with [tag] as associated data. */
fun gcmSeal(key: SecretKeySpec, tag: String, plain: String): String {
    val iv = ByteArray(12).also(gcmRandom::nextBytes)
    val c = Cipher.getInstance("AES/GCM/NoPadding")
    c.init(Cipher.ENCRYPT_MODE, key, GCMParameterSpec(128, iv))
    c.updateAAD(tag.toByteArray())
    return java.util.Base64.getEncoder().encodeToString(iv + c.doFinal(plain.toByteArray()))
}

fun gcmOpen(key: SecretKeySpec, tag: String, sealed: String): String? = runCatching {
    val all = java.util.Base64.getDecoder().decode(sealed)
    if (all.size < 12 + 16) return null
    val c = Cipher.getInstance("AES/GCM/NoPadding")
    c.init(Cipher.DECRYPT_MODE, key, GCMParameterSpec(128, all, 0, 12))
    c.updateAAD(tag.toByteArray())
    String(c.doFinal(all, 12, all.size - 12))
}.getOrNull()

fun ByteArray.toHex(): String = joinToString("") { "%02x".format(it) }
fun String.hexToBytes(): ByteArray = chunked(2).map { it.toInt(16).toByte() }.toByteArray()
