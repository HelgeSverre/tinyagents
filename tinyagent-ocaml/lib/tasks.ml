(* Task list persistence: sessions/<ulid>/tasks-<uuid>.json.
   One active file at a time; creating a new one moves the prior file,
   unchanged, to sessions/<ulid>/archive/. *)

type status = Pending | In_progress | Done | Skipped

let status_to_string = function
  | Pending -> "pending" | In_progress -> "in_progress"
  | Done -> "done" | Skipped -> "skipped"

let status_of_string = function
  | "pending" -> Some Pending
  | "in_progress" -> Some In_progress
  | "done" -> Some Done
  | "skipped" -> Some Skipped
  | _ -> None

type item = { item_id : string; item_status : status; item_text : string }

type t = {
  id : string;
  session_id : string;
  created_at : string;
  updated_at : string;
  title : string;
  items : item list;
  file_path : string;   (* not serialized *)
}

let item_to_yojson (i : item) : Yojson.Safe.t =
  `Assoc [
    "id",     `String i.item_id;
    "status", `String (status_to_string i.item_status);
    "text",   `String i.item_text;
  ]

let item_of_yojson j : item =
  let open Yojson.Safe.Util in
  { item_id = member "id" j |> to_string;
    item_status = (member "status" j |> to_string |> status_of_string
              |> Option.value ~default:Pending);
    item_text = member "text" j |> to_string }

let to_yojson (t : t) : Yojson.Safe.t =
  `Assoc [
    "id",         `String t.id;
    "session_id", `String t.session_id;
    "created_at", `String t.created_at;
    "updated_at", `String t.updated_at;
    "title",      `String t.title;
    "items",      `List (List.map item_to_yojson t.items);
  ]

let of_yojson ~file_path j : t =
  let open Yojson.Safe.Util in
  { id = member "id" j |> to_string;
    session_id = member "session_id" j |> to_string;
    created_at = member "created_at" j |> to_string;
    updated_at = member "updated_at" j |> to_string;
    title = member "title" j |> to_string;
    items = member "items" j |> to_list |> List.map item_of_yojson;
    file_path }

let write t =
  Util.write_whole_file ~perm:0o600 ~dir_perm:0o700 t.file_path
    (Yojson.Safe.pretty_to_string (to_yojson t) ^ "\n")

let tasks_subdir session_id =
  Filename.concat (Util.sessions_dir ()) session_id

let find_active (session_id : string) : t option =
  let dir = tasks_subdir session_id in
  if not (Sys.file_exists dir) then None
  else
    let files =
      Sys.readdir dir
      |> Array.to_list
      |> List.filter (fun f ->
           Util.starts_with ~prefix:"tasks-" f
           && Util.ends_with ~suffix:".json" f)
      |> List.map (fun f ->
           let fp = Filename.concat dir f in
           ((Unix.stat fp).st_mtime, fp))
      |> List.sort (fun (a,_) (b,_) -> compare b a)
    in
    match files with
    | (_, fp) :: _ ->
        (try Some (of_yojson ~file_path:fp (Yojson.Safe.from_file fp))
         with _ -> None)
    | [] -> None

let archive_path session_id filename =
  let archive = Filename.concat (tasks_subdir session_id) "archive" in
  Util.mkdir_p ~perm:0o700 archive;
  Filename.concat archive filename

(* RFC 4122 version 4. *)
let uuid_v4 () =
  let b = Bytes.of_string (Util.random_bytes 16) in
  Bytes.set b 6 (Char.chr (Char.code (Bytes.get b 6) land 0x0f lor 0x40));
  Bytes.set b 8 (Char.chr (Char.code (Bytes.get b 8) land 0x3f lor 0x80));
  let h = String.concat "" (List.init 16 (fun i -> Printf.sprintf "%02x" (Char.code (Bytes.get b i)))) in
  Printf.sprintf "%s-%s-%s-%s-%s"
    (String.sub h 0 8) (String.sub h 8 4) (String.sub h 12 4) (String.sub h 16 4) (String.sub h 20 12)

let create ~session_id ~title ~items : t =
  (* Archive prior if present. *)
  (match find_active session_id with
   | Some prior ->
       let base = Filename.basename prior.file_path in
       let dest = archive_path session_id base in
       (try Unix.rename prior.file_path dest with _ -> ())
   | None -> ());
  let id = uuid_v4 () in
  let now = Util.iso_now () in
  let dir = tasks_subdir session_id in
  Util.mkdir_p ~perm:0o700 dir;
  let fp = Filename.concat dir (Printf.sprintf "tasks-%s.json" id) in
  let items = List.mapi (fun i text ->
    { item_id = Printf.sprintf "t%d" (i+1); item_status = Pending; item_text = text }) items in
  let t = { id; session_id; created_at = now; updated_at = now;
            title; items; file_path = fp } in
  write t; t

let render_markdown (t : t) : string =
  let lines = List.map (fun (i : item) ->
    let mark = match i.item_status with
      | Pending -> "[ ]"
      | In_progress -> "[~]"
      | Done -> "[x]"
      | Skipped -> "[-]"
    in
    Printf.sprintf "- %s %s %s" mark i.item_id i.item_text
  ) t.items in
  Printf.sprintf "## %s\n%s" t.title (String.concat "\n" lines)
