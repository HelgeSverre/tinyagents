(* HTTP client backed by the `curl` binary. Chosen deliberately:
   - zero OCaml HTTP/TLS deps (cohttp-eio + tls-eio is a lot of build surface).
   - curl is ubiquitous, handles TLS, SSE, redirects, timeouts reliably.
   - subprocess + pipes is trivial with Unix.create_process. *)

(* Write a temp file, return path. *)
let write_temp prefix content =
  let dir = Filename.get_temp_dir_name () in
  let base = Printf.sprintf "%s-%d-%d" prefix (Unix.getpid ()) (Random.int 1_000_000) in
  let path = Filename.concat dir base in
  Util.write_whole_file path content;
  path

(* POST JSON, return full body as string and HTTP status. *)
let post_json ~url ~headers ~body : int * string =
  let body_path = write_temp "tinyagent-req" body in
  let stderr_path = write_temp "tinyagent-err" "" in
  let args = ref [ "curl"; "-sS"; "-X"; "POST";
                   "-H"; "Content-Type: application/json";
                   "--data-binary"; "@" ^ body_path;
                   "-w"; "\n__HTTP_STATUS__:%{http_code}";
                   url ] in
  List.iter (fun (k,v) ->
    args := !args @ [ "-H"; Printf.sprintf "%s: %s" k v ]) headers;
  let argv = Array.of_list !args in
  let (r, w) = Unix.pipe () in
  let err_fd = Unix.openfile stderr_path [Unix.O_WRONLY; Unix.O_CREAT; Unix.O_TRUNC] 0o644 in
  let pid = Unix.create_process "curl" argv Unix.stdin w err_fd in
  Unix.close w;
  Unix.close err_fd;
  let buf = Buffer.create 4096 in
  let chunk = Bytes.create 8192 in
  let rec read_all () =
    let n = try Unix.read r chunk 0 (Bytes.length chunk) with Unix.Unix_error _ -> 0 in
    if n = 0 then ()
    else (Buffer.add_subbytes buf chunk 0 n; read_all ())
  in
  read_all ();
  Unix.close r;
  let _, _ = Unix.waitpid [] pid in
  (try Sys.remove body_path with _ -> ());
  (try Sys.remove stderr_path with _ -> ());
  let out = Buffer.contents buf in
  (* Pull out status from the -w trailer. *)
  let marker = "__HTTP_STATUS__:" in
  match try Some (Str.search_backward (Str.regexp_string marker) out (String.length out))
        with Not_found -> None with
  | None -> (0, out)
  | Some i ->
      let status_str = String.sub out (i + String.length marker)
                         (String.length out - i - String.length marker) in
      let body = String.sub out 0 i in
      (* status_str may have trailing whitespace; trim. *)
      let status =
        try int_of_string (String.trim status_str) with _ -> 0
      in
      (* body may have a trailing newline we added via -w prefix. Strip one. *)
      let body =
        if Util.ends_with ~suffix:"\n" body
        then String.sub body 0 (String.length body - 1) else body
      in
      (status, body)

(* Streaming POST. Spawns curl, hands each chunk of stdout to `on_chunk`.
   Returns once curl exits. `cancel` is a cell the caller can flip
   to true to signal we should kill the subprocess. *)
let post_json_stream ~url ~headers ~body ~on_chunk ~(cancel : bool ref) : int =
  let body_path = write_temp "tinyagent-req" body in
  let args = ref [ "curl"; "-sS"; "-N"; "-X"; "POST";
                   "-H"; "Content-Type: application/json";
                   "--data-binary"; "@" ^ body_path;
                   url ] in
  List.iter (fun (k,v) ->
    args := !args @ [ "-H"; Printf.sprintf "%s: %s" k v ]) headers;
  let argv = Array.of_list !args in
  let (r, w) = Unix.pipe () in
  Unix.set_nonblock r;
  let err_dev = Unix.openfile "/dev/null" [Unix.O_WRONLY] 0 in
  let pid = Unix.create_process "curl" argv Unix.stdin w err_dev in
  Unix.close w;
  Unix.close err_dev;
  let chunk = Bytes.create 8192 in
  let exit_code = ref 0 in
  let running = ref true in
  while !running do
    if !cancel then begin
      (try Unix.kill pid Sys.sigterm with _ -> ());
      running := false
    end else begin
      (* poll stdin-like, 50ms. *)
      let (rs, _, _) = try Unix.select [r] [] [] 0.05 with _ -> ([], [], []) in
      if rs <> [] then begin
        let n = try Unix.read r chunk 0 (Bytes.length chunk)
                with Unix.Unix_error ((Unix.EAGAIN|Unix.EWOULDBLOCK), _, _) -> -1 in
        if n = 0 then running := false
        else if n > 0 then on_chunk (Bytes.sub_string chunk 0 n)
      end;
      (* Reap child if exited. *)
      (match try Unix.waitpid [Unix.WNOHANG] pid with _ -> (0, Unix.WEXITED 0) with
       | (0, _) -> ()
       | (_, status) ->
           (* Drain any remaining bytes. *)
           (try
              Unix.clear_nonblock r;
              let rec drain () =
                let n = Unix.read r chunk 0 (Bytes.length chunk) in
                if n > 0 then (on_chunk (Bytes.sub_string chunk 0 n); drain ())
              in drain ()
            with _ -> ());
           (match status with
            | Unix.WEXITED c -> exit_code := c
            | _ -> exit_code := -1);
           running := false)
    end
  done;
  (try Unix.close r with _ -> ());
  (try Sys.remove body_path with _ -> ());
  !exit_code
