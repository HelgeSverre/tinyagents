(* HTTP client backed by the `curl` binary. Chosen deliberately:
   - zero OCaml HTTP/TLS deps (cohttp-eio + tls-eio is a lot of build surface).
   - curl is ubiquitous, handles TLS, SSE, redirects, timeouts reliably.
   - subprocess + pipes is trivial with Unix.create_process. *)

type response = {
  status : int;          (* HTTP status; 0 when curl never got a response *)
  body : string;         (* the whole body, also when it was streamed *)
  curl_exit : int;       (* 0 on success; -1 when killed (cancel) *)
  curl_error : string;   (* curl's own stderr message, if any *)
}

(* Write a temp file, return path. *)
let write_temp prefix content =
  let dir = Filename.get_temp_dir_name () in
  let base = Printf.sprintf "%s-%d-%d" prefix (Unix.getpid ()) (Random.int 1_000_000) in
  let path = Filename.concat dir base in
  Util.write_whole_file path content;
  path

let status_marker = "__HTTP_STATUS__:"

(* The status goes to stderr via `-w %{stderr}` so it never mixes with a
   streamed body. Split it back out of curl's own error text. *)
let parse_stderr s =
  match Str.search_backward (Str.regexp_string status_marker) s (String.length s) with
  | exception Not_found -> (0, String.trim s)
  | i ->
      let code = String.sub s (i + String.length status_marker)
                   (String.length s - i - String.length status_marker) in
      (Option.value ~default:0 (int_of_string_opt (String.trim code)),
       String.trim (String.sub s 0 i))

(* POST [body] to [url]. Every stdout chunk goes to [on_chunk] as it arrives
   (SSE); the full body is also returned. Flip [cancel] to kill curl. *)
let post ~url ~headers ~body ?(on_chunk = ignore) ?(cancel = ref false) () : response =
  let body_path = write_temp "tinyagent-req" body in
  let err_path = write_temp "tinyagent-err" "" in
  let header_args = List.concat_map (fun (k, v) -> [ "-H"; k ^ ": " ^ v ]) headers in
  let argv = Array.of_list ([ "curl"; "-sS"; "-N"; "-X"; "POST";
                              "-H"; "Content-Type: application/json";
                              "--data-binary"; "@" ^ body_path;
                              "-w"; "%{stderr}" ^ status_marker ^ "%{http_code}" ]
                            @ header_args @ [ url ]) in
  let (r, w) = Unix.pipe ~cloexec:true () in
  let err_fd = Unix.openfile err_path [ Unix.O_WRONLY; Unix.O_TRUNC; Unix.O_CLOEXEC ] 0o600 in
  let pid = Unix.create_process "curl" argv Unix.stdin w err_fd in
  Unix.close w;
  Unix.close err_fd;
  let all = Buffer.create 4096 in
  let chunk = Bytes.create 8192 in
  let deliver n =
    let s = Bytes.sub_string chunk 0 n in
    Buffer.add_string all s;
    on_chunk s
  in
  (* Poll with a 50 ms select so [cancel] is honoured mid-stream. *)
  let rec pump () =
    if !cancel then (try Unix.kill pid Sys.sigterm with _ -> ())
    else
      match Unix.select [ r ] [] [] 0.05 with
      | exception Unix.Unix_error (Unix.EINTR, _, _) -> pump ()
      | [], _, _ -> pump ()
      | _ ->
          match Unix.read r chunk 0 (Bytes.length chunk) with
          | 0 -> ()
          | n -> deliver n; pump ()
          | exception Unix.Unix_error (Unix.EINTR, _, _) -> pump ()
  in
  pump ();
  Unix.close r;
  let curl_exit =
    match snd (Unix.waitpid [] pid) with Unix.WEXITED c -> c | _ -> -1 in
  let status, curl_error =
    parse_stderr (try Util.read_whole_file err_path with _ -> "") in
  List.iter (fun p -> try Sys.remove p with _ -> ()) [ body_path; err_path ];
  { status; body = Buffer.contents all; curl_exit; curl_error }
