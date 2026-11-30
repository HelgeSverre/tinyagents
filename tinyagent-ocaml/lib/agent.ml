(* Per-agent specialization: provider + model + prompt template + toolset. *)

type spec = {
  kind : Config.agent_kind;
  provider : Config.provider;
  model : string;
  prompt_template : string;
  tools : Tool.registry;
}

(* Build registries from tool modules. Each agent gets a subset. *)
let all_tools : (string * Tool.t) list = [
  "bash",            Tool_bash.tool;
  "grep",            Tool_grep.tool;
  "read",            Tool_read.tool;
  "write",           Tool_write.tool;
  "read_history",    Tool_read_history.tool;
  "task_create",     Tool_tasks.create_tool;
  "task_update",     Tool_tasks.update_tool;
  "task_list",       Tool_tasks.list_tool;
  "task_get_active", Tool_tasks.get_active_tool;
  "delegate",        Tool_delegate.tool;
]

let pick names = List.filter (fun (n, _) -> List.mem n names) all_tools

let explorer_spec () : spec = {
  kind = Config.Explorer;
  provider = Config.provider_for Config.Explorer;
  model = Config.model_for Config.Explorer;
  prompt_template = Prompts.explorer;
  tools = pick [ "bash"; "grep"; "read"; "read_history" ];
}

let planner_spec () : spec = {
  kind = Config.Planner;
  provider = Config.provider_for Config.Planner;
  model = Config.model_for Config.Planner;
  prompt_template = Prompts.planner;
  tools = pick [ "grep"; "read"; "read_history";
                 "task_create"; "task_update"; "task_list"; "task_get_active";
                 "delegate" ];
}

let coder_spec () : spec = {
  kind = Config.Coder;
  provider = Config.provider_for Config.Coder;
  model = Config.model_for Config.Coder;
  prompt_template = Prompts.coder;
  tools = pick [ "bash"; "grep"; "read"; "write"; "read_history";
                 "task_create"; "task_update"; "task_list"; "task_get_active";
                 "delegate" ];
}

let spec_for = function
  | Config.Explorer -> explorer_spec ()
  | Config.Planner  -> planner_spec ()
  | Config.Coder    -> coder_spec ()

(* Render the system prompt by substituting template variables. *)
let render_prompt (s : spec) ~(cwd : string) ~(manifest : string) ~(task_md : string) : string =
  let branch = Option.value ~default:"no git branch" (Util.git_branch ()) in
  let tools_desc = Tool.render_list s.tools in
  s.prompt_template
  |> Util.replace_all ~sub:"{{pwd}}"        ~by:cwd
  |> Util.replace_all ~sub:"{{git_branch}}" ~by:branch
  |> Util.replace_all ~sub:"{{date}}"       ~by:(Util.iso_now ())
  |> Util.replace_all ~sub:"{{model}}"      ~by:s.model
  |> Util.replace_all ~sub:"{{tools}}"      ~by:tools_desc
  |> Util.replace_all ~sub:"{{task}}"       ~by:task_md
  |> Util.replace_all ~sub:"{{observations}}" ~by:""
  |> fun rendered ->
     if manifest = "" then rendered
     else rendered ^ "\n\n# History manifest\n" ^ manifest
