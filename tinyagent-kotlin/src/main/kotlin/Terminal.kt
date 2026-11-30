import sun.misc.Signal
import java.io.File
import java.util.concurrent.TimeUnit

// SPEC §Terminal interaction → Prompt line editor → Terminal mode. The JVM has
// no termios API, so the terminal is driven through `stty` on /dev/tty: one
// short-lived child per mode switch, none per keystroke. Three modes: the
// saved original, raw (editing, and commands, which may stay raw), and turn
// (the saved settings with ECHOCTL cleared, so Ctrl-C cancels without a `^C`
// echo). Every exit path puts back the saved `stty -g` string exactly (a JVM
// shutdown hook covers Ctrl-D, /exit, fatal errors, SIGTERM and SIGHUP).

object Terminal {
    /** Bit 0: stdin is a TTY, bit 1: stdout is a TTY. The JVM can only ask `isatty` through a child that inherits both fds. */
    private val ttyBits: Int by lazy {
        runCatching {
            ProcessBuilder("sh", "-c", "r=0; [ -t 0 ] && r=1; [ -t 1 ] && r=\$((r + 2)); exit \$r")
                .redirectInput(ProcessBuilder.Redirect.INHERIT)
                .redirectOutput(ProcessBuilder.Redirect.INHERIT)
                .redirectError(ProcessBuilder.Redirect.DISCARD)
                .start()
                .waitFor()
        }.getOrDefault(0)
    }

    val stdinIsTty: Boolean get() = ttyBits and 1 != 0
    val stdoutIsTty: Boolean get() = ttyBits and 2 != 0

    private const val PASTE_ON = "\u001b[?2004h"
    private const val PASTE_OFF = "\u001b[?2004l"

    private enum class Mode { ORIGINAL, RAW, TURN }

    private var saved: String? = null
    private var mode = Mode.ORIGINAL
    private var hookInstalled = false

    /** Raw mode for the editor: clear ICANON ECHO ISIG IEXTEN IXON ICRNL BRKINT, keep OPOST, VMIN=1 VTIME=0; bracketed paste on. */
    @Synchronized
    fun enterRaw() {
        if (mode == Mode.RAW) return
        if (saved == null) saved = stty("-g")?.trim()?.takeIf { it.isNotEmpty() } ?: return
        if (!hookInstalled) {
            Runtime.getRuntime().addShutdownHook(Thread(::restore, "restore-terminal"))
            hookInstalled = true
        }
        stty("raw", "-echo", "-isig", "-iexten", "-ixon", "-icrnl", "-brkint", "opost", "min", "1", "time", "0")
        mode = Mode.RAW
        stdout.print(PASTE_ON)
        stdout.flush()
    }

    /** Before a turn: the saved settings with ECHOCTL cleared (cooked, ISIG on), bracketed paste off. */
    @Synchronized
    fun enterTurn() {
        if (mode != Mode.RAW) return
        pasteOff()
        saved?.let { stty(it, "-echoctl") }
        mode = Mode.TURN
    }

    /** Exit paths: the saved settings exactly, bracketed paste off. Idempotent; safe from the shutdown hook. */
    @Synchronized
    fun restore() {
        if (mode == Mode.ORIGINAL) return
        if (mode == Mode.RAW) pasteOff()
        saved?.let { stty(it) }
        mode = Mode.ORIGINAL
    }

    private fun pasteOff() {
        stdout.print(PASTE_OFF)
        stdout.flush()
    }

    // Width is re-read when the editor starts a line and after every SIGWINCH,
    // which is what "re-read on every redraw" observes without a child per key.
    @Volatile private var cachedCols = 0

    init {
        runCatching { Signal.handle(Signal("WINCH")) { cachedCols = 0 } }
    }

    fun refreshColumns() {
        cachedCols = 0
    }

    /** Terminal width, `80` if unknown. */
    fun columns(): Int {
        if (cachedCols <= 0) {
            cachedCols = stty("size")?.trim()?.split(' ')?.getOrNull(1)?.toIntOrNull()?.takeIf { it > 0 } ?: 80
        }
        return cachedCols
    }

    /** `stty <args> < /dev/tty`; stdout, or null on failure. */
    private fun stty(vararg args: String): String? = runCatching {
        val p = ProcessBuilder(listOf("stty") + args)
            .redirectInput(File("/dev/tty"))
            .redirectError(ProcessBuilder.Redirect.DISCARD)
            .start()
        val out = p.inputStream.readBytes().decodeToString()
        if (!p.waitFor(5, TimeUnit.SECONDS)) p.destroyForcibly()
        out.takeIf { p.exitValue() == 0 }
    }.getOrNull()
}

/** SPEC §Display width: wide East Asian / emoji ranges are 2 columns, combining marks and zero-width spaces 0. */
fun displayWidth(cp: Int): Int = when (cp) {
    in 0x0300..0x036F, in 0x200B..0x200F, in 0xFE00..0xFE0F -> 0
    in 0x1100..0x115F, in 0x2E80..0x303E, in 0x3041..0x33FF, in 0x3400..0x4DBF,
    in 0x4E00..0x9FFF, in 0xA000..0xA4CF, in 0xAC00..0xD7A3, in 0xF900..0xFAFF,
    in 0xFE30..0xFE4F, in 0xFF00..0xFF60, in 0xFFE0..0xFFE6, in 0x1F300..0x1F64F,
    in 0x1F900..0x1F9FF, in 0x20000..0x3FFFD -> 2
    else -> 1
}
