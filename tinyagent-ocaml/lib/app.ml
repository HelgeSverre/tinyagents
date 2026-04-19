(* Top-level app — CLI parsing + dispatch to TUI / debug modes. *)

type args = {
  mutable agent : Config.agent_kind;
  mutable resume : string option;     (* id or "last" *)
  mutable cwd : string;
  mutable debug_prompt : string option;
  mutable help : bool;
  mutable non_tty_oneshot : string option;  (* testing: read a single prompt, run, exit *)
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
  print_endline "  --debug-prompt <text>              One-shot non-streaming call; dump raw JSON to stderr";
  print_endline "  --prompt <text>                    One-shot streaming run (non-TTY friendly)";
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

(* --- debug-prompt (step 2): non-streaming raw dump. --- *)
let do_debug_prompt text =
  let msgs : Types.message list = [
    { role = User; agent = Coder; content = [ Types.Text text ] }
  ] in
  let spec = Agent.coder_spec () in
  let fake_session : Session.t = {
    id = "debug"; path = "/dev/null"; meta_path = "/dev/null";
    cwd = Sys.getcwd (); created_at = Util.iso_now (); updated_at = Util.iso_now ();
    last_agent = "coder"; last_model = spec.model; entry_count = 0;
    tokens = Types.zero_usage;
  } in
  let sys = Agent.render_prompt spec ~session:fake_session ~manifest:"" ~task_md:"none" in
  let (status, body) = Anthropic.create_once
    ~system:sys ~messages:msgs ~tools:(Tool.to_wire spec.tools)
    ~model:spec.model ~max_tokens:1024
  in
  Printf.eprintf "HTTP %d\n" status;
  Printf.eprintf "%s\n" body;
  exit 0

(* --- non-TTY one-shot (for scripted tests) --- *)
let do_oneshot (a : args) text =
  let spec = Agent.spec_for a.agent in
  let session = match a.resume with
    | None -> Session.create ~cwd:a.cwd
                ~agent:(Config.agent_kind_to_string a.agent)
                ~model:spec.model ()
    | Some "last" ->
        (match Session.find_last () with
         | Some id ->
             (match Session.resume id with
              | Some s -> s
              | None -> failwith "no resumable session found")
         | None -> failwith "no prior sessions")
    | Some id ->
        (match Session.resume id with
         | Some s -> s | None -> failwith ("no session " ^ id))
  in
  let prior = Session.reconstruct_messages session in
  let cb : Runtime.callbacks = {
    on_text = (fun s -> print_string s; flush stdout);
    on_tool_start = (fun name input ->
      Printf.printf "\n[tool_use %s %s]\n" name
        (Util.truncate_preview ~max_bytes:120 (Yojson.Safe.to_string input));
      flush stdout);
    on_tool_end = (fun name r ->
      Printf.printf "\n[tool_end %s %s]\n" name
        (if r.is_error then "ERR" else "ok");
      flush stdout);
    on_agent_switch = (fun k ->
      Printf.printf "\n[agent=%s]\n" (Config.agent_kind_to_string k));
    on_status = (fun _ -> ());
    cancel = ref false;
  } in
  let _ = Runtime.user_turn session spec prior text cb in
  print_newline ();
  Printf.eprintf "\nsession: %s\n" session.id

(* --- full TUI session --- *)
let do_tui (a : args) =
  let spec = Agent.spec_for a.agent in
  let session = match a.resume with
    | None -> Session.create ~cwd:a.cwd
                ~agent:(Config.agent_kind_to_string a.agent)
                ~model:spec.model ()
    | Some "last" ->
        (match Session.find_last () with
         | Some id ->
             (match Session.resume id with
              | Some s -> s
              | None -> failwith "no resumable session")
         | None -> failwith "no prior sessions")
    | Some id ->
        (match Session.resume id with
         | Some s -> s | None -> failwith ("no session " ^ id))
  in
  let _ = a in
  Tui.run ~session ~start_agent:spec

let main () =
  let a = parse_args Sys.argv in
  if a.help then (usage (); exit 0);
  match a.debug_prompt with
  | Some text -> do_debug_prompt text
  | None ->
      (match a.non_tty_oneshot with
       | Some text -> do_oneshot a text
       | None -> do_tui a)
