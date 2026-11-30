(* TUI — footer + inline scrollback. Wires keyboard events into the
   runtime's agent loop. Stdlib-only. *)

let footer_height = 4

let esc_save                = "\x1b7"
let esc_restore             = "\x1b8"
let esc_clear_line          = "\x1b[2K"
let esc_hide_cursor         = "\x1b[?25l"
let esc_show_cursor         = "\x1b[?25h"
let esc_reset_scroll_region = "\x1b[r"
let esc_goto r c            = Printf.sprintf "\x1b[%d;%dH" r c
let esc_scroll_region t b   = Printf.sprintf "\x1b[%d;%dr" t b
let dim s                   = "\x1b[2m" ^ s ^ "\x1b[0m"
let bold s                  = "\x1b[1m" ^ s ^ "\x1b[0m"

let out s = print_string s; Stdlib.flush stdout

let term_size () =
  try
    let ic = Unix.open_process_in "stty size 2>/dev/null" in
    let line = try input_line ic with _ -> "" in
    let _ = Unix.close_process_in ic in
    Scanf.sscanf line " %d %d" (fun r c -> (r, c))
  with _ -> (24, 80)

let with_raw_mode f =
  let fd = Unix.stdin in
  let saved = Unix.tcgetattr fd in
  let raw =
    { saved with
      c_icanon = false; c_echo = false; c_isig = false;
      c_vmin = 0; c_vtime = 1 }    (* non-blocking-ish: 100ms poll *)
  in
  Unix.tcsetattr fd Unix.TCSANOW raw;
  let restore () = Unix.tcsetattr fd Unix.TCSANOW saved in
  try let r = f () in restore (); r
  with e -> restore (); raise e

type event =
  | Char of char
  | Backspace
  | Enter
  | Ctrl_c
  | Ctrl_d
  | Esc
  | None_

let read_byte () =
  let buf = Bytes.create 1 in
  match try Unix.read Unix.stdin buf 0 1 with _ -> 0 with
  | 0 -> -1
  | _ -> Char.code (Bytes.get buf 0)

(* Non-blocking read: returns None_ if no input within c_vtime. *)
let read_event_nb () =
  match read_byte () with
  | -1 -> None_
  | 3 -> Ctrl_c
  | 4 -> Ctrl_d
  | 10 | 13 -> Enter
  | 8 | 127 -> Backspace
  | 27 ->
      (* Peek for CSI. If next byte isn't there within short delay, pure ESC. *)
      let next = read_byte () in
      if next = -1 then Esc
      else begin
        (* drop one more byte (function keys / arrows) *)
        let _ = read_byte () in
        None_
      end
  | n when n >= 32 && n < 127 -> Char (Char.chr n)
  | _ -> None_

let home_shorten path =
  match Sys.getenv_opt "HOME" with
  | Some h when String.length path >= String.length h
              && String.sub path 0 (String.length h) = h ->
      "~" ^ String.sub path (String.length h) (String.length path - String.length h)
  | _ -> path

(* TUI state.  Locked by the single thread; the runtime is invoked synchronously
   from within the input loop's handling. *)
type state = {
  mutable buffer : string;
  mutable rows : int;
  mutable cols : int;
  mutable cwd : string;
  mutable agent_kind : Config.agent_kind;
  mutable model : string;
  mutable status : string;          (* "idle" | "streaming" | "bash(...)" *)
  mutable session : Session.t;
  mutable history : Types.message list;
  mutable tokens_in : int;
  mutable tokens_out : int;
}

let render_footer st =
  let top = st.rows - footer_height + 1 in
  let budget = Config.context_window () in
  let used = st.tokens_in + st.tokens_out in
  let status_line =
    Printf.sprintf "%s · %s · %s · %d/%d · %s"
      (home_shorten st.cwd)
      (Config.agent_kind_to_string st.agent_kind)
      st.model used budget st.status
  in
  let input = bold "> " ^ st.buffer ^ "\x1b[7m \x1b[0m" in
  let hints = dim "Enter submit · Esc cancel · Ctrl-D exit · /help" in
  let sep = dim (String.make (max 1 st.cols) '-') in
  let b = Buffer.create 512 in
  Buffer.add_string b esc_save;
  Buffer.add_string b esc_hide_cursor;
  Buffer.add_string b (esc_goto top 1); Buffer.add_string b esc_clear_line; Buffer.add_string b status_line;
  Buffer.add_string b (esc_goto (top + 1) 1); Buffer.add_string b esc_clear_line; Buffer.add_string b input;
  Buffer.add_string b (esc_goto (top + 2) 1); Buffer.add_string b esc_clear_line; Buffer.add_string b hints;
  Buffer.add_string b (esc_goto (top + 3) 1); Buffer.add_string b esc_clear_line; Buffer.add_string b sep;
  Buffer.add_string b esc_show_cursor;
  Buffer.add_string b esc_restore;
  out (Buffer.contents b)

let write_scrollback s =
  out s;
  (* If the chunk ends without newline, that's fine — it stays on the current line. *)
  ()

let setup rows =
  out (esc_scroll_region 1 (rows - footer_height));
  out (esc_goto (rows - footer_height) 1)

let teardown rows =
  out (esc_reset_scroll_region ^ esc_goto rows 1 ^ esc_show_cursor ^ "\n")

(* Run a single user turn, streaming into scrollback. *)
let run_turn (st : state) (text : string) =
  out (bold (Printf.sprintf "\n> %s\n" text));
  render_footer st;
  let cancel = ref false in
  let spec = Agent.spec_for st.agent_kind in
  let cb : Runtime.callbacks = {
    on_text = (fun s -> write_scrollback s);
    on_tool_start = (fun name input ->
      let preview = Util.truncate_preview ~max_bytes:140
        (Yojson.Safe.to_string input) in
      out (dim (Printf.sprintf "\n  ∘ %s(%s)\n" name preview));
      st.status <- name ^ "(...)";
      render_footer st);
    on_tool_end = (fun name r ->
      let head =
        String.split_on_char '\n' r.content
        |> (fun l -> List.filteri (fun i _ -> i < 8) l)
        |> String.concat "\n"
      in
      let more = r.original_bytes > String.length head in
      out (dim (Printf.sprintf "    ↳ %s%s\n"
                  (Util.truncate_preview ~max_bytes:600 head)
                  (if more then Printf.sprintf " … (%d bytes)" r.original_bytes else "")));
      let _ = name in
      st.status <- "idle";
      render_footer st);
    on_agent_switch = (fun k ->
      st.agent_kind <- k;
      st.model <- (Agent.spec_for k).model;
      out (dim (Printf.sprintf "\n[agent=%s]\n" (Config.agent_kind_to_string k)));
      render_footer st);
    on_status = (fun s ->
      st.status <- s;
      render_footer st);
    cancel;
  } in
  (* Install a SIGWINCH handler for resize? — skipped for v1. *)
  let history = st.history @ [ { Types.role = User; agent = st.agent_kind;
                                  content = [ Types.Text text ] } ] in
  Session.append st.session (Msg {
    role = "user"; agent = Config.agent_kind_to_string st.agent_kind;
    content = `List [ Types.content_block_to_yojson (Types.Text text) ];
    usage = None; stop_reason = None;
  });
  (try ignore (Runtime.run_agent st.session spec history cb) with
   | Types.Provider_error msg -> out (Printf.sprintf "\n[error: %s]\n" msg)
   | Config.Missing_key var -> out (Printf.sprintf "\n[error: %s is not set]\n" var)
   | e -> out (Printf.sprintf "\n[agent error: %s]\n" (Printexc.to_string e)));
  st.history <- Session.reconstruct_messages st.session;
  st.tokens_in  <- st.session.tokens.input_tokens;
  st.tokens_out <- st.session.tokens.output_tokens;
  st.status <- "idle";
  render_footer st

let replay_history (st : state) =
  let msgs = st.history in
  List.iter (fun (m : Types.message) ->
    match m.role with
    | User ->
        let text = List.filter_map (function
          | Types.Text s -> Some s | _ -> None) m.content
          |> String.concat "" in
        if text <> "" then out (bold (Printf.sprintf "> %s\n" text))
    | Assistant ->
        let text = List.filter_map (function
          | Types.Text s -> Some s | _ -> None) m.content
          |> String.concat "" in
        if text <> "" then out (Printf.sprintf "%s\n" text);
        let tu = List.filter_map (fun (b : Types.content_block) ->
          match b with
          | Types.Tool_use { name; _ } -> Some name
          | _ -> None) m.content in
        List.iter (fun n -> out (dim (Printf.sprintf "  ∘ %s(...)\n" n))) tu
  ) msgs

(* Entry point from App. *)
let run ~(session : Session.t) ~(start_agent : Agent.spec) =
  (* Detect non-TTY. *)
  if not (Unix.isatty Unix.stdin) then begin
    Printf.eprintf "tinyagent: stdin is not a TTY; pass --prompt for one-shot mode\n";
    exit 1
  end;
  let (rows, cols) = term_size () in
  let history = Session.reconstruct_messages session in
  let st = {
    buffer = ""; rows; cols; cwd = session.cwd;
    agent_kind = start_agent.kind; model = start_agent.model;
    status = "idle";
    session;
    history;
    tokens_in = session.tokens.input_tokens;
    tokens_out = session.tokens.output_tokens;
  } in
  setup rows;
  replay_history st;
  render_footer st;
  (try
    with_raw_mode (fun () ->
      let running = ref true in
      while !running do
        (* poll terminal size periodically so resize is approximately handled. *)
        let (r, c) = term_size () in
        if r <> st.rows || c <> st.cols then begin
          st.rows <- r; st.cols <- c;
          setup r;
          render_footer st
        end;
        let ev = read_event_nb () in
        (match ev with
         | None_ -> ()
         | Ctrl_c | Ctrl_d -> running := false
         | Esc -> ()   (* cancel during stream — handled via callbacks.cancel *)
         | Char c -> st.buffer <- st.buffer ^ String.make 1 c; render_footer st
         | Backspace ->
             let n = String.length st.buffer in
             if n > 0 then st.buffer <- String.sub st.buffer 0 (n - 1);
             render_footer st
         | Enter ->
             if st.buffer = "" then ()
             else begin
               let text = st.buffer in
               st.buffer <- "";
               render_footer st;
               run_turn st text
             end)
      done)
  with End_of_file -> ());
  teardown rows;
  print_endline "bye."
