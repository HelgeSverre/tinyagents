(* Plain line-based REPL (SPEC → Terminal interaction): a status line printed
   once per turn, a prompt read with input_line, the reply streamed to
   stdout. No raw mode, no cursor movement. Also owns the transcript
   rendering that --prompt shares, and the SIGINT handling. *)

(* Color only when stdout is a TTY and NO_COLOR is unset or empty
   (SPEC → Colors). Each styled item is one SGR span, closed on its line. *)
let color = lazy (Unix.isatty Unix.stdout && Util.env_nonempty "NO_COLOR" = None)
let sgr code s = if Lazy.force color then "\x1b[" ^ code ^ "m" ^ s ^ "\x1b[0m" else s

let prompt () = sgr "1" "> "

let agent_label (k : Config.agent_kind) =
  let code = match k with Coder -> "1;36" | Planner -> "1;33" | Explorer -> "1;35" in
  sgr code (Printf.sprintf "[%s]" (Config.agent_kind_to_string k))

let out s = print_string s; flush stdout

(* Track the cursor column just enough to start tool lines on a fresh line. *)
let at_bol = ref true
let emit s = if s <> "" then (out s; at_bol := s.[String.length s - 1] = '\n')
let fresh_line () = if not !at_bol then emit "\n"
let line s = fresh_line (); emit (s ^ "\n")

(* ---- SIGINT ----
   While a request or tool is in flight, Ctrl-C sets [cancel]: curl is killed,
   the bash tool kills its process group, the turn returns to the prompt.
   At the idle prompt it exits like Ctrl-D. *)
exception Interrupted

let cancel = ref false
let in_flight = ref false

let install_sigint () =
  Sys.set_signal Sys.sigint (Sys.Signal_handle (fun _ ->
    if !in_flight then cancel := true else raise Interrupted))

(* ---- transcript (SPEC → Transcript format) ---- *)

let one_line s = String.map (function '\n' | '\r' -> ' ' | c -> c) s

(* Longer than 80 characters → the first 79 + "…", 80 in all. *)
let clip s = if Util.utf8_length s > 80 then Util.take_chars 79 s ^ "…" else s

let field k (input : Yojson.Safe.t) =
  match Yojson.Safe.Util.member k input with
  | `String s -> Some s
  | `Int n -> Some (string_of_int n)
  | _ -> None
  | exception _ -> None

let get k input = Option.value ~default:"" (field k input)

let arg_summary name input =
  let s = match name with
    | "bash" -> get "command" input
    | "read" | "write" -> get "path" input
    | "grep" ->
        get "pattern" input
        ^ (match field "path" input with Some p -> " in " ^ p | None -> "")
    | "read_history" ->
        (match field "expand_index" input with
         | Some i -> "expand " ^ i
         | None ->
             Printf.sprintf "%s+%s"
               (Option.value ~default:"0" (field "offset" input))
               (Option.value ~default:"20" (field "limit" input)))
    | "task_create" -> get "title" input
    | "task_update" ->
        get "id" input ^ " " ^ Option.value ~default:"text" (field "status" input)
    | _ -> "" in
  clip (one_line s)

let lines_of s = match String.trim s with "" -> [] | t -> String.split_on_char '\n' t
let count p l = List.length (List.filter p l)

(* SPEC → Result summary: the number of '\n', plus one for a non-empty
   unterminated last line ("alpha\n" → 1, "" → 0). *)
let count_lines s =
  let n = count (( = ) '\n') (List.of_seq (String.to_seq s)) in
  if s <> "" && s.[String.length s - 1] <> '\n' then n + 1 else n

(* Everything after the first '\n' ("" when there is none). *)
let after_first_line s =
  match String.index_opt s '\n' with
  | Some i -> String.sub s (i + 1) (String.length s - i - 1)
  | None -> ""

(* Everything before the last line. *)
let before_last_line s =
  match String.rindex_opt s '\n' with Some i -> String.sub s 0 (i + 1) | None -> ""

let first_line s = match lines_of s with l :: _ -> l | [] -> ""

