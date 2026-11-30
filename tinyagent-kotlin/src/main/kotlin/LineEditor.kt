import java.io.ByteArrayOutputStream
import java.io.FileDescriptor
import java.io.FileInputStream
import java.io.InputStream

// SPEC §Prompt line editor. Bytes from stdin become `KeyAction`s (KeyReader),
// and `LineEditor` folds them into one line, redrawing a single terminal row
// after every key with the spec's horizontal-scroll algorithm.

/** One decoded key. Everything the key table does not list is `Ignore`. */
sealed interface KeyAction {
    data class Insert(val cp: Int) : KeyAction
    data class Paste(val cps: List<Int>) : KeyAction
    data object Backspace : KeyAction
    data object Delete : KeyAction
    data object CtrlD : KeyAction
    data object Left : KeyAction
    data object Right : KeyAction
    data object WordLeft : KeyAction
    data object WordRight : KeyAction
    data object Home : KeyAction
    data object End : KeyAction
    data object KillToStart : KeyAction
    data object KillToEnd : KeyAction
    data object KillWordBack : KeyAction
    data object HistoryPrev : KeyAction
    data object HistoryNext : KeyAction
    data object ClearScreen : KeyAction
    data object Interrupt : KeyAction
    data object Submit : KeyAction
    data object Ignore : KeyAction
    data object Eof : KeyAction
}

/** Reads raw bytes from stdin and decodes them (UTF-8, CSI/SS3 escapes, bracketed paste) into `KeyAction`s. */
class KeyReader(private val input: InputStream = FileInputStream(FileDescriptor.`in`)) {
    private val buf = ByteArray(4096)
    private var off = 0
    private var len = 0

    private companion object {
        const val EOF = -1
        const val TIMEOUT = -2
        const val LONE_ESC_MS = 50L
    }

    /** Next byte, `EOF`, or `TIMEOUT` when `timeoutMs` passes with nothing to read. */
    private fun byte(timeoutMs: Long? = null): Int {
        if (off < len) return buf[off++].toInt() and 0xFF
        if (timeoutMs != null) {
            val deadline = System.nanoTime() + timeoutMs * 1_000_000
            while (runCatching { input.available() }.getOrDefault(0) == 0) {
                if (System.nanoTime() >= deadline) return TIMEOUT
                Thread.sleep(2)
            }
        }
        len = input.read(buf)
        off = 0
        if (len <= 0) {
            len = 0
            return EOF
        }
        return buf[off++].toInt() and 0xFF
    }

    private fun unread() {
        off--
    }

    fun next(): KeyAction {
        val b = byte()
        return when {
            b == EOF -> KeyAction.Eof
            b == 0x1B -> escape()
            b == 0x7F || b == 0x08 -> KeyAction.Backspace
            b == 0x0D || b == 0x0A -> KeyAction.Submit
            b < 0x20 -> control(b)
            b < 0x80 -> KeyAction.Insert(b)
            else -> utf8(b)?.let(KeyAction::Insert) ?: KeyAction.Ignore
        }
    }

    private fun control(b: Int): KeyAction = when (b) {
        0x01 -> KeyAction.Home
        0x02 -> KeyAction.Left
        0x03 -> KeyAction.Interrupt
        0x04 -> KeyAction.CtrlD
        0x05 -> KeyAction.End
        0x06 -> KeyAction.Right
        0x0B -> KeyAction.KillToEnd
        0x0C -> KeyAction.ClearScreen
        0x0E -> KeyAction.HistoryNext
        0x10 -> KeyAction.HistoryPrev
        0x15 -> KeyAction.KillToStart
        0x17 -> KeyAction.KillWordBack
        else -> KeyAction.Ignore   // Tab and every unlisted control byte
    }

    /** The rest of a multi-byte sequence after `lead`; blocks until it is complete. Null when invalid. */
    private fun utf8(lead: Int): Int? {
        val (extra, init) = when (lead) {
            in 0xC2..0xDF -> 1 to (lead and 0x1F)
            in 0xE0..0xEF -> 2 to (lead and 0x0F)
            in 0xF0..0xF4 -> 3 to (lead and 0x07)
            else -> return null
        }
        var cp = init
        repeat(extra) {
            val c = byte()
            if (c == EOF) return null
            if (c !in 0x80..0xBF) {
                unread()
                return null
            }
            cp = (cp shl 6) or (c and 0x3F)
        }
        return cp
    }

