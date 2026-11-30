(* Tool type + registry. *)

type run_ctx = {
  session  : Session.t;
  agent    : Config.agent_kind;
  (* Callback invoked when a tool *within* a turn triggers a delegate.
     For `delegate`, this is set by Runtime. Other tools leave it alone. *)
  run_delegate : (Config.agent_kind -> string -> Types.tool_result) option;
  (* Tool output as it is produced (bash streams through this). *)
  on_stream : (string -> unit);
  (* Set by the SIGINT handler: abort and kill the process group. *)
  cancel : bool ref;
}

type t = {
  name : string;
  description : string;
  input_schema : Yojson.Safe.t;
  run : run_ctx -> Yojson.Safe.t -> Types.tool_result;
}

(* Registry is a simple assoc. *)
type registry = (string * t) list

let find r name = List.assoc_opt name r

let names r = List.map fst r

let to_wire r : (string * string * Yojson.Safe.t) list =
  List.map (fun (_, (t : t)) -> (t.name, t.description, t.input_schema)) r

(* Render as bullet list for prompt templates. *)
let render_list r =
  List.map (fun (_, (t : t)) -> Printf.sprintf "- `%s` — %s" t.name t.description) r
  |> String.concat "\n"
