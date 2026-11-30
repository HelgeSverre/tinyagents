module Tinyagent.LineEditor

// The prompt line editor (SPEC → Terminal interaction → Prompt line editor).
// Bytes from the terminal decode into a `Key`; editing keys are a pure
// `Line -> Line` function; history is a small immutable record; only `read`
// touches the terminal. Active only when stdin and stdout are both TTYs.

open System
open System.Text

// What one keystroke (or one bracketed paste) means.
type Key =
    | Insert of Rune
    | Paste of string
    | Backspace
    | DeleteAt
    | CtrlD
    | Left
    | Right
    | WordLeft
    | WordRight
    | Home
    | End
    | KillToStart
    | KillToEnd
    | KillWordBack
    | HistoryPrev
    | HistoryNext
    | ClearScreen
    | Interrupt
    | Submit
    | Ignored

// The buffer as codepoints and the cursor index into it.
type Line = { Text: Rune[]; Pos: int }

let emptyLine = { Text = [||]; Pos = 0 }

let lineOf (s: string) =
    let text = s.EnumerateRunes() |> Seq.toArray
    { Text = text; Pos = text.Length }

let lineText (l: Line) = l.Text |> Array.map string |> String.concat ""

// ---------------------------------------------------------------------------
// Display width

let private wide =
    [| 0x1100, 0x115F; 0x2E80, 0x303E; 0x3041, 0x33FF; 0x3400, 0x4DBF; 0x4E00, 0x9FFF
       0xA000, 0xA4CF; 0xAC00, 0xD7A3; 0xF900, 0xFAFF; 0xFE30, 0xFE4F; 0xFF00, 0xFF60
       0xFFE0, 0xFFE6; 0x1F300, 0x1F64F; 0x1F900, 0x1F9FF; 0x20000, 0x3FFFD |]

let private zero = [| 0x0300, 0x036F; 0x200B, 0x200F; 0xFE00, 0xFE0F |]

let width (r: Rune) =
    let inRange = Array.exists (fun (lo, hi) -> r.Value >= lo && r.Value <= hi)
    if inRange wide then 2 elif inRange zero then 0 else 1

let private widthOf (text: Rune[]) a b =
    let mutable w = 0
    for i in a .. b - 1 do w <- w + width text.[i]
    w

// ---------------------------------------------------------------------------
// Editing

let private isSpace (r: Rune) = r.Value = 0x20

let private insert (runes: Rune[]) (l: Line) =
    { Text = Array.concat [ l.Text.[.. l.Pos - 1]; runes; l.Text.[l.Pos ..] ]; Pos = l.Pos + runes.Length }

let private deleteRange a b (l: Line) =
    if a >= b then l
    else { Text = Array.append l.Text.[.. a - 1] l.Text.[b ..]; Pos = (if l.Pos > b then l.Pos - (b - a) elif l.Pos > a then a else l.Pos) }

// Index after skipping runs of `pred` codepoints backwards / forwards from `i`.
let rec private back (text: Rune[]) pred i = if i > 0 && pred text.[i - 1] then back text pred (i - 1) else i
let rec private fwd (text: Rune[]) pred i = if i < text.Length && pred text.[i] then fwd text pred (i + 1) else i

let private wordStartBefore (l: Line) = back l.Text (not << isSpace) (back l.Text isSpace l.Pos)
let private wordEndAfter (l: Line) = fwd l.Text (not << isSpace) (fwd l.Text isSpace l.Pos)

// Paste: CR, LF and Tab become a space each; other control characters drop.
let private pasteRunes (s: string) =
    s.EnumerateRunes()
    |> Seq.choose (fun r ->
        match r.Value with
        | 0x0D | 0x0A | 0x09 -> Some (Rune ' ')
        | v when v < 0x20 || v = 0x7F || (v >= 0x80 && v < 0xA0) -> None
        | _ -> Some r)
    |> Seq.toArray

