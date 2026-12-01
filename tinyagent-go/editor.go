package main

import (
	"errors"
	"fmt"
	"io"
	"os"
	"strings"
	"syscall"
	"time"
	"unicode/utf8"
	"unsafe"
)

func IsTTY(fd uintptr) bool {
	var t syscall.Termios
	_, _, errno := syscall.Syscall(syscall.SYS_IOCTL, fd, syscall.TIOCGETA, uintptr(unsafe.Pointer(&t)))
	return errno == 0
}

type winsize struct {
	Row    uint16
	Col    uint16
	Xpixel uint16
	Ypixel uint16
}

func TermCols() int {
	var ws winsize
	_, _, errno := syscall.Syscall(syscall.SYS_IOCTL, uintptr(syscall.Stdout), syscall.TIOCGWINSZ, uintptr(unsafe.Pointer(&ws)))
	if errno == 0 && ws.Col > 0 {
		return int(ws.Col)
	}
	_, _, errno = syscall.Syscall(syscall.SYS_IOCTL, uintptr(syscall.Stdin), syscall.TIOCGWINSZ, uintptr(unsafe.Pointer(&ws)))
	if errno == 0 && ws.Col > 0 {
		return int(ws.Col)
	}
	return 80
}

type TermState struct {
	fd    uintptr
	orig  syscall.Termios
	saved bool
	isRaw bool
}

func NewTermState() (*TermState, error) {
	ts := &TermState{fd: uintptr(syscall.Stdin)}
	_, _, errno := syscall.Syscall(syscall.SYS_IOCTL, ts.fd, syscall.TIOCGETA, uintptr(unsafe.Pointer(&ts.orig)))
	if errno != 0 {
		return nil, errno
	}
	ts.saved = true
	return ts, nil
}

func (ts *TermState) EnterRaw() error {
	if !ts.saved {
		return nil
	}
	raw := ts.orig
	raw.Iflag &^= syscall.IXON | syscall.ICRNL | syscall.BRKINT
	raw.Oflag |= syscall.OPOST
	raw.Lflag &^= syscall.ICANON | syscall.ECHO | syscall.ISIG | syscall.IEXTEN
	raw.Cc[syscall.VMIN] = 1
	raw.Cc[syscall.VTIME] = 0
	_, _, errno := syscall.Syscall(syscall.SYS_IOCTL, ts.fd, syscall.TIOCSETA, uintptr(unsafe.Pointer(&raw)))
	if errno != 0 {
		return errno
	}
	if !ts.isRaw {
		_, _ = os.Stdout.WriteString("\x1b[?2004h")
		ts.isRaw = true
	}
	return nil
}

func (ts *TermState) EnterCookedNoEchoCtl() error {
	if !ts.saved {
		return nil
	}
	if ts.isRaw {
		_, _ = os.Stdout.WriteString("\x1b[?2004l")
		ts.isRaw = false
	}
	cooked := ts.orig
	cooked.Lflag &^= syscall.ECHOCTL
	_, _, errno := syscall.Syscall(syscall.SYS_IOCTL, ts.fd, syscall.TIOCSETA, uintptr(unsafe.Pointer(&cooked)))
	if errno != 0 {
		return errno
	}
	return nil
}

func (ts *TermState) Restore() {
	if !ts.saved {
		return
	}
	if ts.isRaw {
		_, _ = os.Stdout.WriteString("\x1b[?2004l")
		ts.isRaw = false
	}
	_, _, _ = syscall.Syscall(syscall.SYS_IOCTL, ts.fd, syscall.TIOCSETA, uintptr(unsafe.Pointer(&ts.orig)))
}

