(* delegate(agent, brief) — hands off to a sub-agent that runs in-process.
   The actual sub-agent loop lives in Runtime; we invoke the callback
   set on the run_ctx. *)

let schema : Yojson.Safe.t = `Assoc [
  "type", `String "object";
  "properties", `Assoc [
    "agent", `Assoc [
      "type", `String "string";
      "description", `String "Target agent: explorer | planner | coder (not yourself)";
    ];
    "brief", `Assoc [
      "type", `String "string";
      "description", `String "Task description / question for the sub-agent.";
    ];
  ];
  "required", `List [ `String "agent"; `String "brief" ];
]

let run (ctx : Tool.run_ctx) (input : Yojson.Safe.t) : Types.tool_result =
  let open Yojson.Safe.Util in
  try
    let agent_s = member "agent" input |> to_string in
    let brief   = member "brief" input |> to_string in
    match Config.agent_kind_of_string agent_s with
    | None -> Types.err_result ("unknown agent: " ^ agent_s)
    | Some target when target = ctx.agent ->
        Types.err_result (Printf.sprintf "%s cannot delegate to itself" agent_s)
    | Some target ->
        (match ctx.run_delegate with
         | None -> Types.err_result "delegate unavailable here"
         | Some f ->
             let summary = f target brief in
             Types.ok_result summary)
  with
  | (Types.Provider_error _ | Config.Missing_key _) as e -> raise e   (* abort the turn *)
  | e -> Types.err_result (Printexc.to_string e)

let tool : Tool.t =
  { name = "delegate";
    description = "Hand off to another agent (explorer|planner|coder, never yourself). Returns its final text.";
    input_schema = schema;
    run }
