(* Plain line-based REPL (SPEC → Terminal interaction): a status line printed
   once per turn, a prompt read with input_line, the reply streamed to
   stdout. No raw mode, no cursor movement. Also owns the transcript
   rendering that --prompt shares, and the SIGINT handling. *)

(* Color only when stdout is a TTY and NO_COLOR is unset or empty. *)
let color = lazy (Unix.isatty Unix.stdout && Util.env_nonempty "NO_COLOR" = None)
let dim s = if Lazy.force color then "\x1b[2m" ^ s ^ "\x1b[0m" else s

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

let result_summary name input (r : Types.tool_result) =
  let first_line () = match lines_of r.content with l :: _ -> l | [] -> "" in
  let content_lines = lines_of r.content in
  if r.content = Types.cancelled_content then "cancelled"
  else match name with
    | "bash" ->
        (* the content ends in its trailer: "exit=<n>" or "killed after …" *)
        (match List.rev content_lines with
         | last :: _ when Util.starts_with ~prefix:"killed after" last -> last
         | last :: output when Util.starts_with ~prefix:"exit=" last ->
             Printf.sprintf "%s · %d lines" last (List.length output)
         | _ -> "error: " ^ clip (first_line ()))
    | _ when r.is_error -> "error: " ^ clip (first_line ())
    | "read" ->
        (* a header line, then the selected lines *)
        Printf.sprintf "%d lines"
          (List.length (String.split_on_char '\n' r.content) - 1)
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

(* The "[agent] " prefix opens each assistant text block, so it waits for
   the first non-blank token of a round: a round with no text prints none. *)
let pending_prefix = ref None
(* One flag per open delegate call: did its sub-agent start? A refused
   delegate ends with "    → error: …", a started one with "∘ delegate → …". *)
let delegates = ref []
(* Streamed bash output is indented four spaces. *)
let output_bol = ref true

let on_text s =
  match !pending_prefix with
  | None -> emit s
  | Some agent ->
      let i = ref 0 in
      while !i < String.length s && List.mem s.[!i] [ ' '; '\n'; '\r'; '\t' ] do incr i done;
      if !i < String.length s then begin
        pending_prefix := None;
        fresh_line ();
        emit (Printf.sprintf "[%s] " (Config.agent_kind_to_string agent));
        emit (String.sub s !i (String.length s - !i))
      end

let on_tool_output s =
  let b = Buffer.create (String.length s + 8) in
  String.iter (fun c ->
    if !output_bol then Buffer.add_string b "    ";
    Buffer.add_char b c;
    output_bol := c = '\n') s;
  emit (dim (Buffer.contents b))

let callbacks () : Runtime.callbacks = {
  on_round_start = (fun k -> pending_prefix := Some k);
  on_text;
  on_tool_start = (fun name input ->
    output_bol := true;
    match name with
    | "delegate" ->
        delegates := ref false :: !delegates;
        let brief = Util.take_chars 60 (one_line (get "brief" input)) in
        line (dim (Printf.sprintf "  ∘ delegate(%s, \"%s\")" (get "agent" input) brief))
    | _ -> line (dim (Printf.sprintf "  ⊙ %s(%s)" name (arg_summary name input))));
  on_tool_output;
  on_delegate_start = (fun () ->
    match !delegates with started :: _ -> started := true | [] -> ());
  on_tool_end = (fun name input r ->
    let started = match name, !delegates with
      | "delegate", d :: rest -> delegates := rest; !d
      | _ -> false in
    if not started then line (dim ("    → " ^ result_summary name input r))
    else if r.content = Types.cancelled_content then line (dim "  ∘ delegate → cancelled")
    else if r.is_error then
      line (dim ("  ∘ delegate → error: " ^ clip (match lines_of r.content with l :: _ -> l | [] -> "")))
    else line (dim (Printf.sprintf "  ∘ delegate → %d chars" (Util.utf8_length r.content))));
  cancel;
}

(* ---- status line ---- *)

let human n =
  let compact x unit =
    if Float.is_integer x then Printf.sprintf "%.0f%s" x unit else Printf.sprintf "%.1f%s" x unit in
  if n >= 1_000_000 then compact (float_of_int n /. 1e6) "M"
  else if n >= 1_000 then compact (Float.round (float_of_int n /. 1e2) /. 10.) "k"
  else string_of_int n

(* <used> = in + out of the active agent's latest assistant message. *)
let status_line ~cwd ~(spec : Agent.spec) ~(usage : Types.usage) =
  Printf.sprintf "%s · %s · %s · %s/%s"
    (Util.home_shorten cwd) (Config.agent_kind_to_string spec.kind) spec.model
    (human (usage.input_tokens + usage.output_tokens)) (human (Config.context_window ()))

(* ---- the loop ---- *)

let help = "/help   list commands\n/exit   exit (same as Ctrl-D)\n/quit   exit\n"

let run ~(session : Session.t option) ~(spec : Agent.spec) ~cwd =
  install_sigint ();
  let session = ref session in
  let usage () = match !session with
    | Some s -> Session.last_usage ~agent:spec.kind s
    | None -> Types.zero_usage in
  let bye () = fresh_line (); exit 0 in
  let rec loop () =
    out (dim (status_line ~cwd ~spec ~usage:(usage ())) ^ "\n> ");
    at_bol := false;
    match input_line stdin with
    | exception End_of_file -> out "\n"; at_bol := true; bye ()
    | input ->
        (* a terminal echoes the line itself; piped input doesn't *)
        if not (Unix.isatty Unix.stdin) then out (input ^ "\n");
        at_bol := true;
        (match String.trim input with
         | "" -> ()
         | "/exit" | "/quit" -> bye ()
         | "/help" -> emit help
         | cmd when cmd.[0] = '/' -> emit (Printf.sprintf "unknown command: %s  (try /help)\n" cmd)
         | text -> turn text);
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
    | Ok Types.Cancelled -> line "[cancelled]"
    | Ok (Types.End_turn | Types.Tool_use) -> fresh_line ()
    | Ok Types.Loop_cap -> line ("error: " ^ Runtime.loop_cap_message)
    | Ok stop ->
        fresh_line ();
        Printf.eprintf "tinyagent: turn ended with %s\n%!" (Types.stop_reason_to_string stop)
    | Error msg -> line ("error: " ^ msg)
  in
  try loop () with Interrupted -> bye ()
