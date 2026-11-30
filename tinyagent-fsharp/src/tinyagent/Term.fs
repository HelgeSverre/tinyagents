module Tinyagent.Term

// Plain line-based terminal I/O. The standard streams are opened as raw file
// descriptors on purpose: System.Console initialises the terminal on first use
// (terminfo keypad mode, its own echo-and-edit line reader in non-canonical
// mode), which is exactly the raw-mode behaviour the spec rules out. With
// plain FileStreams the kernel's canonical line discipline does the editing,
// Ctrl-D is EOF and Ctrl-C is SIGINT.

open System
open System.IO
open System.Text
open System.Runtime.InteropServices
open Microsoft.Win32.SafeHandles

module private Native =
    [<DllImport("libc", SetLastError = true)>]
    extern nativeint write(int fd, byte[] buf, unativeint count)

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
                if Marshal.GetLastPInvokeError() <> 4 then left <- 0   // EINTR: retry; else drop
            else
                left <- left - n
                if left > 0 then chunk <- chunk.[n..]

let private utf8 = UTF8Encoding(false)
let private out = new StreamWriter(new FdWriter(1), utf8, AutoFlush = true)
let private errOut = new StreamWriter(new FdWriter(2), utf8, AutoFlush = true)
let private input =
    new StreamReader(new FileStream(new SafeFileHandle(nativeint 0, false), FileAccess.Read, 1), utf8)

// Color only when stdout is a TTY and NO_COLOR is unset or empty.
let color =
    not Console.IsOutputRedirected
    && String.IsNullOrEmpty(Environment.GetEnvironmentVariable "NO_COLOR")

let private sgr (code: string) (s: string) =
    if color then "\x1b[" + code + "m" + s + "\x1b[0m" else s

let dim    = sgr "2"
let bold   = sgr "1"
let cyan   = sgr "36"
let green  = sgr "32"
let yellow = sgr "33"
let red    = sgr "31"
let grey   = sgr "90"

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

// One line of input; None at EOF (Ctrl-D, closed pipe).
let readLine () : string option =
    let l = input.ReadLine()
    // On a TTY the terminal echoed the user's Enter; piped input echoes nothing.
    if not Console.IsInputRedirected then lock gate (fun () -> atLineStart <- true)
    Option.ofObj l

let private compact (n: int) =
    if n >= 1_000_000 && n % 1_000_000 = 0 then sprintf "%dM" (n / 1_000_000)
    elif n >= 1_000_000 then sprintf "%.1fM" (float n / 1e6)
    elif n >= 1000 then sprintf "%.1fk" (float n / 1e3)
    else string n

// `~/code/foo · coder · <model> · 12.3k/1M`
let statusLine (cwd: string) (agent: string) (model: string) (used: int) (budget: int) =
    sprintf "%s · %s · %s · %s/%s" cwd agent model (compact used) (compact budget)
