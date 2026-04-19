module Tinyagent.Tui

// Inline scrollback + fixed footer TUI, stdlib only.
// We scroll within rows [1 .. rows - footer_height]; the footer is redrawn
// whenever state changes. Text written via `emitLine/emitChunk` goes into
// the scroll region. Tokens arriving mid-stream are written character-by-character.

open System
open System.Text
open System.Threading
open Tinyagent.Common

let footerHeight = 4

// ANSI helpers
let esc = "\x1b"
let escSave                = esc + "7"
let escRestore             = esc + "8"
let escClearLine           = esc + "[2K"
let escHideCursor          = esc + "[?25l"
let escShowCursor          = esc + "[?25h"
let escResetScrollRegion   = esc + "[r"
let escGoto r c            = sprintf "%s[%d;%dH" esc r c
let escScrollRegion t b    = sprintf "%s[%d;%dr" esc t b

let dim (s: string)        = sprintf "%s[2m%s%s[0m" esc s esc
let bold (s: string)       = sprintf "%s[1m%s%s[0m" esc s esc
let cyan (s: string)       = sprintf "%s[36m%s%s[0m" esc s esc
let green (s: string)      = sprintf "%s[32m%s%s[0m" esc s esc
let yellow (s: string)     = sprintf "%s[33m%s%s[0m" esc s esc
let red (s: string)        = sprintf "%s[31m%s%s[0m" esc s esc
let grey (s: string)       = sprintf "%s[90m%s%s[0m" esc s esc

let private stdout = Console.Out
let private writeOut (s: string) =
    stdout.Write s
    stdout.Flush()

// Status struct
type Status = {
    Cwd: string
    Agent: string
    Model: string
    TokensUsed: int
    TokensBudget: int
    Activity: string
}

let emptyStatus cwd = {
    Cwd = cwd; Agent = "coder"; Model = "claude-opus-4-7"
    TokensUsed = 0; TokensBudget = 1_000_000; Activity = "idle"
}

type TuiMsg =
    | EmitLine of string
    | EmitChunk of string
    | SetStatus of (Status -> Status)
    | SetBuffer of string
    | UpdateFooter
    | SetInputHint of string
    | Shutdown of AsyncReplyChannel<unit>

type InputEvent =
    | Submit of string
    | Cancel
    | Exit
    | Resize

type Ui = {
    Rows: int
    Cols: int
    Post: TuiMsg -> unit
    EmitLine: string -> unit
    EmitChunk: string -> unit
    UpdateStatus: (Status -> Status) -> unit
    // Blocks until the user presses Enter with a non-empty buffer, presses Esc, or Ctrl-D.
    ReadInput: CancellationToken -> InputEvent
    Shutdown: unit -> unit
}

let private termSize () = Console.WindowHeight, Console.WindowWidth

let private truncateMiddle (w: int) (s: string) =
    if s.Length <= w then s
    else
        let half = (w - 1) / 2
        s.Substring(0, half) + "…" + s.Substring(s.Length - (w - half - 1))

let private renderFooter (rows: int) (cols: int) (status: Status) (buffer: string) (hint: string) =
    let top = rows - footerHeight + 1
    let tokenRatio = sprintf "%.1fk/%.0fk"
                        (float status.TokensUsed / 1000.0)
                        (float status.TokensBudget / 1000.0)
    let statusText =
        sprintf "%s · %s · %s · %s · %s"
            (Paths.homeShorten status.Cwd) status.Agent status.Model tokenRatio status.Activity
    let statusLine = truncateMiddle (max 1 cols) statusText
    let b = StringBuilder()
    b.Append escSave        |> ignore
    b.Append escHideCursor  |> ignore
    b.Append(escGoto  top       1) |> ignore; b.Append escClearLine |> ignore; b.Append (cyan statusLine) |> ignore
    b.Append(escGoto (top + 1)  1) |> ignore; b.Append escClearLine |> ignore
    b.Append(bold "> ")   |> ignore
    b.Append buffer       |> ignore
    b.Append(esc + "[7m \x1b[0m") |> ignore
    b.Append(escGoto (top + 2)  1) |> ignore; b.Append escClearLine |> ignore; b.Append (dim hint) |> ignore
    b.Append(escGoto (top + 3)  1) |> ignore; b.Append escClearLine |> ignore; b.Append (dim (String.replicate (max 1 cols) "-")) |> ignore
    b.Append escShowCursor  |> ignore
    b.Append escRestore     |> ignore
    writeOut (b.ToString())

