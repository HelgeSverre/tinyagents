(* tinyagent — small utilities. Keep this lean. *)

(* RFC 3339 UTC with milliseconds: 2026-11-30T09:04:24.123Z *)
let iso_now () =
  let t = Unix.gettimeofday () in
  let tm = Unix.gmtime t in
  let ms = int_of_float ((t -. Float.of_int (int_of_float t)) *. 1000.) in
  Printf.sprintf "%04d-%02d-%02dT%02d:%02d:%02d.%03dZ"
    (tm.tm_year + 1900) (tm.tm_mon + 1) tm.tm_mday
    tm.tm_hour tm.tm_min tm.tm_sec (min ms 999)

let crockford = "0123456789ABCDEFGHJKMNPQRSTVWXYZ"

let random_bytes n =
  try
    let ic = open_in_bin "/dev/urandom" in
    Fun.protect ~finally:(fun () -> close_in ic) (fun () -> really_input_string ic n)
  with _ ->
    Random.self_init ();
    String.init n (fun _ -> Char.chr (Random.int 256))

(* Canonical ULID: 48-bit millisecond timestamp (10 chars) + 80 random bits
   (16 chars), Crockford base32. OCaml ints are 63-bit, so the timestamp
   math is safe without Int64. *)
let ulid () =
  let ms = int_of_float (Unix.gettimeofday () *. 1000.) in
  let time = String.init 10 (fun i -> crockford.[(ms lsr (5 * (9 - i))) land 31]) in
  let rnd = random_bytes 10 in
  let bit i = (Char.code rnd.[i / 8] lsr (7 - (i mod 8))) land 1 in
  let rand = String.init 16 (fun c ->
    let v = ref 0 in
    for b = 0 to 4 do v := (!v lsl 1) lor bit (c * 5 + b) done;
    crockford.[!v]) in
  time ^ rand

(* An env var that is set but empty counts as unset (SPEC → Configuration). *)
let env_nonempty name =
  match Sys.getenv_opt name with Some "" | None -> None | Some v -> Some v

let home_dir () =
  match env_nonempty "HOME" with
  | Some h -> h
  | None -> (try (Unix.getpwuid (Unix.getuid ())).pw_dir with Not_found -> "/tmp")

let tinyagent_dir () = Filename.concat (home_dir ()) ".tinyagent"
let sessions_dir () = Filename.concat (tinyagent_dir ()) "sessions"

let rec mkdir_p ?(perm = 0o755) path =
  if not (Sys.file_exists path) then begin
    let parent = Filename.dirname path in
    if parent <> path then mkdir_p ~perm parent;
    try Unix.mkdir path perm with Unix.Unix_error (Unix.EEXIST, _, _) -> ()
  end

(* Sessions hold tool output: ~/.tinyagent and its sessions dir are 0700,
   also when they already existed with looser modes. *)
let ensure_sessions_dir () =
  mkdir_p ~perm:0o700 (sessions_dir ());
  List.iter (fun d -> try Unix.chmod d 0o700 with Unix.Unix_error _ -> ())
    [ tinyagent_dir (); sessions_dir () ]

let home_shorten path =
  let h = home_dir () in
  let hl = String.length h in
  if path = h then "~"
  else if String.length path > hl && String.sub path 0 (hl + 1) = h ^ "/" then
    "~" ^ String.sub path hl (String.length path - hl)
  else path

(* The current branch (a short hash when detached), [None] outside a git
   repository. symbolic-ref also works before the first commit. *)
let git_branch () =
  try
    let ic = Unix.open_process_in
        "git symbolic-ref --short -q HEAD 2>/dev/null || git rev-parse --short HEAD 2>/dev/null" in
    let line = try input_line ic with End_of_file -> "" in
    match Unix.close_process_in ic with
    | Unix.WEXITED 0 when line <> "" -> Some line
    | _ -> None
  with _ -> None

(* File helpers. *)
let read_whole_file path =
  let ic = open_in_bin path in
  Fun.protect ~finally:(fun () -> close_in ic)
    (fun () -> really_input_string ic (in_channel_length ic))

let write_whole_file ?(perm = 0o644) ?dir_perm path content =
  mkdir_p ?perm:dir_perm (Filename.dirname path);
  let oc = open_out_gen [ Open_wronly; Open_creat; Open_trunc; Open_binary ] perm path in
  Fun.protect ~finally:(fun () -> close_out oc) (fun () -> output_string oc content)

let append_line path line =
  let oc = open_out_gen [ Open_append; Open_creat; Open_wronly ] 0o600 path in
  Fun.protect ~finally:(fun () -> close_out oc) (fun () ->
    output_string oc line;
    output_char oc '\n')

let read_lines path =
  let ic = open_in path in
  let rec loop acc =
    match input_line ic with
    | line -> loop (line :: acc)
    | exception End_of_file -> close_in ic; List.rev acc
  in
  loop []

(* String helpers. *)
let starts_with ~prefix s = String.starts_with ~prefix s
let ends_with ~suffix s = String.ends_with ~suffix s

(* Literal replacement (Str.global_replace would interpret `\1` in [by]). *)
let replace_all ~sub ~by s =
  let b = Buffer.create (String.length s) in
  let n = String.length sub in
  let rec go i =
    match Str.search_forward (Str.regexp_string sub) s i with
    | j -> Buffer.add_substring b s i (j - i); Buffer.add_string b by; go (j + n)
    | exception Not_found -> Buffer.add_substring b s i (String.length s - i)
  in
  go 0;
  Buffer.contents b

let truncate_preview ?(max_bytes = 200) s =
  if String.length s <= max_bytes then s
  else String.sub s 0 max_bytes ^ "…"

(* First [n] UTF-8 characters of [s]; [Some prefix] when [s] is longer. *)
let cut_chars n s =
  let rec go i count =
    if i >= String.length s then None
    else if count = n then Some (String.sub s 0 i)
    else go (i + Uchar.utf_decode_length (String.get_utf_8_uchar s i)) (count + 1)
  in
  go 0 0

let take_chars n s = Option.value ~default:s (cut_chars n s)

(* [s] cut to [n] UTF-8 characters, with "…" when cut. *)
let truncate_chars n s = match cut_chars n s with Some p -> p ^ "…" | None -> s

let utf8_length s =
  let rec go i n =
    if i >= String.length s then n
    else go (i + Uchar.utf_decode_length (String.get_utf_8_uchar s i)) (n + 1) in
  go 0 0
