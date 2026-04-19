(* tinyagent — small utilities. Keep this lean. *)

(* RFC3339 UTC timestamp, second precision. *)
let iso_now () =
  let t = Unix.gettimeofday () in
  let tm = Unix.gmtime t in
  Printf.sprintf "%04d-%02d-%02dT%02d:%02d:%02dZ"
    (tm.tm_year + 1900) (tm.tm_mon + 1) tm.tm_mday
    tm.tm_hour tm.tm_min tm.tm_sec

(* Crockford-style base32, lowercase variant. *)
let base32_alphabet = "0123456789abcdefghjkmnpqrstvwxyz"

(* Hand-rolled ULID-ish id: 10 chars of time (ms) + 16 chars of randomness.
   Not a canonical ULID but monotonic-ish and filesystem friendly. *)
let ulid () =
  let ms = Int64.of_float (Unix.gettimeofday () *. 1000.0) in
  let buf = Buffer.create 26 in
  let time_part = Bytes.create 10 in
  let v = ref ms in
  for i = 9 downto 0 do
    let idx = Int64.to_int (Int64.rem !v 32L) in
    Bytes.set time_part i base32_alphabet.[idx];
    v := Int64.div !v 32L
  done;
  Buffer.add_string buf (Bytes.to_string time_part);
  (* 16 random chars using Random (seeded from /dev/urandom). *)
  (try
    let ic = open_in_bin "/dev/urandom" in
    let b = Bytes.create 10 in
    really_input ic b 0 10;
    close_in ic;
    Random.self_init ();
    let rng_seed = ref 0 in
    Bytes.iter (fun c -> rng_seed := !rng_seed lxor (Char.code c)) b;
    Random.init (!rng_seed lxor (Int64.to_int ms))
  with _ -> Random.self_init ());
  for _ = 1 to 16 do
    Buffer.add_char buf base32_alphabet.[Random.int 32]
  done;
  Buffer.contents buf

(* Short call_id: mimic "toolu_xxxxxxxx". *)
let call_id () =
  Random.self_init ();
  let b = Buffer.create 16 in
  Buffer.add_string b "toolu_";
  for _ = 1 to 10 do
    Buffer.add_char b base32_alphabet.[Random.int 32]
  done;
  Buffer.contents b

let home_dir () =
  match Sys.getenv_opt "HOME" with Some h -> h | None -> "/tmp"

let tinyagent_dir () = Filename.concat (home_dir ()) ".tinyagent"
let sessions_dir () = Filename.concat (tinyagent_dir ()) "sessions"

let rec mkdir_p path =
  if Sys.file_exists path then ()
  else begin
    let parent = Filename.dirname path in
    if parent <> path && not (Sys.file_exists parent) then mkdir_p parent;
    try Unix.mkdir path 0o755 with Unix.Unix_error (Unix.EEXIST, _, _) -> ()
  end

let home_shorten path =
  let h = home_dir () in
  let hl = String.length h in
  if String.length path >= hl && String.sub path 0 hl = h then
    "~" ^ String.sub path hl (String.length path - hl)
  else path

let git_branch () =
  try
    let ic = Unix.open_process_in "git rev-parse --abbrev-ref HEAD 2>/dev/null" in
    let line = try input_line ic with End_of_file -> "" in
    let _ = Unix.close_process_in ic in
    if line = "" then "(no-git)" else line
  with _ -> "(no-git)"

(* File helpers. *)
let read_whole_file path =
  let ic = open_in path in
  let n = in_channel_length ic in
  let s = really_input_string ic n in
  close_in ic;
  s

let write_whole_file path content =
  mkdir_p (Filename.dirname path);
  let oc = open_out path in
  output_string oc content;
  close_out oc

let append_line path line =
  mkdir_p (Filename.dirname path);
  let oc = open_out_gen [Open_append; Open_creat; Open_wronly] 0o644 path in
  output_string oc line;
  output_char oc '\n';
  close_out oc

let read_lines path =
  let ic = open_in path in
  let rec loop acc =
    match try Some (input_line ic) with End_of_file -> None with
    | Some line -> loop (line :: acc)
    | None -> close_in ic; List.rev acc
  in
  loop []

(* String helpers. *)
let starts_with ~prefix s =
  let lp = String.length prefix in
  String.length s >= lp && String.sub s 0 lp = prefix

let ends_with ~suffix s =
  let ls = String.length suffix in
  let lt = String.length s in
  lt >= ls && String.sub s (lt - ls) ls = suffix

let replace_all ~sub ~by s =
  Str.global_replace (Str.regexp_string sub) by s

(* Utf8-safe prefix up to N chars (actually byte-safe best-effort). *)
let truncate_preview ?(max_bytes=200) s =
  if String.length s <= max_bytes then s
  else String.sub s 0 max_bytes ^ "…"

(* Env helpers. *)
let env ?(default="") name =
  match Sys.getenv_opt name with Some v -> v | None -> default

let env_opt name = Sys.getenv_opt name

(* Log to stderr. *)
let eprintf fmt = Printf.eprintf fmt
