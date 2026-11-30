(* Top-level app — CLI parsing + dispatch to the REPL / headless modes.
   Exit codes (SPEC → Configuration): 0 success, 1 runtime failure,
   2 usage or configuration error. *)

type args = {
  agent : Config.agent_kind option;
  resume : string option;               (* id or "last" *)
  cwd : string option;
  debug_prompt : string option;
  prompt : string option;               (* --prompt: one headless turn, then exit *)
  help : bool;
}

let usage () =
  print_string {|tinyagent-ocaml — minimal AI coding agent

Usage: tinyagent-ocaml [options]

Options:
  --agent <explorer|planner|coder>   The session's agent (default: coder; fixed for its life)
  --resume <id|last>                 Resume a prior session (with --prompt: append one turn)
  --cwd <path>                       Working directory for a new session
  --prompt <text>                    Run one headless turn, print session path to stderr
  --debug-prompt <text>              One non-streaming request (coder); raw JSON to stderr
  -h, --help                         Show this help
|}

let die fmt = Printf.ksprintf (fun s -> prerr_endline ("tinyagent: " ^ s); exit 2) fmt

let parse_args argv =
  let rec go a = function
    | [] -> a
    | ("-h" | "--help") :: rest -> go { a with help = true } rest
    | "--agent" :: v :: rest ->
        (match Config.agent_kind_of_string v with
         | Some k -> go { a with agent = Some k } rest
         | None -> die "unknown agent: %s" v)
    | "--resume" :: v :: rest -> go { a with resume = Some v } rest
    | "--cwd" :: v :: rest -> go { a with cwd = Some v } rest
    | "--debug-prompt" :: v :: rest -> go { a with debug_prompt = Some v } rest
    | "--prompt" :: v :: rest -> go { a with prompt = Some v } rest
    | other :: _ -> die "unknown or incomplete argument: %s" other
  in
  go { agent = None; resume = None; cwd = None; debug_prompt = None; prompt = None; help = false }
    (List.tl (Array.to_list argv))

let check_keys ?agents () =
  try Config.check_keys ?agents () with Config.Missing_key var -> die "%s is not set" var

(* --resume: everything comes from the .jsonl; the session's cwd becomes ours
   when it still exists. *)
let resume_session id =
  let id = match id with
    | "last" -> (match Session.find_last () with Some id -> id | None -> die "no session to resume")
    | id -> id in
  match Session.resume id with
  | None -> die "no session %s" id
  | Some s ->
      (try Sys.chdir s.cwd with Sys_error _ ->
         Printf.eprintf "tinyagent: session cwd %s is gone; staying in %s\n%!" s.cwd (Sys.getcwd ()));
      s

(* One agent per session: a resumed session keeps its own agent, and
   naming a different one is a usage error. *)
let agent_for (a : args) (resumed : Session.t option) =
  match a.agent, resumed with
  | Some k, None -> k
  | None, None -> Config.Coder
  | requested, Some s ->
      match Config.agent_kind_of_string s.agent, requested with
      | Some k, Some r when r <> k ->
          die "session %s runs the %s agent; --agent %s cannot change it"
            s.id s.agent (Config.agent_kind_to_string r)
      | Some k, _ -> k
      | None, r -> Option.value ~default:Config.Coder r

(* --debug-prompt: one non-streaming request with the coder's prompt + tools.
   Writes no session file. *)
let debug_prompt text =
  let spec = Agent.coder_spec () in
  check_keys ~agents:[ Config.Coder ] ();
  let req : Types.request = {
    system = Agent.render_prompt spec ~cwd:(Sys.getcwd ()) ~manifest:"" ~task_md:"none";
    messages = [ { role = User; agent = Coder; content = [ Types.Text text ] } ];
    tools = Tool.to_wire spec.tools;
    model = spec.model;
  } in
  let resp = Provider.create_once spec.provider ~max_tokens:Config.debug_max_output_tokens req in
  prerr_endline resp.body;
  match Provider.error_message ~provider:spec.provider resp with
  | None -> exit 0
  | Some msg -> Printf.eprintf "tinyagent: %s\n" msg; exit 1

(* --prompt: exactly one headless turn. Keys are checked before the session
   file exists. Never touches the terminal. *)
let headless (a : args) text =
  check_keys ();
  let resumed = Option.map resume_session a.resume in
  let spec = Agent.spec_for (agent_for a resumed) in
  let session = match resumed with
    | Some s -> s
    | None -> Session.create ~cwd:(Sys.getcwd ())
                ~agent:(Config.agent_kind_to_string spec.kind) ~model:spec.model () in
  Printf.eprintf "session: %s\n%!" session.path;
  Repl.install_sigint ();
  Repl.in_flight := true;
  match Runtime.user_turn session spec text (Repl.callbacks ()) with
  | Types.End_turn -> Repl.fresh_line (); exit 0
  | Types.Cancelled -> Repl.line "[cancelled]"; exit 1
  | Types.Loop_cap -> Repl.line ("error: " ^ Runtime.loop_cap_message); exit 1
  | stop ->
      Repl.fresh_line ();
      Printf.eprintf "tinyagent: turn ended with %s\n" (Types.stop_reason_to_string stop);
      exit 1
  | exception Types.Provider_error msg ->
      Repl.line ("error: " ^ msg);
      exit 1

let interactive (a : args) =
  let resumed = Option.map resume_session a.resume in
  let spec = Agent.spec_for (agent_for a resumed) in
  Repl.run ~session:resumed ~spec ~cwd:(Sys.getcwd ())

let main () =
  Sys.set_signal Sys.sigpipe Sys.Signal_ignore;
  let a = parse_args Sys.argv in
  if a.help then (usage (); exit 0);
  (try Config.validate () with Config.Unknown_provider { var; value } ->
     die "unknown provider %S in %s (expected openai or anthropic)" value var);
  Option.iter (fun d -> try Sys.chdir d with Sys_error e -> die "--cwd: %s" e) a.cwd;
  match a.debug_prompt, a.prompt with
  | Some text, _ -> debug_prompt text
  | None, Some text -> headless a text
  | None, None -> interactive a
