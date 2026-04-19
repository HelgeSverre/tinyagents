(* read(path, offset?, limit?) — line-based. *)

let schema : Yojson.Safe.t = `Assoc [
  "type", `String "object";
  "properties", `Assoc [
    "path", `Assoc [
      "type", `String "string";
      "description", `String "Absolute or relative file path."
    ];
    "offset", `Assoc [
      "type", `String "integer";
      "description", `String "1-indexed line to start from."
    ];
    "limit", `Assoc [
      "type", `String "integer";
      "description", `String "Max number of lines to return (default 2000)."
    ];
  ];
  "required", `List [ `String "path" ];
]

let is_probably_binary s =
  let n = min (String.length s) 8192 in
  let bad = ref 0 in
  for i = 0 to n - 1 do
    let c = Char.code s.[i] in
    if c = 0 then incr bad
    else if c < 9 || (c > 13 && c < 32) then incr bad
  done;
  !bad > 0

let run (_ctx : Tool.run_ctx) (input : Yojson.Safe.t) : Types.tool_result =
  let open Yojson.Safe.Util in
  try
    let path = member "path" input |> to_string in
    let offset = try member "offset" input |> to_int with _ -> 1 in
    let limit  = try member "limit"  input |> to_int with _ -> 2000 in
    if not (Sys.file_exists path) then
      Types.err_result (Printf.sprintf "file not found: %s" path)
    else if Sys.is_directory path then
      Types.err_result (Printf.sprintf "is a directory: %s" path)
    else
      let data = Util.read_whole_file path in
      if is_probably_binary data then
        Types.err_result (Printf.sprintf "binary file rejected: %s" path)
      else
        let lines = String.split_on_char '\n' data in
        let total = List.length lines in
        let skip = max 0 (offset - 1) in
        let selected = lines
          |> List.filteri (fun i _ -> i >= skip)
          |> (fun l -> List.filteri (fun i _ -> i < limit) l)
        in
        let body = String.concat "\n" selected in
        let orig = String.length body in
        let truncated = (skip + List.length selected) < total in
        let header = Printf.sprintf "%s:%d-%d (of %d)\n"
          path (skip + 1) (skip + List.length selected) total in
        { content = header ^ body; is_error = false;
          truncated; original_bytes = orig }
  with
  | Yojson.Safe.Util.Type_error (msg, _) -> Types.err_result ("bad input: " ^ msg)
  | e -> Types.err_result (Printexc.to_string e)

let tool : Tool.t = {
  name = "read";
  description = "Read a text file. Returns the requested line range.";
  input_schema = schema;
  run;
}