// The editing keys; everything else leaves the line as it is.
let edit (key: Key) (l: Line) : Line =
    match key with
    | Insert r -> insert [| r |] l
    | Paste s -> insert (pasteRunes s) l
    | Backspace -> if l.Pos = 0 then l else deleteRange (l.Pos - 1) l.Pos l
    | DeleteAt | CtrlD -> if l.Pos < l.Text.Length then deleteRange l.Pos (l.Pos + 1) l else l
    | Left -> { l with Pos = max 0 (l.Pos - 1) }
    | Right -> { l with Pos = min l.Text.Length (l.Pos + 1) }
    | WordLeft -> { l with Pos = wordStartBefore l }
    | WordRight -> { l with Pos = wordEndAfter l }
    | Home -> { l with Pos = 0 }
    | End -> { l with Pos = l.Text.Length }
    | KillToStart -> deleteRange 0 l.Pos l
    | KillToEnd -> deleteRange l.Pos l.Text.Length l
    | KillWordBack -> deleteRange (wordStartBefore l) l.Pos l
    | HistoryPrev | HistoryNext | ClearScreen | Interrupt | Submit | Ignored -> l

// ---------------------------------------------------------------------------
// History: submitted lines oldest first; `Index = Entries.Length` is the live
// buffer, whose contents are kept in `Draft` while browsing.

type History = { Entries: string[]; Index: int; Draft: Line }

let emptyHistory = { Entries = [||]; Index = 0; Draft = emptyLine }

let private browse (h: History) (current: Line) delta : History * Line =
    let target = h.Index + delta
    if target < 0 || target > h.Entries.Length then h, current
    else
        let draft = if h.Index = h.Entries.Length then current else h.Draft
        let line = if target = h.Entries.Length then draft else lineOf h.Entries.[target]
        { h with Index = target; Draft = draft }, line

let private remember (text: string) (h: History) =
    let entries =
        if text = "" || (h.Entries.Length > 0 && h.Entries.[h.Entries.Length - 1] = text) then h.Entries
        else Array.append h.Entries [| text |]
    { Entries = entries; Index = entries.Length; Draft = emptyLine }

// ---------------------------------------------------------------------------
// Decoding: bytes → keys. `next t` returns the next byte within t ms (-1: wait).

let private escTimeout = 50

let private csi (next: int -> byte option) : Key =
    // Parameter and intermediate bytes up to the final byte (0x40–0x7E).
    let body = StringBuilder()
    let rec collect () =
        match next escTimeout with
        | None -> None
        | Some b when b >= 0x40uy && b <= 0x7Euy -> Some (char b)
        | Some b when b >= 0x20uy && b <= 0x3Fuy -> body.Append(char b) |> ignore; collect ()
        | Some _ -> None   // malformed: dropped
    match collect () with
    | None -> Ignored
    | Some final ->
        match body.ToString(), final with
        | "", 'D' -> Left
        | "", 'C' -> Right
        | "", 'A' -> HistoryPrev
        | "", 'B' -> HistoryNext
        | "", 'H' | ("1" | "7"), '~' -> Home
        | "", 'F' | ("4" | "8"), '~' -> End
        | "3", '~' -> DeleteAt
        | "1;5", 'D' -> WordLeft
        | "1;5", 'C' -> WordRight
        | "200", '~' ->
            // Bracketed paste: everything up to ESC[201~, taken literally.
            let terminator = "\x1b[201~"B
            let bytes = ResizeArray<byte>()
            let ended () =
                bytes.Count >= terminator.Length
                && Seq.forall (fun i -> bytes.[bytes.Count - terminator.Length + i] = terminator.[i]) [ 0 .. terminator.Length - 1 ]
            let rec gather () =
                match next -1 with
                | None -> ()
                | Some b ->
                    bytes.Add b
                    if not (ended ()) then gather ()
            gather ()
            let n = if ended () then bytes.Count - terminator.Length else bytes.Count
            Paste (Encoding.UTF8.GetString(bytes.ToArray(), 0, n))
        | _ -> Ignored

let private escape (next: int -> byte option) : Key =
    match next escTimeout with
    | None -> Ignored                         // lone ESC
    | Some '['B -> csi next
    | Some 'O'B ->
        match next escTimeout with
        | Some 'D'B -> Left
        | Some 'C'B -> Right
        | Some 'A'B -> HistoryPrev
        | Some 'B'B -> HistoryNext
        | Some 'H'B -> Home
        | Some 'F'B -> End
        | _ -> Ignored
    | Some 'b'B -> WordLeft
    | Some 'f'B -> WordRight
    | Some _ -> Ignored