    private fun escape(): KeyAction = when (val b = byte(LONE_ESC_MS)) {
        TIMEOUT -> KeyAction.Ignore
        EOF -> KeyAction.Eof
        '['.code -> csi()
        'O'.code -> when (byte()) {
            'A'.code -> KeyAction.HistoryPrev
            'B'.code -> KeyAction.HistoryNext
            'C'.code -> KeyAction.Right
            'D'.code -> KeyAction.Left
            'H'.code -> KeyAction.Home
            'F'.code -> KeyAction.End
            else -> KeyAction.Ignore
        }
        'b'.code -> KeyAction.WordLeft
        'f'.code -> KeyAction.WordRight
        0x1B -> KeyAction.Ignore.also { unread() }
        else -> KeyAction.Ignore.also { if (b >= 0x80) unread() }
    }

    /** `ESC [` parameters, intermediates, final byte — consumed whole, then matched. */
    private fun csi(): KeyAction {
        val seq = StringBuilder()
        while (true) {
            val b = byte()
            when (b) {
                EOF -> return KeyAction.Eof
                in 0x20..0x3F -> seq.append(b.toChar())
                in 0x40..0x7E -> {
                    seq.append(b.toChar())
                    break
                }
                else -> {
                    unread()
                    return KeyAction.Ignore
                }
            }
        }
        return when (seq.toString()) {
            "A" -> KeyAction.HistoryPrev
            "B" -> KeyAction.HistoryNext
            "C" -> KeyAction.Right
            "D" -> KeyAction.Left
            "1;5C" -> KeyAction.WordRight
            "1;5D" -> KeyAction.WordLeft
            "H", "1~", "7~" -> KeyAction.Home
            "F", "4~", "8~" -> KeyAction.End
            "3~" -> KeyAction.Delete
            "200~" -> paste()
            else -> KeyAction.Ignore
        }
    }

    /** Bytes up to `ESC[201~`; CR, LF and Tab become one space each, other controls are dropped. */
    private fun paste(): KeyAction {
        val end = "\u001b[201~".toByteArray()
        val bytes = ByteArrayOutputStream()
        var matched = 0
        while (matched < end.size) {
            val b = byte()
            if (b == EOF) break
            bytes.write(b)
            matched = if (b == end[matched].toInt()) matched + 1 else if (b == end[0].toInt()) 1 else 0
        }
        val body = bytes.toByteArray().let { if (matched == end.size) it.copyOf(it.size - end.size) else it }
        val cps = String(body, Charsets.UTF_8).codePoints().toArray().toList().mapNotNull { cp ->
            when {
                cp == '\r'.code || cp == '\n'.code || cp == '\t'.code -> ' '.code
                cp < 0x20 || cp == 0x7F -> null
                else -> cp
            }
        }
        return KeyAction.Paste(cps)
    }
}

/**
 * The one-line editor. `readLine` owns the terminal row while the user types
 * and returns the submitted text (untrimmed), or null for Ctrl-D on an empty
 * line. It enters raw mode and leaves the terminal raw on submit (commands and
 * empty lines may stay raw; the REPL calls `Terminal.enterTurn()` before a
 * turn). Ctrl-D and any exception restore the saved settings.
 */
