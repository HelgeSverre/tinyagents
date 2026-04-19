// Footer renderer. The TUI pattern (SPEC §TUI pattern): fixed 4-row footer
// at the bottom of the terminal, scrollback above is the terminal's own.
// Redraw recipe: save cursor → move to (rows - footerHeight, 0) → for each
// line: clear + write → restore cursor.

data class Status(
    val agent: String = "coder",
    val model: String = "claude-opus-4-7",
    val tokensUsed: Int = 0,
    val tokensBudget: Int = 1_000_000,
    val activity: String = "idle",
)

class Tui(
    private var rows: Int,
    private var cols: Int,
    var status: Status = Status(),
    var buffer: String = "",
    private val hint: String = "Esc cancel · Ctrl-D exit · / commands",
) {
    companion object {
        const val FOOTER_HEIGHT = 4
    }

    fun onResize(newRows: Int, newCols: Int) {
        rows = newRows
        cols = newCols
    }

    /** Append a line into scrollback (above the footer), then redraw footer. */
    fun emitLine(line: String) {
        // Printing a newline at the current cursor position pushes prior
        // content upward; the terminal handles scrollback for us. We do
        // *not* use an alt-buffer.
        Terminal.write(line + "\n")
        redrawFooter()
    }

    /**
     * Emit a streaming token chunk into scrollback, above the footer,
     * **without** a trailing newline and **without** redrawing the footer
     * on every chunk (that would create flicker at 50+ chunks/sec).
     *
     * Recipe mirrors `emitLine`: bare writes at the current cursor position
     * are pushed up past the footer by the terminal's own scrollback once
     * the cursor would overflow the visible region. Since step 1 we've kept
     * the footer bottom-anchored via cursor save/restore, so naked
     * `stdout.print(chunk)` lands on the correct line.
     *
     * The caller is expected to call `redrawFooter()` on stream boundaries
     * (start / cancel / stop) so status ("streaming" vs "idle") updates.
     */
    fun appendChunk(text: String) {
        Terminal.write(text)
    }

    /** Full footer redraw. Called on every state change. */
    fun redrawFooter() {
        val footerTop = rows - FOOTER_HEIGHT + 1
        val sb = StringBuilder()
        sb.append(Terminal.SAVE_CURSOR)
        sb.append(Terminal.HIDE_CURSOR)

        // Line 1 — status.
        sb.append(Terminal.moveTo(footerTop, 1))
        sb.append(Terminal.CLEAR_LINE)
        sb.append(Terminal.cyan(statusLine()))

        // Line 2 — input.
        sb.append(Terminal.moveTo(footerTop + 1, 1))
        sb.append(Terminal.CLEAR_LINE)
        sb.append(Terminal.bold("> "))
        sb.append(buffer)

        // Line 3 — hints.
        sb.append(Terminal.moveTo(footerTop + 2, 1))
        sb.append(Terminal.CLEAR_LINE)
        sb.append(Terminal.dim(hint))

        // Line 4 — blank margin.
        sb.append(Terminal.moveTo(footerTop + 3, 1))
        sb.append(Terminal.CLEAR_LINE)

        sb.append(Terminal.SHOW_CURSOR)
        sb.append(Terminal.RESTORE_CURSOR)
        Terminal.write(sb.toString())
    }

    private fun statusLine(): String {
        val tokens = formatTokens(status.tokensUsed, status.tokensBudget)
        val text = "${status.agent} · ${status.model} · $tokens · ${status.activity}"
        return truncateMiddle(text, cols.coerceAtLeast(1))
    }

    private fun formatTokens(used: Int, budget: Int): String {
        fun human(n: Int): String = when {
            n >= 1_000_000 -> "${n / 1_000_000}M"
            n >= 1_000 -> "${n / 1_000}k"
            else -> n.toString()
        }
        return "${human(used)}/${human(budget)}"
    }

    private fun truncateMiddle(s: String, width: Int): String {
        if (s.length <= width) return s
        if (width <= 1) return s.take(width)
        val half = (width - 1) / 2
        return s.substring(0, half) + "…" + s.substring(s.length - (width - half - 1))
    }
}
