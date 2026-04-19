(* read_history(offset?, limit?, types?, role?, query?, expand_index?)
   Returns rendered summaries of older entries, or a single fully-expanded
   entry when `expand_index` is provided. Index is JSONL line number. *)

let schema : Yojson.Safe.t = `Assoc [
  "type", `String "object";
  "properties", `Assoc [
    "offset", `Assoc [ "type", `String "integer" ];
    "limit",  `Assoc [ "type", `String "integer";
                       "description", `String "Default 20." ];
    "types",  `Assoc [ "type", `String "array";
                       "items", `Assoc [ "type", `String "string" ];
                       "description", `String "Filter by entry type (message/tool_use/…)." ];
    "role",   `Assoc [ "type", `String "string";
                       "description", `String "Filter messages by role." ];
    "query",  `Assoc [ "type", `String "string";
                       "description", `String "Substring match on rendered summary." ];
    "expand_index", `Assoc [ "type", `String "integer";
                             "description", `String "Return full entry at this 0-based index." ];
  ];
]

let summarize_entry (j : Yojson.Safe.t) : string =
  let open Yojson.Safe.Util in
  let t = try member "type" j |> to_string with _ -> "?" in
  match t with
  | "message" ->
      let role = try member "role" j |> to_string with _ -> "?" in
      let agent = try member "agent" j |> to_string with _ -> "?" in
      let text = try
        member "content" j
        |> to_list
        |> List.filter_map (fun b ->
             match Yojson.Safe.Util.member "type" b with
             | `String "text" ->
                 (try Some (Yojson.Safe.Util.member "text" b |> to_string)
                  with _ -> None)
             | _ -> None)
        |> String.concat " "
      with _ -> "" in
      Printf.sprintf "[msg %s/%s] %s" agent role (Util.truncate_preview text)
  | "tool_use" ->
      let name = try member "name" j |> to_string with _ -> "?" in
      let inp  = try Yojson.Safe.to_string (member "input" j) with _ -> "" in
      Printf.sprintf "[tool_use %s] %s" name (Util.truncate_preview inp)
  | "tool_result" ->
      let c = try member "content" j |> to_string with _ -> "" in
      let ie = try member "is_error" j |> to_bool with _ -> false in
      Printf.sprintf "[tool_result%s] %s"
        (if ie then "!err" else "") (Util.truncate_preview c)
  | "delegate_start" ->
      let to_ = try member "to" j |> to_string with _ -> "?" in
      let b = try member "brief" j |> to_string with _ -> "" in
      Printf.sprintf "[delegate → %s] %s" to_ (Util.truncate_preview b)
  | "delegate_end" ->
      let s = try member "summary" j |> to_string with _ -> "" in
      Printf.sprintf "[delegate_end] %s" (Util.truncate_preview s)
  | "session_start" ->
      let a = try member "agent" j |> to_string with _ -> "?" in
      Printf.sprintf "[session_start] agent=%s" a
  | other -> Printf.sprintf "[%s]" other

let run (ctx : Tool.run_ctx) (input : Yojson.Safe.t) : Types.tool_result =
  let open Yojson.Safe.Util in
  try
    let all = Session.load_entries ctx.session in
    let indexed = List.mapi (fun i j -> (i, j)) all in
    (match try Some (member "expand_index" input |> to_int) with _ -> None with
     | Some idx ->
         (match List.nth_opt indexed idx with
          | None -> Types.err_result (Printf.sprintf "no entry at index %d" idx)
          | Some (_, j) -> Types.ok_result (Yojson.Safe.pretty_to_string j))
     | None ->
         let offset = try member "offset" input |> to_int with _ -> 0 in
         let limit  = try member "limit"  input |> to_int with _ -> 20 in
         let types_filter =
           try Some (member "types" input |> to_list |> List.map to_string)
           with _ -> None in
         let role_filter = try Some (member "role" input |> to_string) with _ -> None in
         let query = try Some (member "query" input |> to_string) with _ -> None in
         let filtered = List.filter (fun (_, j) ->
           let t = try member "type" j |> to_string with _ -> "" in
           let keep_t = match types_filter with
             | None -> true
             | Some ts -> List.mem t ts in
           let keep_r = match role_filter with
             | None -> true
             | Some r -> (try member "role" j |> to_string = r with _ -> false) in
           let rendered = summarize_entry j in
           let keep_q = match query with
             | None -> true
             | Some q ->
                 try let _ = Str.search_forward (Str.regexp_string q) rendered 0 in true
                 with Not_found -> false in
           keep_t && keep_r && keep_q
         ) indexed in
         let window = filtered
           |> List.filteri (fun i _ -> i >= offset)
           |> (fun l -> List.filteri (fun i _ -> i < limit) l) in
         let rendered =
           List.map (fun (idx, j) -> Printf.sprintf "%d: %s" idx (summarize_entry j)) window
           |> String.concat "\n"
         in
         let header = Printf.sprintf "history: %d/%d entries after filter, showing %d\n"
           (List.length filtered) (List.length all) (List.length window) in
         Types.ok_result (header ^ rendered))
  with e -> Types.err_result (Printexc.to_string e)

let tool : Tool.t =
  { name = "read_history";
    description = "Read summaries of older session entries. Use expand_index for a single full entry.";
    input_schema = schema;
    run }