class LineEditor(
    private val color: Boolean,
    private val statusLine: () -> String,
    private val keys: KeyReader = KeyReader(),
) {
    private val history = mutableListOf<String>()
    private var buffer = mutableListOf<Int>()
    private var pos = 0
    private var historyIndex = 0
    private var draft: List<Int>? = null

    private val prompt = if (color) "\u001b[1m> \u001b[0m" else "> "

    fun readLine(): String? {
        Terminal.refreshColumns()
        Terminal.enterRaw()
        var submitted = false
        try {
            reset()
            redraw()
            while (true) {
                when (val key = keys.next()) {
                    is KeyAction.Insert -> insert(listOf(key.cp))
                    is KeyAction.Paste -> insert(key.cps)
                    KeyAction.Backspace -> if (pos > 0) buffer.removeAt(--pos)
                    KeyAction.Delete -> if (pos < buffer.size) buffer.removeAt(pos)
                    KeyAction.CtrlD -> if (buffer.isEmpty()) return null.also { write("\r\n") } else if (pos < buffer.size) buffer.removeAt(pos)
                    KeyAction.Eof -> return null.also { write("\r\n") }
                    KeyAction.Left -> if (pos > 0) pos--
                    KeyAction.Right -> if (pos < buffer.size) pos++
                    KeyAction.WordLeft -> pos = wordStartBefore(pos)
                    KeyAction.WordRight -> {
                        while (pos < buffer.size && buffer[pos] == SPACE) pos++
                        while (pos < buffer.size && buffer[pos] != SPACE) pos++
                    }
                    KeyAction.Home -> pos = 0
                    KeyAction.End -> pos = buffer.size
                    KeyAction.KillToStart -> {
                        buffer.subList(0, pos).clear()
                        pos = 0
                    }
                    KeyAction.KillToEnd -> buffer.subList(pos, buffer.size).clear()
                    KeyAction.KillWordBack -> {
                        val from = wordStartBefore(pos)
                        buffer.subList(from, pos).clear()
                        pos = from
                    }
                    KeyAction.HistoryPrev -> recall(historyIndex - 1)
                    KeyAction.HistoryNext -> recall(historyIndex + 1)
                    KeyAction.ClearScreen -> write("\u001b[H\u001b[2J" + statusLine() + "\r\n")
                    KeyAction.Interrupt -> {
                        drawFull()
                        write("^C\r\n")
                        reset()
                    }
                    KeyAction.Submit -> {
                        drawFull()
                        write("\r\n")
                        val line = text()
                        if (line.isNotBlank() && history.lastOrNull() != line) history += line
                        submitted = true
                        return line
                    }
                    KeyAction.Ignore -> continue
                }
                redraw()
            }
        } finally {
            if (!submitted) Terminal.restore()
        }
    }

    private fun reset() {
        buffer = mutableListOf()
        pos = 0
        historyIndex = history.size
        draft = null
    }

    private fun text() = buildString { buffer.forEach { appendCodePoint(it) } }

    private fun insert(cps: List<Int>) {
        buffer.addAll(pos, cps)
        pos += cps.size
    }

    /** Start of the word before `from`: first any spaces, then non-spaces. */
    private fun wordStartBefore(from: Int): Int {
        var i = from
        while (i > 0 && buffer[i - 1] == SPACE) i--
        while (i > 0 && buffer[i - 1] != SPACE) i--
        return i
    }

    /** Move to history entry `index`; `history.size` is the live line (the draft). Recalled entries are copies. */
    private fun recall(index: Int) {
        if (index < 0 || index > history.size || index == historyIndex) return
        if (historyIndex == history.size) draft = buffer.toList()
        historyIndex = index
        val source = if (index == history.size) draft.orEmpty() else history[index].codePoints().toArray().toList()
        buffer = source.toMutableList()
        pos = buffer.size
    }

    private fun width(from: Int, to: Int): Int {
        var w = 0
        for (i in from until to) w += displayWidth(buffer[i])
        return w
    }

    /** SPEC §Horizontal scroll: draw the slice around the cursor, never wrapping. */
    private fun redraw() {
        val cols = Terminal.columns()
        var start = 0
        while (start < pos && P + width(start, pos) >= cols) start++
        var end = buffer.size
        while (end > pos && P + width(start, end) > cols) end--
        val slice = buildString { for (i in start until end) appendCodePoint(buffer[i]) }
        val col = P + width(start, pos)
        write("\r$prompt$slice\u001b[0K\r\u001b[${col}C")
    }

    /** Submit / Ctrl-C: the whole buffer, unscrolled (it may wrap). */
    private fun drawFull() = write("\r$prompt${text()}\u001b[0K")

    private fun write(s: String) {
        stdout.print(s)
        stdout.flush()
    }

    private companion object {
        const val P = 2
        const val SPACE = ' '.code
    }
}
