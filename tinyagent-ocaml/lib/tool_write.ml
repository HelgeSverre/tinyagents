(* write(path, content) — creates parent dirs, overwrites. *)

let schema : Yojson.Safe.t = `Assoc [
  "type", `String "object";
  "properties", `Assoc [
    "path",    `Assoc [ "type", `String "string";
                        "description", `String "File path to write." ];
    "content", `Assoc [ "type", `String "string";
                        "description", `String "Full file contents." ];
  ];
  "required", `List [ `String "path"; `String "content" ];
]

let run (_ctx : Tool.run_ctx) (input : Yojson.Safe.t) : Types.tool_result =
  let open Yojson.Safe.Util in
  try
    let path = member "path" input |> to_string in
    let content = member "content" input |> to_string in
    Util.write_whole_file path content;
    let n = String.length content in
    Types.ok_result (Printf.sprintf "wrote %d bytes to %s" n path)
  with
  | Yojson.Safe.Util.Type_error (msg, _) -> Types.err_result ("bad input: " ^ msg)
  | e -> Types.err_result (Printexc.to_string e)

let tool : Tool.t = {
  name = "write";
  description = "Write a file. Creates parent directories. Overwrites freely.";
  input_schema = schema;
  run;
}
