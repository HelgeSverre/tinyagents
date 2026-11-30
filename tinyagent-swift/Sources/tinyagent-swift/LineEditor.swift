// The prompt line editor (SPEC §Terminal interaction → Prompt line editor):
// bytes → `KeyAction`s (`KeyReader`), `KeyAction`s → buffer edits
// (`LineEditor.apply`), and one redrawn row with horizontal scroll.
// Only used when stdin and stdout are both terminals.

import Darwin

// MARK: - Keys

/// Everything a key (or a bracketed paste) can mean to the editor.
enum KeyAction: Equatable {
    /// Typed character or pasted text, already normalised.
    case insert([Unicode.Scalar])
    case deleteBack
    case deleteForward
    /// Ctrl-D: exit on an empty buffer, else delete at the cursor.
    case endOfInput
    case left
    case right
    case wordLeft
    case wordRight
    case home
    case end
    case killToStart
    case killToEnd
    case killWordBack
    case historyPrevious
    case historyNext
    case clearScreen
    case interrupt
    case submit
    /// Tab, unlisted control bytes and escape sequences, a lone Esc.
    case ignore
}

/// Reads stdin a byte at a time and decodes keys. Partial UTF-8 sequences
/// and escape sequences block until complete; a lone Esc times out (50 ms).
struct KeyReader {
    let terminal: Terminal

    /// The next key; nil at end of input.
    func next() -> KeyAction? {
        guard let byte = terminal.readByte() else { return nil }
        switch byte {
        case 0x01: return .home
        case 0x02: return .left
        case 0x03: return .interrupt
        case 0x04: return .endOfInput
        case 0x05: return .end
        case 0x06: return .right
        case 0x08, 0x7F: return .deleteBack
        case 0x0A, 0x0D: return .submit
        case 0x0B: return .killToEnd
        case 0x0C: return .clearScreen
        case 0x0E: return .historyNext
        case 0x10: return .historyPrevious
        case 0x15: return .killToStart
        case 0x17: return .killWordBack
        case 0x1B: return escape()
        case 0x00..<0x20: return .ignore
        default:
            guard let scalar = scalar(startingWith: byte) else { return .ignore }
            return .insert([scalar])
        }
    }

    /// Complete one UTF-8 sequence; nil for an invalid one (dropped).
    private func scalar(startingWith lead: UInt8) -> Unicode.Scalar? {
        let extra: Int
        var value: UInt32
        switch lead {
        case 0x00..<0x80: return Unicode.Scalar(lead)
        case 0xC2..<0xE0: (extra, value) = (1, UInt32(lead & 0x1F))
        case 0xE0..<0xF0: (extra, value) = (2, UInt32(lead & 0x0F))
        case 0xF0..<0xF5: (extra, value) = (3, UInt32(lead & 0x07))
        default: return nil
        }
        for _ in 0..<extra {
            guard let b = terminal.readByte(), b & 0xC0 == 0x80 else { return nil }
            value = value << 6 | UInt32(b & 0x3F)
        }
        return Unicode.Scalar(value)
    }

    private func escape() -> KeyAction {
        guard let b = terminal.readByte(within: 50) else { return .ignore }
        switch b {
        case UInt8(ascii: "["): return csi()
        case UInt8(ascii: "O"):
            switch terminal.readByte() {
            case UInt8(ascii: "A"): return .historyPrevious
            case UInt8(ascii: "B"): return .historyNext
            case UInt8(ascii: "C"): return .right
            case UInt8(ascii: "D"): return .left
            case UInt8(ascii: "H"): return .home
            case UInt8(ascii: "F"): return .end
            default: return .ignore
            }
        case UInt8(ascii: "b"): return .wordLeft
        case UInt8(ascii: "f"): return .wordRight
        default: return .ignore
        }
    }

    /// `ESC [` parameters… final byte (0x40–0x7E), consumed whole.
    private func csi() -> KeyAction {
        var params = ""
        while let b = terminal.readByte() {
            if (0x40...0x7E).contains(b) {
                switch (params, Character(Unicode.Scalar(b))) {
                case ("", "A"): return .historyPrevious
                case ("", "B"): return .historyNext
                case ("", "C"): return .right
                case ("", "D"): return .left
                case ("", "H"): return .home
                case ("", "F"): return .end
                case ("1;5", "C"): return .wordRight
                case ("1;5", "D"): return .wordLeft
                case ("3", "~"): return .deleteForward
                case ("1", "~"), ("7", "~"): return .home
                case ("4", "~"), ("8", "~"): return .end
                case ("200", "~"): return paste()
                default: return .ignore
                }
            }
            params.append(Character(Unicode.Scalar(b)))
        }
        return .ignore
    }

    /// Bracketed paste up to `ESC[201~`: CR, LF and Tab become a space each,
    /// other control characters are dropped.
    private func paste() -> KeyAction {
        let terminator: [UInt8] = Array("\u{1B}[201~".utf8)
        var bytes: [UInt8] = []
        while let b = terminal.readByte() {
            bytes.append(b)
            if bytes.count >= terminator.count, Array(bytes.suffix(terminator.count)) == terminator {
                bytes.removeLast(terminator.count)
                break
            }
        }
        let text = String(decoding: bytes, as: UTF8.self)
        let scalars: [Unicode.Scalar] = text.unicodeScalars.compactMap { s in
            switch s.value {
            case 0x09, 0x0A, 0x0D: " "
            case 0x00..<0x20, 0x7F: nil
            default: s
            }
        }
        return .insert(scalars)
    }
}

// MARK: - Display width

