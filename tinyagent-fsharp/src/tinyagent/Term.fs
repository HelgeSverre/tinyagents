module Tinyagent.Term

// Terminal I/O at the file-descriptor level. The standard streams are used as
// raw fds on purpose: System.Console initialises the terminal on first use
// (terminfo keypad mode, its own echo-and-edit reader, its own termios
// save/restore at exit), which fights the prompt line editor. Output goes
// through write(2), input through read(2)/poll(2), and the terminal mode
// through tcgetattr/tcsetattr — the only raw-mode code is in LineEditor.

open System
open System.IO
open System.Text
open System.Runtime.InteropServices
open Microsoft.Win32.SafeHandles

module private Native =
    [<DllImport("libc", SetLastError = true)>]
    extern nativeint write(int fd, byte[] buf, unativeint count)

    [<DllImport("libc", SetLastError = true)>]
    extern nativeint read(int fd, byte[] buf, unativeint count)

    // struct pollfd { int fd; short events; short revents; } packed as one int64.
    [<DllImport("libc", SetLastError = true)>]
    extern int poll(int64& fds, unativeint nfds, int timeout)

    [<DllImport("libc")>]
    extern int isatty(int fd)

    [<DllImport("libc", SetLastError = true)>]
    extern int tcgetattr(int fd, byte[] termios)

    [<DllImport("libc", SetLastError = true)>]
    extern int tcsetattr(int fd, int action, byte[] termios)

    // ioctl is variadic. On Apple arm64 variadic arguments go on the stack, so
    // P/Invoke (which passes them in registers) needs the six named padding
    // arguments to push the real third argument past x0–x7.
    [<DllImport("libc", EntryPoint = "ioctl", SetLastError = true)>]
    extern int ioctlArm64(int fd, unativeint request, nativeint p2, nativeint p3, nativeint p4, nativeint p5, nativeint p6, nativeint p7, byte[] arg)

    [<DllImport("libc", EntryPoint = "ioctl", SetLastError = true)>]
    extern int ioctl(int fd, unativeint request, byte[] arg)

let private EINTR = 4

// Output goes through write(2). A FileStream over fd 1/2 would track its own
// offset and pwrite at it, so stdout and stderr redirected to the same file
// (`> log 2>&1`) overwrite each other.
type private FdWriter(fd: int) =
    inherit Stream()
    override _.CanRead = false
    override _.CanSeek = false
    override _.CanWrite = true
    override _.Length = raise (NotSupportedException())
    override _.Position with get () = raise (NotSupportedException()) and set _ = raise (NotSupportedException())
    override _.Flush() = ()
    override _.Read(_, _, _) = raise (NotSupportedException())
    override _.Seek(_, _) = raise (NotSupportedException())
    override _.SetLength _ = raise (NotSupportedException())
    override _.Write(buffer: byte[], offset: int, count: int) =
        let mutable chunk = if offset = 0 then buffer else buffer.[offset .. offset + count - 1]
        let mutable left = count
        while left > 0 do
            let n = int (Native.write(fd, chunk, unativeint left))
            if n < 0 then
                if Marshal.GetLastPInvokeError() <> EINTR then left <- 0   // EINTR: retry; else drop
            else
                left <- left - n
                if left > 0 then chunk <- chunk.[n..]

let private utf8 = UTF8Encoding(false)
let private out = new StreamWriter(new FdWriter(1), utf8, AutoFlush = true)
let private errOut = new StreamWriter(new FdWriter(2), utf8, AutoFlush = true)
let private input =
    lazy (new StreamReader(new FileStream(new SafeFileHandle(nativeint 0, false), FileAccess.Read, 1), utf8))

let stdinIsTty = Native.isatty 0 = 1
let stdoutIsTty = Native.isatty 1 = 1

// The prompt line editor runs only when both ends are a terminal.
let interactive = stdinIsTty && stdoutIsTty

// ---------------------------------------------------------------------------
// Colors (SPEC → Terminal interaction → Colors): one SGR span per item.

