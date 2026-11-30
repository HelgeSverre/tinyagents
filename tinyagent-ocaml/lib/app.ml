(* Top-level app — CLI parsing + dispatch to TUI / debug modes. *)

type args = {
  mutable agent : Config.agent_kind;
  mutable resume : string option;     (* id or "last" *)
  mutable cwd : string;
  mutable debug_prompt : string option;
  mutable help : bool;
  mutable non_tty_oneshot : string option;  (* --prompt: one headless turn, then exit *)
}

let default_args () : args = {
  agent = Config.Coder;
  resume = None;
  cwd = Sys.getcwd ();
  debug_prompt = None;
  help = false;
  non_tty_oneshot = None;
}

let usage () =
  print_endline "tinyagent-ocaml — minimal AI coding agent";
  print_endline "";
  print_endline "Usage: tinyagent-ocaml [options]";
  print_endline "";
  print_endline "Options:";
  print_endline "  --agent <explorer|planner|coder>   Start in a specific agent (default: coder)";
  print_endline "  --resume <id|last>                 Resume a prior session";
  print_endline "  --cwd <path>                       Set working directory";
  print_endline "  --debug-prompt <text>              One non-streaming request (coder's provider); raw JSON to stderr";
  print_endline "  --prompt <text>                    Run one headless turn, print session path to stderr";
  print_endline "  -h, --help                         Show this help"

let parse_args argv =
  let a = default_args () in
  let i = ref 1 in
  let n = Array.length argv in
  while !i < n do
    let arg = argv.(!i) in
    (match arg with
     | "--agent" when !i + 1 < n ->
         incr i;
         (match Config.agent_kind_of_string argv.(!i) with
          | Some k -> a.agent <- k
          | None -> Printf.eprintf "unknown agent: %s\n" argv.(!i); exit 2)
     | "--resume" when !i + 1 < n ->
         incr i; a.resume <- Some argv.(!i)
     | "--cwd" when !i + 1 < n ->
         incr i; a.cwd <- argv.(!i)
     | "--debug-prompt" when !i + 1 < n ->
         incr i; a.debug_prompt <- Some argv.(!i)
     | "--prompt" when !i + 1 < n ->
         incr i; a.non_tty_oneshot <- Some argv.(!i)
     | "-h" | "--help" -> a.help <- true
     | other ->
         Printf.eprintf "unknown arg: %s\n" other; exit 2);
    incr i
  done;
  a

let session_for (a : args) (spec : Agent.spec) : Session.t =
  let resume id =
    match Session.resume id with Some s -> s | None -> failwith ("no session " ^ id) in
  match a.resume with
  | None -> Session.create ~cwd:a.cwd ~agent:(Config.agent_kind_to_string a.agent)
              ~model:spec.model ()
  | Some "last" ->
      (match Session.find_last () with
       | Some id -> resume id
       | None -> failwith "no prior sessions")
  | Some id -> resume id

let missing_key var =
  Printf.eprintf "tinyagent: %s is not set\n" var;
  exit 2

(* --- debug-prompt: one non-streaming request to the coder's provider. --- *)
let do_debug_prompt text =
  let spec = Agent.coder_spec () in
  let fake_session : Session.t = {
    id = "debug"; path = "/dev/null"; meta_path = "/dev/null";
    cwd = Sys.getcwd (); created_at = Util.iso_now (); updated_at = Util.iso_now ();
    last_agent = "coder"; last_model = spec.model; entry_count = 0;
    tokens = Types.zero_usage;
  } in
  let req : Types.request = {
    system = Agent.render_prompt spec ~session:fake_session ~manifest:"" ~task_md:"none";
    messages = [ { role = User; agent = Coder; content = [ Types.Text text ] } ];
    tools = Tool.to_wire spec.tools;
    model = spec.model;
  } in
  match Provider.create_once spec.provider req with
  | exception Config.Missing_key var -> missing_key var
  | resp ->
      prerr_endline resp.body;
      (match Provider.error_message resp with
       | None -> exit 0
       | Some msg -> Printf.eprintf "tinyagent: %s\n" msg; exit 1)

(* --- --prompt: exactly one headless turn through the full agent loop. --- *)
let do_oneshot (a : args) text =
  let spec = Agent.spec_for a.agent in
  let session = session_for a spec in
  Printf.eprintf "session: %s\n%!" session.path;
  let prior = Session.reconstruct_messages session in
  let cb : Runtime.callbacks = {
    on_text = (fun s -> print_string s; flush stdout);
    on_tool_start = (fun name input ->
      Printf.printf "\n[tool_use %s %s]\n%!" name
        (Util.truncate_preview ~max_bytes:120 (Yojson.Safe.to_string input)));
    on_tool_end = (fun name r ->
      Printf.printf "[tool_end %s %s]\n%!" name (if r.is_error then "ERR" else "ok"));
    on_agent_switch = (fun k ->
      Printf.printf "\n[agent=%s]\n%!" (Config.agent_kind_to_string k));
    on_status = ignore;
    cancel = ref false;
  } in
  match Runtime.user_turn session spec prior text cb with
  | Types.End_turn -> print_newline (); exit 0
  | stop ->
      Printf.eprintf "\ntinyagent: turn ended with %s\n" (Types.stop_reason_to_string stop);
      exit 1
  | exception Config.Missing_key var -> missing_key var
  | exception Types.Provider_error msg ->
      Printf.eprintf "\ntinyagent: %s\n" msg;
      exit 1

(* --- full TUI session --- *)
let do_tui (a : args) =
  let spec = Agent.spec_for a.agent in
  Tui.run ~session:(session_for a spec) ~start_agent:spec

let main () =
  let a = parse_args Sys.argv in
  if a.help then (usage (); exit 0);
  (try Config.validate () with Config.Unknown_provider p ->
     Printf.eprintf "tinyagent: unknown provider %S (expected openai or anthropic)\n" p;
     exit 2);
  match a.debug_prompt, a.non_tty_oneshot with
  | Some text, _ -> do_debug_prompt text
  | None, Some text -> do_oneshot a text
  | None, None -> do_tui a
