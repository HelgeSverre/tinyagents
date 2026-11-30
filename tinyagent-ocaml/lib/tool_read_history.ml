(* read_history(offset?, limit?, types?, role?, query?, expand_index?)
   Returns rendered summaries of older entries, or a single fully-expanded
   entry when `expand_index` is provided. Index is JSONL line number. *)

let schema : Yojson.Safe.t = `Assoc [
  "type", `String "object";
  "properties", `Assoc [
    "offset", `Assoc [ "type", `String "integer";
                       "description", `String "Entry index (0-based) where the scan starts." ];
    "limit",  `Assoc [ "type", `String "integer";
                       "description", `String "Max entries returned. Default 20." ];
    "types",  `Assoc [ "type", `String "array";
                       "items", `Assoc [ "type", `String "string" ];
                       "description", `String "Filter by entry type (message/tool_use/…)." ];
    "role",   `Assoc [ "type", `String "string";
                       "description", `String "Filter messages by role." ];
    "query",  `Assoc [ "type", `String "string";
                       "description", `String "Case-insensitive substring of the rendered entry." ];
    "expand_index", `Assoc [ "type", `String "integer";
                             "description", `String "Return full entry at this 0-based index." ];
  ];
]

(* Preview: newlines folded, 200 UTF-8 characters, "…" when cut. *)
let preview s =
  let s = String.map (function '\n' | '\r' | '\t' -> ' ' | c -> c) (String.trim s) in
  Util.truncate_chars 200 s

(* `[<index>] <ts> <type> <who>: <preview>` (SPEC → Tool semantics). <who>
   is agent/role for a message, agent/tool name for tool entries (a result
   takes the name of its call), from→to for delegations. *)
let render ~(names : (string, string) Hashtbl.t) (ix : int) (j : Yojson.Safe.t) : string =
  let open Yojson.Safe.Util in
  let str k = match member k j with `String v -> v | _ -> "" in
  let t = str "type" in
  let who, body = match t with
    | "message" ->
        let text = try
          member "content" j |> to_list
          |> List.filter_map (fun b ->
               match member "type" b with
               | `String "text" -> (match member "text" b with `String s -> Some s | _ -> None)
               | `String "tool_use" ->
                   (match member "name" b with `String n -> Some ("[" ^ n ^ " call]") | _ -> None)
               | _ -> None)
          |> String.concat " "
        with _ -> "" in
        (str "agent" ^ "/" ^ str "role", text)
    | "tool_use" ->
        (str "agent" ^ "/" ^ str "name",
         try Yojson.Safe.to_string (member "input" j) with _ -> "")
    | "tool_result" ->
        let name = Option.value ~default:"?" (Hashtbl.find_opt names (str "call_id")) in
        (str "agent" ^ "/" ^ name,
         (if (try member "is_error" j |> to_bool with _ -> false) then "[error] " else "")
         ^ str "content")
    | "delegate_start" -> (str "from" ^ "→" ^ str "to", str "brief")
    | "delegate_end" -> (str "from" ^ "→" ^ str "to", str "summary")
    | "session_start" -> (str "agent", "model=" ^ str "model" ^ " cwd=" ^ str "cwd")
    | _ -> ("", "")
  in
  Printf.sprintf "[%d] %s %s %s: %s" ix (str "ts") t who (preview body)

let contains_ci ~needle hay =
  let needle = String.lowercase_ascii needle and hay = String.lowercase_ascii hay in
  try ignore (Str.search_forward (Str.regexp_string needle) hay 0); true
  with Not_found -> false

let run (ctx : Tool.run_ctx) (input : Yojson.Safe.t) : Types.tool_result =
  let open Yojson.Safe.Util in
  let int_arg k = match member k input with `Int n -> Some n | _ -> None in
  try
    let raw = Session.load_raw ctx.session in
    let n = List.length raw in
    match int_arg "expand_index" with
    | Some idx ->
        (* the entry's full JSON line, verbatim *)
        (match List.nth_opt raw idx with
         | Some (line, _) when idx >= 0 -> Types.ok_result line
         | _ -> Types.err_result
                  (Printf.sprintf "no entry at index %d (entries 0..%d)" idx (n - 1)))
    | None ->
        let offset = max 0 (Option.value ~default:0 (int_arg "offset")) in
        let limit = max 0 (Option.value ~default:20 (int_arg "limit")) in
        let types = match member "types" input with
          | `List l -> Some (List.filter_map (function `String s -> Some s | _ -> None) l)
          | _ -> None in
        let role = match member "role" input with `String r when r <> "" -> Some r | _ -> None in
        let query = match member "query" input with `String q when q <> "" -> Some q | _ -> None in
        let names = Hashtbl.create 32 in
        let rec scan i acc taken = function
          | [] -> List.rev acc
          | _ when taken >= limit -> List.rev acc
          | (_, j) :: rest ->
              let str k = match member k j with `String v -> v | _ -> "" in
              if str "type" = "tool_use" then Hashtbl.replace names (str "call_id") (str "name");
              if i < offset then scan (i + 1) acc taken rest
              else
                let line = render ~names i j in
                let keep =
                  (match types with None -> true | Some ts -> List.mem (str "type") ts)
                  && (match role with None -> true | Some r -> str "role" = r)
                  && (match query with None -> true | Some q -> contains_ci ~needle:q line) in
                if keep then scan (i + 1) (line :: acc) (taken + 1) rest
                else scan (i + 1) acc taken rest
        in
        match scan 0 [] 0 raw with
        | [] -> Types.ok_result (Printf.sprintf "no matching entries (entries 0..%d)" (n - 1))
        | lines -> Types.ok_result (String.concat "\n" lines)
  with e -> Types.err_result (Printexc.to_string e)

let tool : Tool.t =
  { name = "read_history";
    description = "Read summaries of older session entries. Use expand_index for a single full entry.";
    input_schema = schema;
    run }