let color = stdoutIsTty && String.IsNullOrEmpty(Environment.GetEnvironmentVariable "NO_COLOR")

let private sgr (code: string) (s: string) =
    if color then "\x1b[" + code + "m" + s + "\x1b[0m" else s

let bold    = sgr "1"
let yellow  = sgr "33"
let red     = sgr "31"
let magenta = sgr "35"
let grey    = sgr "90"

// `[coder]` / `[planner]` / `[explorer]`: the bracketed word only.
let agentPrefix (agent: string) =
    let code =
        match agent with
        | "planner" -> "1;33"
        | "explorer" -> "1;35"
        | _ -> "1;36"
    sgr code ("[" + agent + "]")

// ---------------------------------------------------------------------------
// Output

let private gate = obj ()
let mutable private atLineStart = true

let write (s: string) =
    if s.Length > 0 then
        lock gate (fun () ->
            out.Write s
            atLineStart <- s.EndsWith "\n")

// Start a fresh line unless the cursor already sits at the start of one.
let newline () =
    lock gate (fun () -> if not atLineStart then (out.Write "\n"; atLineStart <- true))

let line (s: string) =
    lock gate (fun () ->
        newline ()
        out.Write s
        out.Write "\n"
        atLineStart <- true)

let err (s: string) = errOut.WriteLine s

// One plain line of input (non-TTY stdin); None at EOF.
let readLine () : string option =
    let l = input.Force().ReadLine()
    // On a TTY the terminal echoed the user's Enter; piped input echoes nothing.
    if stdinIsTty then lock gate (fun () -> atLineStart <- true)
    Option.ofObj l

// ---------------------------------------------------------------------------
// Raw byte input for the line editor

// The next byte on stdin, waiting at most `timeoutMs` (-1: forever). None on
// timeout or EOF.
let readByte (timeoutMs: int) : byte option =
    let buf = [| 0uy |]
    let rec go () =
        // pollfd { fd = 0; events = POLLIN } — fd in the low 32 bits.
        let mutable pfd = int64 1 <<< 32
        let ready = if timeoutMs < 0 then 1 else Native.poll(&pfd, 1un, timeoutMs)
        if ready < 0 && Marshal.GetLastPInvokeError() = EINTR then go ()
        elif ready <= 0 then None
        else
            match int (Native.read(0, buf, 1un)) with
            | 1 -> Some buf.[0]
            | n when n < 0 && Marshal.GetLastPInvokeError() = EINTR -> go ()
            | _ -> None
    go ()

// Terminal width via TIOCGWINSZ on stdout; 80 when unknown.
let columns () : int =
    let ws = Array.zeroCreate<byte> 8   // struct winsize { rows, cols, xpixel, ypixel : u16 }
    let rc =
        if OperatingSystem.IsMacOS() then
            if RuntimeInformation.ProcessArchitecture = Architecture.Arm64
            then Native.ioctlArm64(1, 0x40087468un, 0n, 0n, 0n, 0n, 0n, 0n, ws)
            else Native.ioctl(1, 0x40087468un, ws)
        else Native.ioctl(1, 0x5413un, ws)
    let cols = int (BitConverter.ToUInt16(ws, 2))
    if rc = 0 && cols > 0 then cols else 80

// ---------------------------------------------------------------------------
// Terminal mode (SPEC → Prompt line editor → Terminal mode)

// termios layouts differ: macOS uses 64-bit tcflag_t, Linux 32-bit plus c_line.
type private Layout = {
    FlagSize: int; IFlag: int; LFlag: int; Cc: int; VMin: int; VTime: int
    BRKINT: uint64; ICRNL: uint64; IXON: uint64
    ECHO: uint64; ECHOCTL: uint64; ISIG: uint64; ICANON: uint64; IEXTEN: uint64
}

