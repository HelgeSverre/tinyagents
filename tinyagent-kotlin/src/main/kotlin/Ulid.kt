import java.security.SecureRandom

// Crockford base32 ULID (26 chars: 10-char timestamp + 16-char randomness).
// Kept tiny on purpose — one file, no deps. Not monotonic: two ULIDs minted
// within the same millisecond get different randomness but their sort order
// within that ms is unspecified. Good enough for session ids minted once per
// process start.
//
// Reference: https://github.com/ulid/spec
object Ulid {
    // Crockford base32 alphabet: no I, L, O, U.
    private const val ALPHABET = "0123456789ABCDEFGHJKMNPQRSTVWXYZ"
    private val rng = SecureRandom()

    fun generate(): String {
        val time = System.currentTimeMillis()
        val sb = StringBuilder(26)
        // 48 bits of timestamp → 10 base32 chars, most-significant first.
        var t = time
        val timeChars = CharArray(10)
        for (i in 9 downTo 0) {
            timeChars[i] = ALPHABET[(t and 0x1f).toInt()]
            t = t ushr 5
        }
        sb.append(timeChars)
        // 80 bits of randomness → 16 base32 chars. Drain SecureRandom one
        // byte at a time into a 5-bit shift register.
        val rand = ByteArray(10)
        rng.nextBytes(rand)
        var acc = 0L
        var bits = 0
        var emitted = 0
        for (b in rand) {
            acc = (acc shl 8) or (b.toInt() and 0xff).toLong()
            bits += 8
            while (bits >= 5 && emitted < 16) {
                bits -= 5
                val idx = ((acc ushr bits) and 0x1f).toInt()
                sb.append(ALPHABET[idx])
                emitted++
            }
        }
        // If we somehow came up short (we won't — 10 bytes = 80 bits = exactly
        // 16 × 5-bit chars), pad.
        while (emitted < 16) {
            sb.append('0'); emitted++
        }
        return sb.toString()
    }
}