let private setup (rows: int) =
    writeOut (escScrollRegion 1 (rows - footerHeight))
    writeOut (escGoto (rows - footerHeight) 1)

let private teardown (rows: int) =
    writeOut (escResetScrollRegion + (escGoto rows 1) + escShowCursor + "\n")

// Start the TUI. Returns a Ui handle.
let start (cwd: string) : Ui =
    Console.TreatControlCAsInput <- true
    let rows0, cols0 = termSize ()
    setup rows0
    let initialStatus = { emptyStatus cwd with Cwd = cwd }
    let mutable status = initialStatus
    let mutable buffer = ""
    let mutable hint = "Enter submit · Esc cancel · Ctrl-D exit"
    let mutable rows = rows0
    let mutable cols = cols0

    renderFooter rows cols status buffer hint

    // Mailbox for thread-safe UI operations.
    let agent = MailboxProcessor<TuiMsg>.Start(fun inbox ->
        async {
            while true do
                let! msg = inbox.Receive()
                match msg with
                | EmitLine s ->
                    let target = rows - footerHeight
                    writeOut (escSave + (escGoto target 1) + s + "\n" + escRestore)
                    renderFooter rows cols status buffer hint
                | EmitChunk s ->
                    let target = rows - footerHeight
                    writeOut (escSave + (escGoto target 1) + s + escRestore)
                    renderFooter rows cols status buffer hint
                | SetStatus fn ->
                    status <- fn status
                    renderFooter rows cols status buffer hint
                | SetBuffer b ->
                    buffer <- b
                    renderFooter rows cols status buffer hint
                | SetInputHint h ->
                    hint <- h
                    renderFooter rows cols status buffer hint
                | UpdateFooter ->
                    let r, c = termSize()
                    rows <- r; cols <- c
                    renderFooter rows cols status buffer hint
                | Shutdown rc ->
                    rc.Reply ()
        })

    let post = agent.Post
    let emitLine s = post (EmitLine s)
    let emitChunk s = post (EmitChunk s)
    let updateStatus fn = post (SetStatus fn)

    let readInput (ct: CancellationToken) =
        let sb = StringBuilder()
        let mutable ev = Unchecked.defaultof<InputEvent>
        let mutable done_ = false
        updateStatus (fun s -> { s with Activity = "idle" })
        while not done_ do
            // Poll KeyAvailable so we can respect cancellation.
            while not (Console.KeyAvailable) && not ct.IsCancellationRequested && not done_ do
                Thread.Sleep 20
            if ct.IsCancellationRequested then
                ev <- Cancel
                done_ <- true
            else
                let ki = Console.ReadKey true
                match ki.Key, int ki.KeyChar with
                | _, 3                        -> ev <- Exit; done_ <- true // Ctrl-C
                | _, 4                        -> ev <- Exit; done_ <- true // Ctrl-D
                | ConsoleKey.Escape, _        -> ev <- Cancel; done_ <- true
                | ConsoleKey.Enter, _         ->
                    if sb.Length > 0 then
                        ev <- Submit (sb.ToString())
                        sb.Clear() |> ignore
                        post (SetBuffer "")
                        done_ <- true
                | ConsoleKey.Backspace, _     ->
                    if sb.Length > 0 then
                        sb.Remove(sb.Length - 1, 1) |> ignore
                        post (SetBuffer (sb.ToString()))
                | _, c when c >= 32 && c < 127 ->
                    sb.Append(char c) |> ignore
                    post (SetBuffer (sb.ToString()))
                | _ -> ()
        ev

    let shutdown () =
        agent.PostAndReply(fun rc -> Shutdown rc)
        teardown rows

    {
        Rows = rows; Cols = cols
        Post = post
        EmitLine = emitLine
        EmitChunk = emitChunk
        UpdateStatus = updateStatus
        ReadInput = readInput
        Shutdown = shutdown
    }

// Minimal "Hello TUI" loop — kept for backwards compat w/ step 1's tests.
let run () =
    let cwd = Environment.CurrentDirectory
    let ui = start cwd
    try
        let mutable loop = true
        while loop do
            match ui.ReadInput CancellationToken.None with
            | Submit s ->
                ui.EmitLine (bold ">" + " " + s)
            | Cancel -> ()
            | Exit -> loop <- false
            | Resize -> ()
    finally
        ui.Shutdown ()
        printfn "bye."
