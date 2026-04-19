import java.io.IOException

// Raw-mode + ANSI helpers. Kotlin on the JVM has no termios, so we shell out
// to `stty` — zero extra deps and battle-tested in every old-school CLI.
// jline 3 is the alternative; we'll revisit if we need Windows support.
object Terminal {
    private const val ESC = "\u001B"

    // ANSI escape sequences used in step 1.
    const val SAVE_CURSOR: String = "${ESC}7"
    const val RESTORE_CURSOR: String = "${ESC}8"
    const val HIDE_CURSOR: String = "$ESC[?25l"
    const val SHOW_CURSOR: String = "$ESC[?25h"
    const val CLEAR_LINE: String = "$ESC[2K"

    fun moveTo(row: Int, col: Int): String = "$ESC[${row};${col}H"

    fun dim(s: String): String = "$ESC[2m$s$ESC[0m"
    fun bold(s: String): String = "$ESC[1m$s$ESC[0m"
    fun cyan(s: String): String = "$ESC[36m$s$ESC[0m"

    // Cached so the shutdown hook can always fire, even if main's finally path
    // already ran. Idempotent.
    @Volatile private var rawModeActive: Boolean = false

    /**
     * Put the controlling tty into raw-ish mode. We disable canonical input
     * (-icanon) so reads deliver one byte at a time and disable local echo
     * (-echo) so our renderer owns all visible output.
     *
     * stty needs a controlling tty; `-F /dev/tty` is the GNU flag, macOS stty
     * uses `-f /dev/tty`. We try GNU first, then fall back.
     */
    fun enterRawMode() {
        if (rawModeActive) return
        val ok = runStty(listOf("-F", "/dev/tty", "-icanon", "-echo", "min", "1", "time", "0")) ||
                 runStty(listOf("-f", "/dev/tty", "-icanon", "-echo", "min", "1", "time", "0")) ||
                 runStty(listOf("-icanon", "-echo", "min", "1", "time", "0"))
        if (ok) rawModeActive = true
    }

    /**
     * Restore cooked mode + echo + visible cursor. Safe to call multiple times.
     */
    fun restore() {
        if (rawModeActive) {
            runStty(listOf("-F", "/dev/tty", "sane")) ||
                runStty(listOf("-f", "/dev/tty", "sane")) ||
                runStty(listOf("sane"))
            rawModeActive = false
        }
        // Always make sure the cursor is visible and we end on a fresh line.
        System.out.print(SHOW_CURSOR)
        System.out.flush()
    }

    private fun runStty(args: List<String>): Boolean = try {
        val pb = ProcessBuilder(listOf("stty") + args)
            .redirectInput(ProcessBuilder.Redirect.INHERIT)
            .redirectOutput(ProcessBuilder.Redirect.DISCARD)
            .redirectError(ProcessBuilder.Redirect.DISCARD)
        val p = pb.start()
        p.waitFor() == 0
    } catch (_: IOException) {
        false
    } catch (_: InterruptedException) {
        Thread.currentThread().interrupt()
        false
    }

    /**
     * Query terminal size via `stty size` (prints "rows cols"). Returns
     * (80, 24) fallback if the call fails (e.g. no tty attached — CI/pipes).
     */
    fun size(): Pair<Int, Int> {
        return try {
            val p = ProcessBuilder("stty", "size")
                .redirectInput(ProcessBuilder.Redirect.INHERIT)
                .redirectErrorStream(true)
                .start()
            val output = p.inputStream.bufferedReader().readText().trim()
            p.waitFor()
            val parts = output.split(" ")
            if (parts.size == 2) {
                val rows = parts[0].toIntOrNull() ?: 24
                val cols = parts[1].toIntOrNull() ?: 80
                rows to cols
            } else {
                24 to 80
            }
        } catch (_: IOException) {
            24 to 80
        } catch (_: InterruptedException) {
            Thread.currentThread().interrupt()
            24 to 80
        }
    }

    fun write(s: String) {
        System.out.print(s)
        System.out.flush()
    }
}