func runeWidth(r rune) int {
	switch {
	case (r >= 0x0300 && r <= 0x036F) ||
		(r >= 0x200B && r <= 0x200F) ||
		(r >= 0xFE00 && r <= 0xFE0F):
		return 0
	case (r >= 0x1100 && r <= 0x115F) ||
		(r >= 0x2E80 && r <= 0x303E) ||
		(r >= 0x3041 && r <= 0x33FF) ||
		(r >= 0x3400 && r <= 0x4DBF) ||
		(r >= 0x4E00 && r <= 0x9FFF) ||
		(r >= 0xA000 && r <= 0xA4CF) ||
		(r >= 0xAC00 && r <= 0xD7A3) ||
		(r >= 0xF900 && r <= 0xFAFF) ||
		(r >= 0xFE30 && r <= 0xFE4F) ||
		(r >= 0xFF00 && r <= 0xFF60) ||
		(r >= 0xFFE0 && r <= 0xFFE6) ||
		(r >= 0x1F300 && r <= 0x1F64F) ||
		(r >= 0x1F900 && r <= 0x1F9FF) ||
		(r >= 0x20000 && r <= 0x3FFFD):
		return 2
	default:
		return 1
	}
}

func sliceWidth(rs []rune) int {
	w := 0
	for _, r := range rs {
		w += runeWidth(r)
	}
	return w
}

type LineEditor struct {
	rend    *Renderer
	history []string
	pending []byte
}

func NewLineEditor(rend *Renderer) *LineEditor {
	return &LineEditor{rend: rend}
}

func (ed *LineEditor) readByte() (byte, error) {
	if len(ed.pending) > 0 {
		b := ed.pending[0]
		ed.pending = ed.pending[1:]
		return b, nil
	}
	var buf [1]byte
	for {
		n, err := syscall.Read(syscall.Stdin, buf[:])
		if n > 0 {
			return buf[0], nil
		}
		if err != nil {
			if errors.Is(err, syscall.EINTR) {
				continue
			}
			return 0, err
		}
		return 0, io.EOF
	}
}

func (ed *LineEditor) readByteTimeout(d time.Duration) (byte, bool, error) {
	if len(ed.pending) > 0 {
		b := ed.pending[0]
		ed.pending = ed.pending[1:]
		return b, true, nil
	}
	deadline := time.Now().Add(d)
	for {
		rem := time.Until(deadline)
		if rem <= 0 {
			return 0, false, nil
		}
		var rfds syscall.FdSet
		rfds.Bits[0] = 1 << uint(syscall.Stdin)
		tv := syscall.NsecToTimeval(rem.Nanoseconds())
		err := syscall.Select(syscall.Stdin+1, &rfds, nil, nil, &tv)
		if err != nil {
			if errors.Is(err, syscall.EINTR) {
				continue
			}
			return 0, false, err
		}
		if (rfds.Bits[0] & (1 << uint(syscall.Stdin))) == 0 {
			return 0, false, nil
		}
		b, err := ed.readByte()
		if err != nil {
			return 0, false, err
		}
		return b, true, nil
	}
}

func (ed *LineEditor) unreadByte(b byte) {
	ed.pending = append([]byte{b}, ed.pending...)
}

func (ed *LineEditor) redraw(buf []rune, pos int) {
	cols := TermCols()
	const P = 2
	start := 0
	for start < pos && P+sliceWidth(buf[start:pos]) >= cols {
		start++
	}
	end := len(buf)
	for end > start && P+sliceWidth(buf[start:end]) > cols {
		end--
	}
	cursorCol := P + sliceWidth(buf[start:pos])
	var sb strings.Builder
	sb.WriteByte('\r')
	sb.WriteString(ed.rend.PromptStr())
	sb.WriteString(string(buf[start:end]))
	sb.WriteString("\x1b[0K")
	sb.WriteByte('\r')
	if cursorCol > 0 {
		fmt.Fprintf(&sb, "\x1b[%dC", cursorCol)
	}
	_, _ = io.WriteString(ed.rend.Out, sb.String())
}

func (ed *LineEditor) drawFull(buf []rune, suffix string) {
	var sb strings.Builder
	sb.WriteByte('\r')
	sb.WriteString(ed.rend.PromptStr())
	sb.WriteString(string(buf))
	sb.WriteString("\x1b[0K")
	sb.WriteString(suffix)
	_, _ = io.WriteString(ed.rend.Out, sb.String())
}

