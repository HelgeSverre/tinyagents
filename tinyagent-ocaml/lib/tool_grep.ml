(* grep(pattern, path?, glob?, case_insensitive?) — shell out to `rg`,
   fall back to grep -R. *)

let schema : Yojson.Safe.t = `Assoc [
  "type", `String "object";
  "properties", `Assoc [
    "pattern",          `Assoc [ "type", `String "string";
                                 "description", `String "Regex pattern (rg-flavored)." ];
    "path",             `Assoc [ "type", `String "string";
                                 "description", `String "Path to search in (default .)." ];
    "glob",             `Assoc [ "type", `String "string";
                                 "description", `String "Glob filter, e.g. '*.ml'." ];
    "case_insensitive", `Assoc [ "type", `String "boolean"; ];
  ];
  "required", `List [ `String "pattern" ];
]

let have_rg () =
  try
    let ic = Unix.open_process_in "command -v rg 2>/dev/null" in
    let line = try input_line ic with End_of_file -> "" in
    let _ = Unix.close_process_in ic in
    line <> ""
  with _ -> false

let shell_quote s =
  "'" ^ Util.replace_all ~sub:"'" ~by:"'\\''" s ^ "'"

let run (_ctx : Tool.run_ctx) (input : Yojson.Safe.t) : Types.tool_result =
  let open Yojson.Safe.Util in
  try
    let pattern = member "pattern" input |> to_string in
    let path    = try member "path" input |> to_string with _ -> "." in
    let glob    = try Some (member "glob" input |> to_string) with _ -> None in
    let ci      = try member "case_insensitive" input |> to_bool with _ -> false in
    let cmd =
      if have_rg () then
        let args = ref [ "rg"; "--no-heading"; "--line-number"; "--color=never" ] in
        if ci then args := !args @ [ "-i" ];
        (match glob with
         | Some g -> args := !args @ [ "--glob"; g ]
         | None -> ());
        args := !args @ [ "--"; pattern; path ];
        String.concat " " (List.map shell_quote !args)
      else
        let flags = if ci then "-Rni" else "-Rn" in
        Printf.sprintf "grep %s %s %s" flags (shell_quote pattern) (shell_quote path)
    in
    let ic = Unix.open_process_in (cmd ^ " 2>&1") in
    let buf = Buffer.create 4096 in
    let chunk = Bytes.create 4096 in
    let rec loop total =
      let n = try Stdlib.input ic chunk 0 (Bytes.length chunk) with End_of_file -> 0 in
      if n = 0 then total
      else begin
        Buffer.add_subbytes buf chunk 0 n;
        if total + n > 100_000 then total + n
        else loop (total + n)
      end
    in
    let total = loop 0 in
    let _ = Unix.close_process_in ic in
    let out = Buffer.contents buf in
    let truncated = total > 100_000 in
    { content = out; is_error = false; truncated;
      original_bytes = String.length out }
  with
  | Yojson.Safe.Util.Type_error (msg, _) -> Types.err_result ("bad input: " ^ msg)
  | e -> Types.err_result (Printexc.to_string e)

let tool : Tool.t = {
  name = "grep";
  description = "Search file contents with ripgrep (falls back to grep -R). Respects .gitignore when rg is present.";
  input_schema = schema;
  run;
}