let result_summary name input (r : Types.tool_result) =
  let content_lines = lines_of r.content in
  if r.content = Types.cancelled_content then "cancelled"
  else match name with
    | "bash" ->
        (* the content ends in its trailer: "exit=<n>" or "killed after …",
           preceded by the output (newline-terminated when non-empty) *)
        (match List.rev content_lines with
         | last :: _ when Util.starts_with ~prefix:"killed after" last -> last
         | last :: _ when Util.starts_with ~prefix:"exit=" last ->
             Printf.sprintf "%s · %d lines" last (count_lines (before_last_line r.content))
         | _ -> "error: " ^ clip (first_line r.content))
    | _ when r.is_error -> "error: " ^ clip (first_line r.content)
    | "read" ->
        (* a "<path>:<from>-<to> (of <n>)" header, then the file's lines *)
        Printf.sprintf "%d lines" (count_lines (after_first_line r.content))
    | "write" -> Printf.sprintf "%d bytes" (String.length (get "content" input))
    | "grep" ->
        (match count (fun l -> l <> "") content_lines with
         | 0 -> "no matches"
         | k -> Printf.sprintf "%d matches" k)
    | "read_history" ->
        (* expand: one entry; otherwise one "[<index>] …" line per entry *)
        if field "expand_index" input <> None then "1 entries"
        else Printf.sprintf "%d entries"
               (count (fun l -> Util.starts_with ~prefix:"[" l) content_lines)
    | _ -> "ok"

(* Transcript lines (SPEC → Transcript format, Colors). *)
let tool_call_line s = "  " ^ sgr "33" ("⊙ " ^ s)
let result_line summary =
  "    " ^ sgr (if Util.starts_with ~prefix:"error: " summary then "31" else "90") ("→ " ^ summary)
let delegate_line s = "  " ^ sgr "35" ("∘ " ^ s)
let error_line msg = sgr "31" ("error: " ^ msg)
let cancelled_line () = sgr "33" "[cancelled]"

(* The "[agent] " prefix opens each assistant text block, so it waits for
   the first non-blank token of a round: a round with no text prints none. *)
let pending_prefix = ref None
(* One flag per open delegate call: did its sub-agent start? A refused
   delegate ends with "    → error: …", a started one with "∘ delegate → …". *)
let delegates = ref []

let on_text s =
  match !pending_prefix with
  | None -> emit s
  | Some agent ->
      let i = ref 0 in
      while !i < String.length s && List.mem s.[!i] [ ' '; '\n'; '\r'; '\t' ] do incr i done;
      if !i < String.length s then begin
        pending_prefix := None;
        fresh_line ();
        emit (agent_label agent ^ " ");
        emit (String.sub s !i (String.length s - !i))
      end

(* Tool output is never echoed: a tool shows its call line and result line. *)
let callbacks () : Runtime.callbacks = {
  on_round_start = (fun k -> pending_prefix := Some k);
  on_text;
  on_tool_start = (fun name input ->
    match name with
    | "delegate" ->
        delegates := ref false :: !delegates;
        let brief = Util.take_chars 60 (one_line (get "brief" input)) in
        line (delegate_line (Printf.sprintf "delegate(%s, \"%s\")" (get "agent" input) brief))
    | _ -> line (tool_call_line (Printf.sprintf "%s(%s)" name (arg_summary name input))));
  on_delegate_start = (fun () ->
    match !delegates with started :: _ -> started := true | [] -> ());
  on_tool_end = (fun name input r ->
    let started = match name, !delegates with
      | "delegate", d :: rest -> delegates := rest; !d
      | _ -> false in
    if not started then line (result_line (result_summary name input r))
    else if r.content = Types.cancelled_content then line (delegate_line "delegate → cancelled")
    else if r.is_error then
      line (delegate_line ("delegate → error: " ^ clip (first_line r.content)))
    else line (delegate_line (Printf.sprintf "delegate → %d chars" (Util.utf8_length r.content))));
  cancel;
}

(* ---- status line ---- *)

(* SPEC → Session shape: 999, 1k, 1.2k, 12.3k, 1M, 1.5M; half rounds up.
   Integer tenths, so 1250 → 1.3k exactly. *)
let human n =
  let scaled div suffix =
    let tenths = (n * 10 + div / 2) / div in
    if tenths mod 10 = 0 then Printf.sprintf "%d%s" (tenths / 10) suffix
    else Printf.sprintf "%d.%d%s" (tenths / 10) (tenths mod 10) suffix in
  if n < 1_000 then string_of_int n
  else if n < 1_000_000 then scaled 1_000 "k"
  else scaled 1_000_000 "M"

(* <used> = in + out of the active agent's latest assistant message. *)
let status_line ~cwd ~(spec : Agent.spec) ~(usage : Types.usage) =
  sgr "90" (Printf.sprintf "%s · %s · %s · %s/%s"
    (Util.home_shorten cwd) (Config.agent_kind_to_string spec.kind) spec.model
    (human (usage.input_tokens + usage.output_tokens)) (human (Config.context_window ())))

(* ---- resume: replay the log in the transcript format ---- *)

let replay (s : Session.t) =
  let open Yojson.Safe.Util in
  let cb = callbacks () in
  let str k j = match member k j with `String v -> v | _ -> "" in
  let calls = Hashtbl.create 16 in
  List.iter (fun j ->
    match str "type" j, Config.agent_kind_of_string (str "agent" j) with
    | "message", Some agent ->
        let texts = List.filter_map (fun b ->
          if str "type" b = "text" then Some (str "text" b) else None)
          (try to_list (member "content" j) with _ -> []) in
        let text = String.concat "" texts in
        (* a sub-agent's user message is its brief, already shown as delegate(…) *)
        if str "role" j = "user" then begin
          if str "agent" j = s.agent then begin
            fresh_line (); emit (prompt () ^ one_line text ^ "\n")
          end
        end else begin
          cb.on_round_start agent;
          on_text text;
          if str "stop_reason" j = "cancelled" then line (cancelled_line ())
        end
    | "tool_use", _ ->
        let name = str "name" j and input = member "input" j in
        Hashtbl.replace calls (str "call_id" j) (name, input);
        cb.on_tool_start name input
    | "delegate_start", _ -> cb.on_delegate_start ()
    | "tool_result", _ ->
        (match Hashtbl.find_opt calls (str "call_id" j) with
         | Some (name, input) ->
             cb.on_tool_end name input
               { Types.content = str "content" j;
                 is_error = (match member "is_error" j with `Bool b -> b | _ -> false);
                 truncated = false; original_bytes = 0 }
         | None -> ())
    | _ -> ()) (Session.load_entries s);
  fresh_line ();
  delegates := []

