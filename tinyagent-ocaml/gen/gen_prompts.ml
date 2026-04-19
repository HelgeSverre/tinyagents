(* Build-time generator: emits prompts.ml with prompt templates as string
   literals. Run as: gen_prompts <explorer.md> <planner.md> <coder.md> > prompts.ml
*)

let read_file p =
  let ic = open_in p in
  let n = in_channel_length ic in
  let s = really_input_string ic n in
  close_in ic; s

let escape s =
  let b = Buffer.create (String.length s + 8) in
  String.iter (fun c ->
    match c with
    | '\\' -> Buffer.add_string b "\\\\"
    | '"'  -> Buffer.add_string b "\\\""
    | '\n' -> Buffer.add_string b "\\n"
    | '\r' -> Buffer.add_string b "\\r"
    | '\t' -> Buffer.add_string b "\\t"
    | c when Char.code c < 32 ->
        Buffer.add_string b (Printf.sprintf "\\%03d" (Char.code c))
    | c -> Buffer.add_char b c
  ) s; Buffer.contents b

let () =
  let explorer = read_file Sys.argv.(1) in
  let planner  = read_file Sys.argv.(2) in
  let coder    = read_file Sys.argv.(3) in
  Printf.printf "(* Auto-generated. *)\n";
  Printf.printf "let explorer = \"%s\"\n" (escape explorer);
  Printf.printf "let planner  = \"%s\"\n" (escape planner);
  Printf.printf "let coder    = \"%s\"\n" (escape coder)
