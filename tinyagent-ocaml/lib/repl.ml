(* Plain line-based REPL (SPEC → Terminal interaction): a status line printed
   once per turn, a prompt read with input_line, the reply streamed to
   stdout. No raw mode, no cursor movement. Also owns the inline rendering
   that --prompt shares, and the SIGINT handling. *)

(* Color only when stdout is a TTY and NO_COLOR is unset or empty. *)
let color = lazy (Unix.isatty Unix.stdout && Util.env_nonempty "NO_COLOR" = None)
let dim s = if Lazy.force color then "\x1b[2m" ^ s ^ "\x1b[0m" else s

let out s = print_string s; flush stdout

(* Track the cursor column just enough to start tool lines on a fresh line. *)
let at_bol = ref true
let emit s = if s <> "" then (out s; at_bol := s.[String.length s - 1] = '\n')
let fresh_line () = if not !at_bol then emit "\n"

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

(* ---- inline rendering, shared with --prompt ---- *)

let preview name (input : Yojson.Safe.t) =
  let s = match name, input with
    | "bash", `Assoc l -> (match List.assoc_opt "command" l with Some (`String c) -> c | _ -> "")
    | _ -> Yojson.Safe.to_string input in
  Util.truncate_preview ~max_bytes:120 (String.map (function '\n' -> ' ' | c -> c) s)

let summary (r : Types.tool_result) =
  let lines = String.split_on_char '\n' (String.trim r.content) in
  let pick = if r.is_error then List.nth_opt lines (List.length lines - 1)
             else match lines with [ l ] -> Some l
                                 | _ -> Some (Printf.sprintf "%d lines" (List.length lines)) in
  Util.truncate_preview ~max_bytes:120 (Option.value ~default:"" pick)

let callbacks () : Runtime.callbacks = {
  on_text = emit;
  on_tool_start = (fun name input ->
    fresh_line ();
    emit (dim (Printf.sprintf "  ⊙ %s(%s)\n" name (preview name input))));
  on_tool_output = (fun s -> emit (dim s));
  on_tool_end = (fun name r ->
    fresh_line ();
    let last = match name with
      | "bash" -> (match List.rev (String.split_on_char '\n' (String.trim r.content)) with
                   | l :: _ -> l | [] -> "")
      | _ -> summary r in
    emit (dim (Printf.sprintf "  → %s%s\n" (if r.is_error then "error: " else "") last)));
  on_agent_switch = (fun k ->
    fresh_line ();
    emit (dim (Printf.sprintf "[%s] " (Config.agent_kind_to_string k))));
  cancel;
}

(* ---- status line ---- *)

let human n =
  if n >= 1_000_000 then
    let m = float_of_int n /. 1e6 in
    if Float.is_integer m then Printf.sprintf "%.0fM" m else Printf.sprintf "%.1fM" m
  else if n >= 1_000 then Printf.sprintf "%.1fk" (float_of_int n /. 1e3)
  else string_of_int n

let status_line ~cwd ~(spec : Agent.spec) ~(usage : Types.usage) =
  let used = usage.input_tokens + usage.cache_read + usage.output_tokens in
  Printf.sprintf "%s · %s · %s · %s/%s"
    (Util.home_shorten cwd) (Config.agent_kind_to_string spec.kind) spec.model
    (human used) (human (Config.context_window ()))

(* ---- replay on --resume ---- *)

let replay (msgs : Types.message list) =
  List.iter (fun (m : Types.message) ->
    List.iter (fun (b : Types.content_block) ->
      match m.role, b with
      | User, Text s -> emit (Printf.sprintf "> %s\n" s)
      | Assistant, Text s ->
          emit (dim (Printf.sprintf "[%s] " (Config.agent_kind_to_string m.agent)));
          emit s; fresh_line ()
      | Assistant, Tool_use { name; input; _ } ->
          emit (dim (Printf.sprintf "  ⊙ %s(%s)\n" name (preview name input)))
      | _ -> ()) m.content) msgs

(* ---- the loop ---- *)

let run ~(session : Session.t option) ~(spec : Agent.spec) ~cwd =
  install_sigint ();
  let session = ref session in
  Option.iter (fun s -> replay (Session.reconstruct_messages ~agent:spec.kind s)) !session;
  let usage () = match !session with Some s -> s.Session.last_usage | None -> Types.zero_usage in
  let bye () = fresh_line (); exit 0 in
  let rec loop () =
    out (dim (status_line ~cwd ~spec ~usage:(usage ())) ^ "\n> ");
    at_bol := false;
    match input_line stdin with
    | exception End_of_file -> out "\n"; at_bol := true; bye ()
    | line ->
        (* a terminal echoes the line itself; piped input doesn't *)
        if not (Unix.isatty Unix.stdin) then out (line ^ "\n");
        at_bol := true;
        (match String.trim line with
         | "" -> ()
         | "/exit" | "/quit" -> bye ()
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
    let prior = Session.reconstruct_messages ~agent:spec.kind s in
    cancel := false;
    in_flight := true;
    let ending =
      match Runtime.user_turn s spec prior text (callbacks ()) with
      | stop -> Ok stop
      | exception Types.Provider_error msg -> Error msg
    in
    in_flight := false;
    fresh_line ();
    match ending with
    | Ok Types.Cancelled -> emit "[cancelled]\n"
    | Ok (Types.End_turn | Types.Tool_use) -> ()
    | Ok stop -> emit (Printf.sprintf "[turn ended: %s]\n" (Types.stop_reason_to_string stop))
    | Error msg -> emit (Printf.sprintf "[error: %s]\n" msg)
  in
  try loop () with Interrupted -> bye ()