func (ed *LineEditor) ReadLine(statusLineFn func() string) (string, error) {
	var buf []rune
	pos := 0
	histIdx := -1 // -1 means live buffer
	var draft []rune

	insertRune := func(r rune) {
		buf = append(buf, 0)
		copy(buf[pos+1:], buf[pos:])
		buf[pos] = r
		pos++
	}

	moveWordLeft := func() {
		for pos > 0 && buf[pos-1] == ' ' {
			pos--
		}
		for pos > 0 && buf[pos-1] != ' ' {
			pos--
		}
	}

	moveWordRight := func() {
		for pos < len(buf) && buf[pos] == ' ' {
			pos++
		}
		for pos < len(buf) && buf[pos] != ' ' {
			pos++
		}
	}

	histPrev := func() {
		if len(ed.history) == 0 {
			return
		}
		if histIdx == -1 {
			draft = append([]rune(nil), buf...)
			histIdx = len(ed.history) - 1
		} else if histIdx > 0 {
			histIdx--
		} else {
			return
		}
		buf = []rune(ed.history[histIdx])
		pos = len(buf)
	}

	histNext := func() {
		if histIdx == -1 {
			return
		}
		if histIdx < len(ed.history)-1 {
			histIdx++
			buf = []rune(ed.history[histIdx])
		} else {
			histIdx = -1
			buf = append([]rune(nil), draft...)
		}
		pos = len(buf)
	}

	readUTF8Rune := func(first byte) (rune, bool) {
		if first < 0x80 {
			return rune(first), true
		}
		var need int
		switch {
		case first&0xE0 == 0xC0:
			need = 2
		case first&0xF0 == 0xE0:
			need = 3
		case first&0xF8 == 0xF0:
			need = 4
		default:
			return 0, false
		}
		seq := make([]byte, 1, need)
		seq[0] = first
		for len(seq) < need {
			b, err := ed.readByte()
			if err != nil {
				return 0, false
			}
			seq = append(seq, b)
		}
		r, _ := utf8.DecodeRune(seq)
		if r == utf8.RuneError {
			return 0, false
		}
		return r, true
	}

	handleBracketedPaste := func() {
		// Read until ESC[201~
		const endMarker = "\x1b[201~"
		var acc []byte
		for {
			b, err := ed.readByte()
			if err != nil {
				break
			}
			acc = append(acc, b)
			if len(acc) >= len(endMarker) && string(acc[len(acc)-len(endMarker):]) == endMarker {
				acc = acc[:len(acc)-len(endMarker)]
				break
			}
		}
		for len(acc) > 0 {
			r, sz := utf8.DecodeRune(acc)
			acc = acc[sz:]
			if r == '\r' || r == '\n' || r == '\t' {
				insertRune(' ')
			} else if r >= 0x20 && r != 0x7F {
				insertRune(r)
			}
		}
	}

	ed.redraw(buf, pos)

	for {
		b, err := ed.readByte()
		if err != nil {
			return "", err
		}

		switch b {
		case 0x0D, 0x0A: // Enter
			ed.drawFull(buf, "\r\n")
			trimmed := strings.Trim(string(buf), " ")
			if trimmed != "" {
				if len(ed.history) == 0 || ed.history[len(ed.history)-1] != trimmed {
					ed.history = append(ed.history, trimmed)
				}
			}
			return trimmed, nil

		case 0x03: // Ctrl-C
			ed.drawFull(buf, "^C\r\n")
			buf = nil
			pos = 0
			histIdx = -1
			draft = nil
			ed.redraw(buf, pos)

		case 0x04: // Ctrl-D
			if len(buf) == 0 {
				_, _ = io.WriteString(ed.rend.Out, "\r\n")
				return "", io.EOF
			}
			if pos < len(buf) {
				buf = append(buf[:pos], buf[pos+1:]...)
				ed.redraw(buf, pos)
			}

		case 0x7F, 0x08: // Backspace / Ctrl-H
			if pos > 0 {
				buf = append(buf[:pos-1], buf[pos:]...)
				pos--
				ed.redraw(buf, pos)
			}

		case 0x01: // Ctrl-A
			pos = 0
			ed.redraw(buf, pos)

		case 0x05: // Ctrl-E
			pos = len(buf)
			ed.redraw(buf, pos)

		case 0x02: // Ctrl-B
			if pos > 0 {
				pos--
				ed.redraw(buf, pos)
			}

		case 0x06: // Ctrl-F
			if pos < len(buf) {
				pos++
				ed.redraw(buf, pos)
			}

		case 0x10: // Ctrl-P
			histPrev()
			ed.redraw(buf, pos)

		case 0x0E: // Ctrl-N
			histNext()
			ed.redraw(buf, pos)

		case 0x15: // Ctrl-U
			if pos > 0 {
				buf = buf[pos:]
				pos = 0
				ed.redraw(buf, pos)
			}

		case 0x0B: // Ctrl-K
			if pos < len(buf) {
				buf = buf[:pos]
				ed.redraw(buf, pos)
			}

		case 0x17: // Ctrl-W
			if pos > 0 {
				old := pos
				for pos > 0 && buf[pos-1] == ' ' {
					pos--
				}
				for pos > 0 && buf[pos-1] != ' ' {
					pos--
				}
				buf = append(buf[:pos], buf[old:]...)
				ed.redraw(buf, pos)
			}

		case 0x0C: // Ctrl-L
			_, _ = io.WriteString(ed.rend.Out, "\x1b[H\x1b[2J")
			if statusLineFn != nil {
				_, _ = io.WriteString(ed.rend.Out, statusLineFn()+"\r\n")
			}
			ed.redraw(buf, pos)

		case 0x09: // Tab (ignored)

		case 0x1B: // ESC
			next, ok, err := ed.readByteTimeout(50 * time.Millisecond)
			if err != nil || !ok {
				// Lone ESC: ignore
				continue
			}
			switch next {
			case '[': // CSI
				var seq []byte
				for {
					c, err := ed.readByte()
					if err != nil {
						break
					}
					seq = append(seq, c)
					if c >= 0x40 && c <= 0x7E {
						break
					}
					if len(seq) > 32 {
						break
					}
				}
				switch string(seq) {
				case "D":
					if pos > 0 {
						pos--
					}
				case "C":
					if pos < len(buf) {
						pos++
					}
				case "A":
					histPrev()
				case "B":
					histNext()
				case "H", "1~", "7~":
					pos = 0
				case "F", "4~", "8~":
					pos = len(buf)
				case "3~":
					if pos < len(buf) {
						buf = append(buf[:pos], buf[pos+1:]...)
					}
				case "1;5D":
					moveWordLeft()
				case "1;5C":
					moveWordRight()
				case "200~":
					handleBracketedPaste()
				}
				ed.redraw(buf, pos)

			case 'O': // SS3
				c, err := ed.readByte()
				if err != nil {
					continue
				}
				switch c {
				case 'D':
					if pos > 0 {
						pos--
					}
				case 'C':
					if pos < len(buf) {
						pos++
					}
				case 'A':
					histPrev()
				case 'B':
					histNext()
				case 'H':
					pos = 0
				case 'F':
					pos = len(buf)
				}
				ed.redraw(buf, pos)

			case 'b':
				moveWordLeft()
				ed.redraw(buf, pos)

			case 'f':
				moveWordRight()
				ed.redraw(buf, pos)

			default:
				// Unrecognized ESC sequence: ignore
			}

		default:
			if b < 0x20 {
				// Unlisted control byte: ignore
				continue
			}
			if r, ok := readUTF8Rune(b); ok && r >= 0x20 && r != 0x7F {
				insertRune(r)
				ed.redraw(buf, pos)
			}
		}
	}
}
