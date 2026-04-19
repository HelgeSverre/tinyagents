(* Session JSONL append-only log + meta.json sidecar.
   Entry shapes exactly per SPEC. *)

type entry =
  | Session_start of { cwd : string; agent : string; model : string }
  | Msg of {
      role : string;
      agent : string;
      content : Yojson.Safe.t;      (* already-serialized list of content blocks *)
      usage : Types.usage option;
      stop_reason : string option;
    }
  | Tool_use of { call_id : string; name : string; input : Yojson.Safe.t; agent : string }
  | Tool_result of {
      call_id : string;
      is_error : bool;
      content : string;
      truncated : bool;
      original_bytes : int;
    }
  | Delegate_start of { from_ : string; to_ : string; brief : string }
  | Delegate_end of { parent_call_id : string; summary : string }

let entry_to_yojson (e : entry) : Yojson.Safe.t =
  let id = Util.ulid () in
  let ts = Util.iso_now () in
  let base = [ "id", `String id; "ts", `String ts ] in
  match e with
  | Session_start { cwd; agent; model } ->
      `Assoc (("type", `String "session_start") :: base @ [
        "cwd",   `String cwd;
        "agent", `String agent;
        "model", `String model;
      ])
  | Msg { role; agent; content; usage; stop_reason } ->
      let fields = [
        "type",    `String "message";
      ] @ base @ [
        "role",    `String role;
        "agent",   `String agent;
        "content", content;
      ] in
      let fields = match usage with
        | Some u -> fields @ [ "usage", Types.usage_to_yojson u ]
        | None -> fields in
      let fields = match stop_reason with
        | Some s -> fields @ [ "stop_reason", `String s ]
        | None -> fields in
      `Assoc fields
  | Tool_use { call_id; name; input; agent } ->
      `Assoc (("type", `String "tool_use") :: base @ [
        "call_id", `String call_id;
        "name",    `String name;
        "input",   input;
        "agent",   `String agent;
      ])
  | Tool_result { call_id; is_error; content; truncated; original_bytes } ->
      `Assoc (("type", `String "tool_result") :: base @ [
        "call_id",        `String call_id;
        "is_error",       `Bool is_error;
        "content",        `String content;
        "truncated",      `Bool truncated;
        "original_bytes", `Int original_bytes;
      ])
  | Delegate_start { from_; to_; brief } ->
      `Assoc (("type", `String "delegate_start") :: base @ [
        "from",  `String from_;
        "to",    `String to_;
        "brief", `String brief;
      ])
  | Delegate_end { parent_call_id; summary } ->
      `Assoc (("type", `String "delegate_end") :: base @ [
        "parent_call_id", `String parent_call_id;
        "summary",        `String summary;
      ])

(* -------- Session object -------- *)
type t = {
  id : string;
  path : string;
  meta_path : string;
  cwd : string;
  created_at : string;
  mutable updated_at : string;
  mutable last_agent : string;
  mutable last_model : string;
  mutable entry_count : int;
  mutable tokens : Types.usage;
}

let path_for id =
  Filename.concat (Util.sessions_dir ()) (id ^ ".jsonl")

let meta_path_for id =
  Filename.concat (Util.sessions_dir ()) (id ^ ".meta.json")

let tasks_dir_for id =
  Filename.concat (Util.sessions_dir ()) id

let write_meta (s : t) =
  let j : Yojson.Safe.t = `Assoc [
    "id",          `String s.id;
    "created_at",  `String s.created_at;
    "updated_at",  `String s.updated_at;
    "pwd",         `String s.cwd;
    "git_branch",  `String (Util.git_branch ());
    "last_agent",  `String s.last_agent;
    "last_model",  `String s.last_model;
    "entry_count", `Int s.entry_count;
    "tokens",      Types.usage_to_yojson s.tokens;
  ] in
  Util.write_whole_file s.meta_path (Yojson.Safe.pretty_to_string j ^ "\n")

let append (s : t) (e : entry) : unit =
  let j = entry_to_yojson e in
  let line = Yojson.Safe.to_string j in
  Util.append_line s.path line;
  s.entry_count <- s.entry_count + 1;
  s.updated_at <- Util.iso_now ();
  (match e with
   | Msg { role; agent; usage = Some u; _ } when role = "assistant" ->
       s.tokens <- {
         input_tokens  = s.tokens.input_tokens  + u.input_tokens;
         output_tokens = s.tokens.output_tokens + u.output_tokens;
         cache_read    = s.tokens.cache_read    + u.cache_read;
       };
       s.last_agent <- agent
   | Msg { agent; _ } -> s.last_agent <- agent
   | _ -> ());
  write_meta s

let create ~cwd ~agent ~model () : t =
  Util.mkdir_p (Util.sessions_dir ());
  let id = Util.ulid () in
  let now = Util.iso_now () in
  let s = {
    id;
    path = path_for id;
    meta_path = meta_path_for id;
    cwd;
    created_at = now;
    updated_at = now;
    last_agent = agent;
    last_model = model;
    entry_count = 0;
    tokens = Types.zero_usage;
  } in
  append s (Session_start { cwd; agent; model });
  s

let resume id : t option =
  let path = path_for id in
  let meta = meta_path_for id in
  if not (Sys.file_exists path) then None
  else
    let cwd, created_at, last_agent, last_model, entry_count, tokens =
      try
        let j = Yojson.Safe.from_file meta in
        let open Yojson.Safe.Util in
        let cwd = try member "pwd" j |> to_string with _ -> Sys.getcwd () in
        let c = try member "created_at" j |> to_string with _ -> Util.iso_now () in
        let la = try member "last_agent" j |> to_string with _ -> "coder" in
        let lm = try member "last_model" j |> to_string with _ -> Config.coder_model () in
        let n = try member "entry_count" j |> to_int with _ -> 0 in
        let tks =
          try
            let t = member "tokens" j in
            { Types.input_tokens  = (try member "in" t |> to_int with _ -> 0);
              output_tokens       = (try member "out" t |> to_int with _ -> 0);
              cache_read          = (try member "cache_read" t |> to_int with _ -> 0) }
          with _ -> Types.zero_usage
        in
        (cwd, c, la, lm, n, tks)
      with _ ->
        (Sys.getcwd (), Util.iso_now (), "coder", Config.coder_model (), 0, Types.zero_usage)
    in
    Some {
      id;
      path;
      meta_path = meta;
      cwd;
      created_at;
      updated_at = Util.iso_now ();
      last_agent;
      last_model;
      entry_count;
      tokens;
    }

(* Find most recent session file by mtime. *)
let find_last () : string option =
  let dir = Util.sessions_dir () in
  if not (Sys.file_exists dir) then None
  else
    let entries = Sys.readdir dir in
    let jsonls = Array.to_list entries
      |> List.filter (fun f -> Util.ends_with ~suffix:".jsonl" f)
      |> List.map (fun f ->
           let full = Filename.concat dir f in
           let mt = (Unix.stat full).st_mtime in
           (mt, Filename.chop_suffix f ".jsonl"))
      |> List.sort (fun (a,_) (b,_) -> compare b a)
    in
    match jsonls with
    | (_, id) :: _ -> Some id
    | [] -> None

(* Load all entries from a jsonl file as parsed JSON. *)
let load_entries (s : t) : Yojson.Safe.t list =
  if not (Sys.file_exists s.path) then []
  else
    Util.read_lines s.path
    |> List.filter_map (fun line ->
        if String.length line = 0 then None
        else try Some (Yojson.Safe.from_string line) with _ -> None)

(* Reconstruct message history (for resume / request building). Returns
   a list of messages in chronological order. *)
let reconstruct_messages (s : t) : Types.message list =
  let entries = load_entries s in
  let open Yojson.Safe.Util in
  List.filter_map (fun j ->
    try
      match member "type" j |> to_string with
      | "message" ->
          let role = member "role" j |> to_string |> Types.role_of_string in
          let agent_s = member "agent" j |> to_string in
          let agent = Option.value (Config.agent_kind_of_string agent_s) ~default:Coder in
          let blocks =
            member "content" j
            |> to_list
            |> List.map Types.content_block_of_yojson
          in
          Some { Types.role; content = blocks; agent }
      | "tool_use" ->
          let call_id = member "call_id" j |> to_string in
          let name = member "name" j |> to_string in
          let input = member "input" j in
          let agent_s = try member "agent" j |> to_string with _ -> "coder" in
          let agent = Option.value (Config.agent_kind_of_string agent_s) ~default:Coder in
          Some {
            Types.role = Assistant;
            agent;
            content = [ Types.mk_tool_use ~call_id ~name ~input ];
          }
      | "tool_result" ->
          let call_id = member "call_id" j |> to_string in
          let content = member "content" j |> to_string in
          let is_error = try member "is_error" j |> to_bool with _ -> false in
          Some {
            Types.role = User;
            agent = Coder;
            content = [ Types.mk_tool_result ~call_id ~content ~is_error ];
          }
      | _ -> None
    with _ -> None
  ) entries