let private layout =
    if OperatingSystem.IsMacOS() then
        { FlagSize = 8; IFlag = 0; LFlag = 24; Cc = 32; VMin = 16; VTime = 17
          BRKINT = 0x2UL; ICRNL = 0x100UL; IXON = 0x200UL
          ECHO = 0x8UL; ECHOCTL = 0x40UL; ISIG = 0x80UL; ICANON = 0x100UL; IEXTEN = 0x400UL }
    else
        { FlagSize = 4; IFlag = 0; LFlag = 12; Cc = 17; VMin = 6; VTime = 5
          BRKINT = 0x2UL; ICRNL = 0x100UL; IXON = 0x400UL
          ECHO = 0x8UL; ECHOCTL = 0x200UL; ISIG = 0x1UL; ICANON = 0x2UL; IEXTEN = 0x8000UL }

let private getFlag (t: byte[]) off =
    if layout.FlagSize = 8 then BitConverter.ToUInt64(t, off) else uint64 (BitConverter.ToUInt32(t, off))

let private setFlag (t: byte[]) off (v: uint64) =
    let bytes = if layout.FlagSize = 8 then BitConverter.GetBytes v else BitConverter.GetBytes(uint32 v)
    Buffer.BlockCopy(bytes, 0, t, off, bytes.Length)

let private clear (t: byte[]) off (mask: uint64) = setFlag t off (getFlag t off &&& ~~~mask)

// The settings found at startup; None when stdin is not a terminal.
let private saved : byte[] option =
    if not stdinIsTty then None
    else
        let t = Array.zeroCreate<byte> 256
        if Native.tcgetattr(0, t) = 0 then Some t else None

let private apply (t: byte[]) = Native.tcsetattr(0, 0 (* TCSANOW *), t) |> ignore

let mutable private raw = false

// Editing mode: no canonical input, echo, signals or flow control; OPOST kept.
let enterRaw () =
    saved |> Option.iter (fun s ->
        let t = Array.copy s
        clear t layout.LFlag (layout.ICANON ||| layout.ECHO ||| layout.ISIG ||| layout.IEXTEN)
        clear t layout.IFlag (layout.IXON ||| layout.ICRNL ||| layout.BRKINT)
        t.[layout.Cc + layout.VMin] <- 1uy
        t.[layout.Cc + layout.VTime] <- 0uy
        lock gate (fun () ->
            apply t
            raw <- true
            out.Write "\x1b[?2004h"))

// Back to the saved cooked mode before a turn runs, with ECHOCTL cleared so
// the Ctrl-C that cancels a turn is not echoed as `^C` into the transcript.
let leaveRaw () =
    saved |> Option.iter (fun s ->
        let t = Array.copy s
        clear t layout.LFlag layout.ECHOCTL
        lock gate (fun () ->
            if raw then out.Write "\x1b[?2004l"
            raw <- false
            apply t))

// Exactly the saved settings: every exit path (Ctrl-D, /exit, fatal error,
// SIGTERM, SIGHUP, process exit). Idempotent.
let restore () =
    saved |> Option.iter (fun s ->
        lock gate (fun () ->
            if raw then out.Write "\x1b[?2004l"
            raw <- false
            apply s))

// ---------------------------------------------------------------------------
// Status line

// 0, 999, 1k, 1.2k, 12.3k, 1M, 1.5M — one decimal, half up, `.0` dropped.
let compact (n: int) =
    let scaled (unit: int64) suffix =
        let tenths = (int64 n * 10L + unit / 2L) / unit
        if tenths % 10L = 0L then sprintf "%d%s" (tenths / 10L) suffix
        else sprintf "%d.%d%s" (tenths / 10L) (tenths % 10L) suffix
    if n < 1000 then string n
    elif n < 1_000_000 then scaled 1000L "k"
    else scaled 1_000_000L "M"

// `~/code/foo · coder · <model> · 12.3k/1M`, styled.
let statusLine (cwd: string) (agent: string) (model: string) (used: int) (budget: int) =
    grey (sprintf "%s · %s · %s · %s/%s" cwd agent model (compact used) (compact budget))