// A UTF-8 sequence starting with `lead`; a partial one waits for the rest.
let private utf8 (next: int -> byte option) (lead: byte) : Key =
    let extra =
        if lead &&& 0xE0uy = 0xC0uy then 1
        elif lead &&& 0xF0uy = 0xE0uy then 2
        elif lead &&& 0xF8uy = 0xF0uy then 3
        else -1
    if extra < 0 then Ignored
    else
        let bytes = Array.zeroCreate<byte> (extra + 1)
        bytes.[0] <- lead
        let rec fill i =
            if i > extra then true
            else
                match next -1 with
                | Some b when b &&& 0xC0uy = 0x80uy -> bytes.[i] <- b; fill (i + 1)
                | _ -> false
        if not (fill 1) then Ignored
        else
            match Rune.DecodeFromUtf8(ReadOnlySpan bytes) with
            | Buffers.OperationStatus.Done, r, _ when r.Value >= 0xA0 -> Insert r
            | _ -> Ignored

let readKey (next: int -> byte option) : Key option =
    next -1
    |> Option.map (fun b ->
        match b with
        | 0x01uy -> Home
        | 0x02uy -> Left
        | 0x03uy -> Interrupt
        | 0x04uy -> CtrlD
        | 0x05uy -> End
        | 0x06uy -> Right
        | 0x08uy | 0x7Fuy -> Backspace
        | 0x0Auy | 0x0Duy -> Submit
        | 0x0Buy -> KillToEnd
        | 0x0Cuy -> ClearScreen
        | 0x0Euy -> HistoryNext
        | 0x10uy -> HistoryPrev
        | 0x15uy -> KillToStart
        | 0x17uy -> KillWordBack
        | 0x1Buy -> escape next
        | b when b >= 0x20uy && b < 0x7Fuy -> Insert (Rune (int b))
        | b when b >= 0x80uy -> utf8 next b
        | _ -> Ignored)                       // Tab and other control bytes

// ---------------------------------------------------------------------------
// Rendering

let private promptWidth = 2
let private prompt () = Term.bold "> "

// The visible slice and cursor column (SPEC → Horizontal scroll).
let visible (cols: int) (l: Line) : Rune[] * int =
    let w = widthOf l.Text
    let mutable start = 0
    while start < l.Pos && promptWidth + w start l.Pos >= cols do start <- start + 1
    let mutable stop = l.Text.Length
    while stop > start && promptWidth + w start stop > cols do stop <- stop - 1
    l.Text.[start .. stop - 1], promptWidth + w start l.Pos

let private redraw (l: Line) =
    let slice, col = visible (Term.columns ()) l
    Term.write ("\r" + prompt () + lineText { Text = slice; Pos = 0 } + "\x1b[0K\r\x1b[" + string col + "C")

// The whole buffer, unscrolled (it may wrap), as on submit and Ctrl-C.
let private drawFull (l: Line) = Term.write ("\r" + prompt () + lineText l + "\x1b[0K")

// ---------------------------------------------------------------------------
// The editor

type Editor() =
    let mutable history = emptyHistory

    // One line from the user: Some text (trimmed) on Enter, None on Ctrl-D
    // with an empty buffer. Raw mode lasts exactly as long as this call.
    member _.Read(status: unit -> string) : string option =
        Term.enterRaw ()
        let rec loop (l: Line) =
            redraw l
            match readKey Term.readByte with
            | None -> finish (fun () -> Term.write "\r\n") None   // stdin closed
            | Some CtrlD when l.Text.Length = 0 -> finish (fun () -> Term.write "\r\n") None
            | Some Submit ->
                let text = (lineText l).Trim(' ')
                finish (fun () -> drawFull l; Term.write "\r\n") (Some text)
            | Some Interrupt ->
                drawFull l
                Term.write "^C\r\n"
                history <- { history with Index = history.Entries.Length; Draft = emptyLine }
                loop emptyLine
            | Some ClearScreen ->
                Term.write ("\x1b[H\x1b[2J" + status () + "\r\n")
                loop l
            | Some HistoryPrev ->
                let h, l' = browse history l -1
                history <- h
                loop l'
            | Some HistoryNext ->
                let h, l' = browse history l 1
                history <- h
                loop l'
            | Some key -> loop (edit key l)
        and finish draw result =
            draw ()
            Term.leaveRaw ()
            result |> Option.iter (fun t -> history <- remember t history)
            if result.IsNone then history <- { history with Index = history.Entries.Length }
            result
        try loop emptyLine
        with _ ->
            Term.restore ()
            reraise ()