extension Unicode.Scalar {
    /// Terminal columns: the spec's fixed table, not the system's wcwidth.
    var displayWidth: Int {
        switch value {
        case 0x0300...0x036F, 0x200B...0x200F, 0xFE00...0xFE0F:
            0
        case 0x1100...0x115F, 0x2E80...0x303E, 0x3041...0x33FF, 0x3400...0x4DBF, 0x4E00...0x9FFF,
             0xA000...0xA4CF, 0xAC00...0xD7A3, 0xF900...0xFAFF, 0xFE30...0xFE4F, 0xFF00...0xFF60,
             0xFFE0...0xFFE6, 0x1F300...0x1F64F, 0x1F900...0x1F9FF, 0x20000...0x3FFFD:
            2
        default:
            1
        }
    }
}

private func width(_ s: ArraySlice<Unicode.Scalar>) -> Int { s.reduce(0) { $0 + $1.displayWidth } }

// MARK: - Editor

struct LineEditor {
    enum Outcome {
        case line(String)
        /// Ctrl-D on an empty line, or stdin closed.
        case endOfInput
    }

    private static let promptWidth = 2

    let style: Style
    private(set) var buffer: [Unicode.Scalar] = []
    private(set) var cursor = 0
    private var history: [String] = []
    /// `history.count` = the live buffer.
    private var historyIndex = 0
    private var draft: [Unicode.Scalar] = []

    init(style: Style) { self.style = style }

    private var prompt: String { style.bold("> ") }
    private var text: String { String(String.UnicodeScalarView(buffer)) }

    /// Edit one line in raw mode. On return the terminal is in turn mode
    /// (cooked, no `ECHOCTL`), whatever the outcome; exit paths restore the
    /// saved settings exactly. `statusLine` is reprinted on Ctrl-L.
    mutating func read(statusLine: () -> String) -> Outcome {
        let terminal = Terminal.shared
        let keys = KeyReader(terminal: terminal)
        buffer = []
        cursor = 0
        historyIndex = history.count
        terminal.enterRaw()
        defer { terminal.enterTurn() }
        redraw()

        while true {
            let action = keys.next() ?? .endOfInput
            switch action {
            case .endOfInput where buffer.isEmpty:
                emit("\n")
                return .endOfInput
            case .submit:
                emit("\r" + prompt + text + "\u{1B}[0K\r\n")
                let line = text.trimmingSpaces
                if !line.isEmpty, history.last != line { history.append(line) }
                return .line(line)
            case .interrupt:
                emit("\r" + prompt + text + "\u{1B}[0K^C\r\n")
                buffer = []
                cursor = 0
                historyIndex = history.count
            case .clearScreen:
                emit("\u{1B}[H\u{1B}[2J" + statusLine() + "\n")
            default:
                apply(action)
            }
            redraw()
        }
    }

    /// Buffer, cursor and history effects of one key.
    mutating func apply(_ action: KeyAction) {
        switch action {
        case .insert(let scalars):
            buffer.insert(contentsOf: scalars, at: cursor)
            cursor += scalars.count
        case .deleteBack:
            guard cursor > 0 else { return }
            cursor -= 1
            buffer.remove(at: cursor)
        case .deleteForward, .endOfInput:
            if cursor < buffer.count { buffer.remove(at: cursor) }
        case .left: cursor = max(0, cursor - 1)
        case .right: cursor = min(buffer.count, cursor + 1)
        case .wordLeft: cursor = previousWordStart()
        case .wordRight:
            while cursor < buffer.count, buffer[cursor] == " " { cursor += 1 }
            while cursor < buffer.count, buffer[cursor] != " " { cursor += 1 }
        case .home: cursor = 0
        case .end: cursor = buffer.count
        case .killToStart:
            buffer.removeSubrange(0..<cursor)
            cursor = 0
        case .killToEnd: buffer.removeSubrange(cursor...)
        case .killWordBack:
            let start = previousWordStart()
            buffer.removeSubrange(start..<cursor)
            cursor = start
        case .historyPrevious:
            guard historyIndex > 0 else { return }
            if historyIndex == history.count { draft = buffer }
            historyIndex -= 1
            buffer = Array(history[historyIndex].unicodeScalars)
            cursor = buffer.count
        case .historyNext:
            guard historyIndex < history.count else { return }
            historyIndex += 1
            buffer = historyIndex == history.count ? draft : Array(history[historyIndex].unicodeScalars)
            cursor = buffer.count
        case .clearScreen, .interrupt, .submit, .ignore:
            break
        }
    }

    /// Back over spaces, then over non-spaces.
    private func previousWordStart() -> Int {
        var i = cursor
        while i > 0, buffer[i - 1] == " " { i -= 1 }
        while i > 0, buffer[i - 1] != " " { i -= 1 }
        return i
    }

    /// `\r`, prompt, the visible slice, erase to end of line, cursor.
    private func redraw() {
        let cols = Terminal.columns()
        let p = Self.promptWidth
        var start = 0
        while start < cursor, p + width(buffer[start..<cursor]) >= cols { start += 1 }
        var end = buffer.count
        while end > start, p + width(buffer[start..<end]) > cols { end -= 1 }
        let column = p + width(buffer[start..<cursor])
        let visible = String(String.UnicodeScalarView(buffer[start..<end]))
        emit("\r" + prompt + visible + "\u{1B}[0K\r\u{1B}[\(column)C")
    }
}

extension String {
    /// Leading and trailing U+0020 removed (the editor's submit trim).
    var trimmingSpaces: String {
        let scalars = unicodeScalars
        guard let first = scalars.firstIndex(where: { $0 != " " }),
              let last = scalars.lastIndex(where: { $0 != " " }) else { return "" }
        return String(scalars[first...last])
    }
}
