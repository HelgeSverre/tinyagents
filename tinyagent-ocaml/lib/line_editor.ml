(* The prompt line editor (SPEC → Terminal interaction → Prompt line editor).
   Used only when stdin and stdout are both TTYs. It owns one row while the
   user types: raw mode is on only inside [read], and every way out of it —
   submit, Ctrl-D, an exception, SIGTERM, SIGHUP, exit — restores the saved
   termios settings and turns bracketed paste off. *)

(* ---- terminal mode ---- *)

(* OCaml's Unix exposes neither TIOCGWINSZ nor IEXTEN / ECHOCTL; term_stubs.c
   does. *)
external term_cols : unit -> int = "tinyagent_term_cols"
external lflag : Unix.file_descr -> int -> int -> bool = "tinyagent_lflag"
let iexten, echoctl = 0, 1
let get_flag f = lflag Unix.stdin f (-1)
let set_flag f on = ignore (lflag Unix.stdin f (Bool.to_int on))

(* The user's settings, captured the first time the editor goes raw. *)
type saved = { attrs : Unix.terminal_io; iexten : bool; echoctl : bool }

let original : saved option ref = ref None
let raw = ref false

let out s = print_string s; flush stdout

let apply (s : saved) ~echo_ctl =
  (try Unix.tcsetattr Unix.stdin Unix.TCSANOW s.attrs with Unix.Unix_error _ -> ());
  set_flag iexten s.iexten;
  set_flag echoctl echo_ctl

let paste_off () = if !raw then (raw := false; try out "\x1b[?2004l" with _ -> ())

(* Cooked mode for a turn: the saved settings, except that ECHOCTL stays off
   so the Ctrl-C that cancels a turn isn't echoed as "^C" into the streamed
   text (tests/tui/13). *)
let leave_raw () =
  match !original with
  | Some s when !raw -> apply s ~echo_ctl:false; paste_off ()
  | _ -> ()

(* Exactly the saved settings: every exit path. Idempotent. *)
let restore () =
  match !original with
  | Some s -> apply s ~echo_ctl:s.echoctl; paste_off ()
  | None -> ()

let enter_raw () =
  let s = match !original with
    | Some s -> s
    | None ->
        let s = { attrs = Unix.tcgetattr Unix.stdin;
                  iexten = get_flag iexten; echoctl = get_flag echoctl } in
        original := Some s; s in
  Unix.tcsetattr Unix.stdin Unix.TCSANOW
    { s.attrs with c_icanon = false; c_echo = false; c_isig = false; c_ixon = false;
                   c_icrnl = false; c_brkint = false; c_vmin = 1; c_vtime = 0 };
  set_flag iexten false;
  raw := true;
  out "\x1b[?2004h"

(* SIGTERM / SIGHUP while editing: restore, then die of the same signal. *)
let install_exit_guards =
  let installed = ref false in
  fun () ->
    if not !installed then begin
      installed := true;
      at_exit restore;
      List.iter (fun signal ->
        Sys.set_signal signal (Sys.Signal_handle (fun n ->
          restore ();
          Sys.set_signal n Sys.Signal_default;
          Unix.kill (Unix.getpid ()) n)))
        [ Sys.sigterm; Sys.sighup ]
    end

(* ---- input bytes ---- *)

exception End_of_input

let pushed : int list ref = ref []
let byte = Bytes.create 1

(* Next byte; [None] only when [timeout] seconds pass with nothing to read. *)
let rec next ?timeout () =
  match !pushed with
  | b :: rest -> pushed := rest; Some b
  | [] ->
      let ready = match timeout with
        | None -> true
        | Some t ->
            (match Unix.select [ Unix.stdin ] [] [] t with
             | [], _, _ -> false
             | _ -> true
             | exception Unix.Unix_error (Unix.EINTR, _, _) -> true) in
      if not ready then None
      else match Unix.read Unix.stdin byte 0 1 with
        | 0 -> raise End_of_input
        | _ -> Some (Bytes.get_uint8 byte 0)
        | exception Unix.Unix_error ((Unix.EINTR | Unix.EAGAIN), _, _) -> next ?timeout ()

let next_blocking () = Option.get (next ())

(* ---- keys ---- *)

type key =
  | Insert of int list          (* codepoints: a typed character or a paste *)
  | Backspace | Delete | Ctrl_d
  | Left | Right | Word_left | Word_right | Home | End
  | Kill_start | Kill_end | Kill_word
  | Up | Down | Clear | Interrupt | Enter
  | Ignored

let utf8_codepoints s =
  let rec go i acc =
    if i >= String.length s then List.rev acc
    else
      let d = String.get_utf_8_uchar s i in
      let n = Uchar.utf_decode_length d in
      if Uchar.utf_decode_is_valid d then go (i + n) (Uchar.to_int (Uchar.utf_decode_uchar d) :: acc)
      else go (i + n) acc in
  go 0 []

let encode cps =
  let b = Buffer.create (List.length cps) in
  List.iter (fun cp -> Buffer.add_utf_8_uchar b (Uchar.of_int cp)) cps;
  Buffer.contents b

(* A UTF-8 lead byte, then its continuation bytes (waiting for them). *)
let utf8 lead =
  let need = if lead < 0x80 then 0 else if lead land 0xE0 = 0xC0 then 1
    else if lead land 0xF0 = 0xE0 then 2 else if lead land 0xF8 = 0xF0 then 3 else -1 in
  if need < 0 then Ignored
  else
    let b = Buffer.create 4 in
    Buffer.add_uint8 b lead;
    let rec more k =
      if k = 0 then match utf8_codepoints (Buffer.contents b) with
        | [ cp ] -> Insert [ cp ]
        | _ -> Ignored
      else
        let c = next_blocking () in
        if c land 0xC0 = 0x80 then (Buffer.add_uint8 b c; more (k - 1))
        else (pushed := c :: !pushed; Ignored) in
    more need

(* Bracketed paste: everything up to ESC[201~, CR/LF/Tab as spaces, other
   control characters dropped. *)
let paste () =
  let b = Buffer.create 256 and stop = "\x1b[201~" in
  let rec fill () =
    Buffer.add_uint8 b (next_blocking ());
    let n = Buffer.length b in
    if n >= 6 && Buffer.sub b (n - 6) 6 = stop then Buffer.sub b 0 (n - 6) else fill () in
  utf8_codepoints (fill ())
  |> List.filter_map (function
    | 0x0D | 0x0A | 0x09 -> Some 0x20
    | cp when cp < 0x20 || cp = 0x7F -> None
    | cp -> Some cp)
  |> fun cps -> Insert cps

(* Bytes inside an escape sequence: a stalled sequence is dropped. *)
let seq_byte () = next ~timeout:0.1 ()

let csi () =
  let b = Buffer.create 8 in
  let rec go () =
    match seq_byte () with
    | None -> None
    | Some c when c >= 0x20 && c <= 0x3F -> Buffer.add_uint8 b c; go ()
    | Some c when c >= 0x40 && c <= 0x7E -> Buffer.add_uint8 b c; Some (Buffer.contents b)
    | Some c -> pushed := c :: !pushed; None in
  match go () with
  | Some ("D") -> Left
  | Some ("C") -> Right
  | Some "1;5D" -> Word_left
  | Some "1;5C" -> Word_right
  | Some ("H" | "1~" | "7~") -> Home
  | Some ("F" | "4~" | "8~") -> End
  | Some "3~" -> Delete
  | Some "A" -> Up
  | Some "B" -> Down
  | Some "200~" -> paste ()
  | _ -> Ignored

let escape () =
  match next ~timeout:0.05 () with
  | None -> Ignored                                     (* lone ESC *)
  | Some 0x5B -> csi ()                                 (* [ *)
  | Some 0x4F ->                                        (* O *)
      (match seq_byte () with
       | Some 0x44 -> Left | Some 0x43 -> Right | Some 0x48 -> Home
       | Some 0x46 -> End | Some 0x41 -> Up | Some 0x42 -> Down
       | _ -> Ignored)
  | Some 0x62 -> Word_left                              (* b *)
  | Some 0x66 -> Word_right                             (* f *)
  | Some _ -> Ignored

let read_key () =
  match next_blocking () with
  | 0x1B -> escape ()
  | 0x7F | 0x08 -> Backspace
  | 0x04 -> Ctrl_d
  | 0x02 -> Left
  | 0x06 -> Right
  | 0x01 -> Home
  | 0x05 -> End
  | 0x15 -> Kill_start
  | 0x0B -> Kill_end
  | 0x17 -> Kill_word
  | 0x10 -> Up
  | 0x0E -> Down
  | 0x0C -> Clear
  | 0x03 -> Interrupt
  | 0x0D | 0x0A -> Enter
  | b when b < 0x20 -> Ignored
  | b -> utf8 b

(* ---- display width ---- *)

let wide = [ 0x1100, 0x115F; 0x2E80, 0x303E; 0x3041, 0x33FF; 0x3400, 0x4DBF;
             0x4E00, 0x9FFF; 0xA000, 0xA4CF; 0xAC00, 0xD7A3; 0xF900, 0xFAFF;
             0xFE30, 0xFE4F; 0xFF00, 0xFF60; 0xFFE0, 0xFFE6; 0x1F300, 0x1F64F;
             0x1F900, 0x1F9FF; 0x20000, 0x3FFFD ]
let zero = [ 0x0300, 0x036F; 0x200B, 0x200F; 0xFE00, 0xFE0F ]

let width cp =
  let within = List.exists (fun (lo, hi) -> cp >= lo && cp <= hi) in
  if within wide then 2 else if within zero then 0 else 1

(* ---- editor state ---- *)

type t = {
  prompt : string;                       (* "> ", styled by the caller *)
  status : unit -> string;               (* the styled status line, for Ctrl-L *)
  mutable history : string list;         (* newest first *)
}

type line = {
  mutable buf : int array;               (* codepoints *)
  mutable pos : int;
  mutable recalled : int option;         (* index into history, newest = 0 *)
  mutable draft : int array;
}

let create ~prompt ~status = install_exit_guards (); { prompt; status; history = [] }

let slice a i j = Array.to_list (Array.sub a i (j - i))
let span a i j = List.fold_left (fun acc cp -> acc + width cp) 0 (slice a i j)

(* Redraw the row (SPEC → Horizontal scroll). *)
let redraw ed l =
  let cols = match term_cols () with 0 -> 80 | c -> c in
  let p = 2 and n = Array.length l.buf in
  let start = ref 0 in
  while !start < l.pos && p + span l.buf !start l.pos >= cols do incr start done;
  let stop = ref n in
  while !stop > !start && p + span l.buf !start !stop > cols do decr stop done;
  let col = p + span l.buf !start l.pos in
  out (Printf.sprintf "\r%s%s\x1b[0K\r\x1b[%dC" ed.prompt (encode (slice l.buf !start !stop)) col)

(* The whole buffer, unscrolled, cursor after it (submit and Ctrl-C). *)
let draw_full ed l = out ("\r" ^ ed.prompt ^ encode (Array.to_list l.buf) ^ "\x1b[0K")

let set l cps = l.buf <- cps; l.pos <- Array.length cps

let edit l ~from ~upto ins =
  l.buf <- Array.concat [ Array.sub l.buf 0 from; Array.of_list ins;
                          Array.sub l.buf upto (Array.length l.buf - upto) ];
  l.pos <- from + List.length ins

let is_space cp = cp = 0x20

(* Skip runs from [i] in direction [d]: first spaces, then non-spaces. *)
let word_edge l i d =
  let n = Array.length l.buf in
  let at j = if d < 0 then l.buf.(j - 1) else l.buf.(j) in
  let ok j = if d < 0 then j > 0 else j < n in
  let i = ref i in
  while ok !i && is_space (at !i) do i := !i + d done;
  while ok !i && not (is_space (at !i)) do i := !i + d done;
  !i

let recall ed l idx =
  (match l.recalled, idx with
   | None, Some _ -> l.draft <- Array.copy l.buf
   | _ -> ());
  l.recalled <- idx;
  match idx with
  | Some i -> set l (Array.of_list (utf8_codepoints (List.nth ed.history i)))
  | None -> set l l.draft

let apply ed l = function
  | Insert cps -> edit l ~from:l.pos ~upto:l.pos cps
  | Backspace -> if l.pos > 0 then edit l ~from:(l.pos - 1) ~upto:l.pos []
  | Delete | Ctrl_d -> if l.pos < Array.length l.buf then edit l ~from:l.pos ~upto:(l.pos + 1) []
  | Left -> l.pos <- max 0 (l.pos - 1)
  | Right -> l.pos <- min (Array.length l.buf) (l.pos + 1)
  | Word_left -> l.pos <- word_edge l l.pos (-1)
  | Word_right -> l.pos <- word_edge l l.pos 1
  | Home -> l.pos <- 0
  | End -> l.pos <- Array.length l.buf
  | Kill_start -> edit l ~from:0 ~upto:l.pos []
  | Kill_end -> edit l ~from:l.pos ~upto:(Array.length l.buf) []
  | Kill_word -> edit l ~from:(word_edge l l.pos (-1)) ~upto:l.pos []
  | Up ->
      let next = match l.recalled with None -> 0 | Some i -> i + 1 in
      if next < List.length ed.history then recall ed l (Some next)
  | Down ->
      (match l.recalled with
       | Some 0 -> recall ed l None
       | Some i -> recall ed l (Some (i - 1))
       | None -> ())
  | Clear | Interrupt | Enter | Ignored -> ()

type outcome = Line of string | Eof

(* Edit one line. Returns with the terminal restored and the cursor at
   column 0 of the row after the prompt (Line) or still on it (Eof). *)
let read ed =
  let l = { buf = [||]; pos = 0; recalled = None; draft = [||] } in
  Fun.protect ~finally:leave_raw @@ fun () ->
  enter_raw ();
  redraw ed l;
  let rec loop () =
    match read_key () with
    | exception End_of_input -> Eof
    | Ctrl_d when Array.length l.buf = 0 -> Eof
    | Enter ->
        draw_full ed l;
        out "\r\n";
        leave_raw ();
        let text = String.trim (encode (Array.to_list l.buf)) in
        (match ed.history with
         | last :: _ when last = text -> ()
         | _ -> if text <> "" then ed.history <- text :: ed.history);
        Line text
    | Interrupt ->
        draw_full ed l;
        out "^C\r\n";
        l.buf <- [||]; l.pos <- 0; l.recalled <- None; l.draft <- [||];
        redraw ed l; loop ()
    | Clear ->
        out ("\x1b[H\x1b[2J" ^ ed.status () ^ "\r\n");
        redraw ed l; loop ()
    | key -> apply ed l key; redraw ed l; loop () in
  loop ()
