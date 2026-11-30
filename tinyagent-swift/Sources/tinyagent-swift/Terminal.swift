// The terminal under the prompt line editor: raw mode while editing (and
// only then), the window width, single-byte reads with a timeout, and the
// SIGTERM/SIGHUP path that puts the saved termios back before dying.
//
// SPEC §Terminal interaction → Prompt line editor → Terminal mode.

import Darwin
import Foundation

final class Terminal: @unchecked Sendable {
    static let shared = Terminal()

    private let lock = NSLock()
    private var saved: termios?
    /// Which settings are on the terminal now.
    private enum Mode { case saved, editing, turn }
    private var mode = Mode.saved
    private var signalSources: [DispatchSourceSignal] = []

    private static let pasteOn = "\u{1B}[?2004h"
    private static let pasteOff = "\u{1B}[?2004l"

    /// Both stdin and stdout are terminals: the editor is in charge.
    static var isInteractive: Bool { isatty(STDIN_FILENO) == 1 && isatty(STDOUT_FILENO) == 1 }

    /// Terminal width via `TIOCGWINSZ`, re-read on every call; 80 if unknown.
    static func columns() -> Int {
        var size = winsize()
        guard ioctl(STDOUT_FILENO, TIOCGWINSZ, &size) == 0, size.ws_col > 0 else { return 80 }
        return Int(size.ws_col)
    }

    /// Save the current settings and install the restorers: `atexit` (Ctrl-D,
    /// `/exit`, fatal errors all leave through `exit`) and SIGTERM/SIGHUP.
    /// Call once, before the first `enterRaw()`.
    func prepare() {
        lock.withLock {
            var t = termios()
            if tcgetattr(STDIN_FILENO, &t) == 0 { saved = t }
        }
        atexit { Terminal.shared.restore() }
        for sig in [SIGTERM, SIGHUP] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .global())
            source.setEventHandler { [self] in
                restore()
                // Die by the signal itself, so the parent sees the real cause.
                signal(sig, SIG_DFL)
                kill(getpid(), sig)
            }
            source.resume()
            signalSources.append(source)
        }
    }

    /// Raw mode + bracketed paste, for the duration of one edited line.
    func enterRaw() {
        lock.withLock {
            guard var t = saved, mode != .editing else { return }
            t.c_lflag &= ~tcflag_t(ICANON | ECHO | ISIG | IEXTEN)
            t.c_iflag &= ~tcflag_t(IXON | ICRNL | BRKINT)
            t.c_oflag |= tcflag_t(OPOST)
            withUnsafeMutableBytes(of: &t.c_cc) { cc in
                cc[Int(VMIN)] = 1
                cc[Int(VTIME)] = 0
            }
            tcsetattr(STDIN_FILENO, TCSANOW, &t)
            mode = .editing
            emit(Self.pasteOn)
        }
    }

    /// Cooked mode for a turn: the saved settings with `ECHOCTL` cleared, so
    /// SIGINT still cancels but the kernel doesn't echo `^C` into the
    /// transcript. Bracketed paste off.
    func enterTurn() {
        lock.withLock {
            guard var t = saved, mode != .turn else { return }
            if mode == .editing { writeRaw(Self.pasteOff) }
            t.c_lflag &= ~tcflag_t(ECHOCTL)
            tcsetattr(STDIN_FILENO, TCSANOW, &t)
            mode = .turn
        }
    }

    /// The saved settings exactly, bracketed paste off: every exit path.
    /// Safe to call from any thread and any number of times.
    func restore() {
        lock.withLock {
            guard mode != .saved, var t = saved else { return }
            if mode == .editing { writeRaw(Self.pasteOff) }
            tcsetattr(STDIN_FILENO, TCSANOW, &t)
            mode = .saved
        }
    }

    /// `write(2)`, not stdio: `restore` also runs on the signal queue, where
    /// the stdio lock may be held by an interrupted `fputs`.
    private func writeRaw(_ s: String) {
        _ = s.withCString { write(STDOUT_FILENO, $0, strlen($0)) }
    }

    /// One byte from stdin; nil at end of input or on error.
    func readByte() -> UInt8? {
        var byte: UInt8 = 0
        while true {
            let n = read(STDIN_FILENO, &byte, 1)
            if n == 1 { return byte }
            if n < 0 && errno == EINTR { continue }
            return nil
        }
    }

    /// One byte if it arrives within `milliseconds`, else nil.
    func readByte(within milliseconds: Int32) -> UInt8? {
        var fd = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
        while true {
            let n = poll(&fd, 1, milliseconds)
            if n > 0 { return readByte() }
            if n < 0 && errno == EINTR { continue }
            return nil
        }
    }
}