(* ---- the loop ---- *)

let help = "/help\n/exit\n/quit\n"

let run ~(session : Session.t option) ~(spec : Agent.spec) ~cwd =
  install_sigint ();
  let session = ref session in
  let usage () = match !session with
    | Some s -> Session.last_usage ~agent:spec.kind s
    | None -> Types.zero_usage in
  let status () = status_line ~cwd ~spec ~usage:(usage ()) in
  let bye () = fresh_line (); exit 0 in
  (* The line editor when both ends are terminals; plain lines otherwise. *)
  let read_line =
    if Unix.isatty Unix.stdin && Unix.isatty Unix.stdout then begin
      let ed = Line_editor.create ~prompt:(prompt ()) ~status in
      fun () -> Line_editor.read ed
    end else fun () ->
      out (prompt ());
      match input_line stdin with
      | exception End_of_file -> Line_editor.Eof
      | input -> out (input ^ "\n"); Line_editor.Line (String.trim input)
  in
  let rec loop () =
    at_bol := true;
    match read_line () with
    | Line_editor.Eof -> out "\n"; exit 0
    | Line_editor.Line input ->
        (match input with
         | "" -> ()
         | "/exit" | "/quit" -> bye ()
         | "/help" -> emit help
         | cmd when cmd.[0] = '/' -> emit (Printf.sprintf "unknown command: %s  (try /help)\n" cmd)
         | text -> turn text; line (status ()));
        loop ()
  and turn text =
    (* the key check runs before the session or the user message is written *)
    (try Config.check_keys () with Config.Missing_key var ->
       Printf.eprintf "tinyagent: %s is not set\n%!" var; exit 2);
    let s = match !session with
      | Some s -> s
      | None ->
          let s = Session.create ~cwd ~agent:(Config.agent_kind_to_string spec.kind)
                    ~model:spec.model () in
          session := Some s; s in
    cancel := false;
    delegates := [];
    in_flight := true;
    let ending =
      match Runtime.user_turn s spec text (callbacks ()) with
      | stop -> Ok stop
      | exception Types.Provider_error msg -> Error msg
    in
    in_flight := false;
    match ending with
    | Ok Types.Cancelled -> line (cancelled_line ())
    | Ok (Types.End_turn | Types.Tool_use) -> fresh_line ()
    | Ok Types.Loop_cap -> line (error_line Runtime.loop_cap_message)
    | Ok stop ->
        fresh_line ();
        Printf.eprintf "tinyagent: turn ended with %s\n%!" (Types.stop_reason_to_string stop)
    | Error msg -> line (error_line msg)
  in
  line (status ());
  Option.iter replay !session;
  try loop () with Interrupted -> bye ()
