(* task_create / task_update / task_list / task_get_active. *)

let task_create_schema : Yojson.Safe.t = `Assoc [
  "type", `String "object";
  "properties", `Assoc [
    "title", `Assoc [ "type", `String "string" ];
    "items", `Assoc [ "type", `String "array";
                      "items", `Assoc [ "type", `String "string" ] ];
  ];
  "required", `List [ `String "title"; `String "items" ];
]

let task_update_schema : Yojson.Safe.t = `Assoc [
  "type", `String "object";
  "properties", `Assoc [
    "id",     `Assoc [ "type", `String "string";
                       "description", `String "Item id like t1, t2 …" ];
    "status", `Assoc [ "type", `String "string";
                       "description", `String "pending|in_progress|done|skipped" ];
    "text",   `Assoc [ "type", `String "string";
                       "description", `String "Optional: replace item text." ];
  ];
  "required", `List [ `String "id" ];
]

let task_list_schema : Yojson.Safe.t = `Assoc [
  "type", `String "object";
  "properties", `Assoc [];
]

let task_get_active_schema = task_list_schema

let create (ctx : Tool.run_ctx) (input : Yojson.Safe.t) : Types.tool_result =
  let open Yojson.Safe.Util in
  try
    let title = member "title" input |> to_string in
    let items = member "items" input |> to_list |> List.map to_string in
    let t = Tasks.create ~session_id:ctx.session.id ~title ~items in
    Types.ok_result (Printf.sprintf "task list created (%s, %d items)"
      t.id (List.length t.items))
  with e -> Types.err_result (Printexc.to_string e)

let update (ctx : Tool.run_ctx) (input : Yojson.Safe.t) : Types.tool_result =
  let open Yojson.Safe.Util in
  try
    let id = member "id" input |> to_string in
    match Tasks.find_active ctx.session.id with
    | None -> Types.err_result "no active task list"
    | Some t ->
        let new_status =
          try Some (member "status" input |> to_string) with _ -> None in
        let new_text =
          try Some (member "text" input |> to_string) with _ -> None in
        let found = ref false in
        let items' = List.map (fun (it : Tasks.item) ->
          if it.item_id = id then begin
            found := true;
            let item_status = match new_status with
              | Some s -> Tasks.status_of_string s
                          |> Option.value ~default:it.item_status
              | None -> it.item_status in
            let item_text = Option.value new_text ~default:it.item_text in
            { it with item_status; item_text }
          end else it
        ) t.items in
        if not !found then Types.err_result ("no such item: " ^ id)
        else begin
          let t' = { t with items = items'; updated_at = Util.iso_now () } in
          Tasks.write t';
          Types.ok_result (Printf.sprintf "updated %s" id)
        end
  with e -> Types.err_result (Printexc.to_string e)

let list (ctx : Tool.run_ctx) (_input : Yojson.Safe.t) : Types.tool_result =
  match Tasks.find_active ctx.session.id with
  | None -> Types.ok_result "no active task list"
  | Some t -> Types.ok_result (Tasks.render_markdown t)

let get_active (ctx : Tool.run_ctx) (_input : Yojson.Safe.t) : Types.tool_result =
  match Tasks.find_active ctx.session.id with
  | None -> Types.ok_result "null"
  | Some t ->
      (* the file verbatim *)
      (try Types.ok_result (Util.read_whole_file t.file_path)
       with Sys_error e -> Types.err_result e)

let create_tool : Tool.t =
  { name = "task_create";
    description = "Create a new task list for this session. Archives any prior list.";
    input_schema = task_create_schema;
    run = create }

let update_tool : Tool.t =
  { name = "task_update";
    description = "Update the status or text of a task item.";
    input_schema = task_update_schema;
    run = update }

let list_tool : Tool.t =
  { name = "task_list";
    description = "Show the active task list as markdown.";
    input_schema = task_list_schema;
    run = list }

let get_active_tool : Tool.t =
  { name = "task_get_active";
    description = "Return the active task file's JSON verbatim, or null.";
    input_schema = task_get_active_schema;
    run = get_active }
