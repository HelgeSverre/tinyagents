(* HTTP client backed by the `curl` binary. Chosen deliberately:
   - zero OCaml HTTP/TLS deps (cohttp-eio + tls-eio is a lot of build surface).
   - curl is ubiquitous, handles TLS, SSE, redirects, timeouts reliably.

   Nothing secret goes on curl's command line (visible in `ps`): the URL and
   headers are a curl config fed on stdin (`-K -`), the body a 0600 temp
   file that is removed afterwards. *)

type response = {
  status : int;          (* HTTP status; 0 when curl never got a response *)
  body : string;         (* the whole body, also when it was streamed *)
  curl_exit : int;       (* curl's exit code; -1 when killed (cancel) *)
  curl_error : string;   (* curl's own stderr message, if any *)
  cancelled : bool;
  idle_timed_out : bool; (* killed after [idle_timeout] s without a byte *)
}

let temp_file prefix content =
  let path = Filename.temp_file prefix "" in        (* created 0600 *)
  Util.write_whole_file ~perm:0o600 path content;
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

(* A quoted value in curl's config syntax. *)
let quote v =
  let b = Buffer.create (String.length v + 2) in
  Buffer.add_char b '"';
  String.iter (function
    | '"' -> Buffer.add_string b "\\\""
    | '\\' -> Buffer.add_string b "\\\\"
    | '\n' | '\r' -> ()
    | c -> Buffer.add_char b c) v;
  Buffer.add_char b '"';
  Buffer.contents b

let rec write_all fd s off =
  if off < String.length s then
    write_all fd s (off + Unix.write_substring fd s off (String.length s - off))

(* POST [body] to [url]. Every stdout chunk goes to [on_chunk] as it arrives
   (SSE); the full body is also returned. Flip [cancel] to kill curl.
   Connect timeout is curl's (30 s). With [idle_timeout], curl is killed
   when no byte arrives for that many seconds (SPEC → Timeouts); measured
   here rather than with curl's --speed-limit, which averages over a
   window and so only approximates "no bytes for N s". *)
let post ~url ~headers ~body ?(on_chunk = ignore) ?(cancel = ref false) ?idle_timeout ()
    : response =
  let body_path = temp_file "tinyagent-req" body in
  let err_path = temp_file "tinyagent-err" "" in
  let config =
    String.concat "\n"
      (("url = " ^ quote url)
       :: List.map (fun (k, v) -> "header = " ^ quote (k ^ ": " ^ v))
            (("Content-Type", "application/json") :: headers))
    ^ "\n" in
  let argv = [| "curl"; "-sS"; "-N"; "-X"; "POST"; "-K"; "-";
                "--connect-timeout"; string_of_int Config.connect_timeout_s;
                "--data-binary"; "@" ^ body_path;
                "-w"; "%{stderr}" ^ status_marker ^ "%{http_code}" |] in
  let cfg_r, cfg_w = Unix.pipe ~cloexec:true () in
  let r, w = Unix.pipe ~cloexec:true () in
  let err_fd = Unix.openfile err_path [ Unix.O_WRONLY; Unix.O_TRUNC; Unix.O_CLOEXEC ] 0o600 in
  let pid = Unix.create_process "curl" argv cfg_r w err_fd in
  List.iter Unix.close [ cfg_r; w; err_fd ];
  (try write_all cfg_w config 0 with Unix.Unix_error _ -> ());
  Unix.close cfg_w;
  let all = Buffer.create 4096 in
  let chunk = Bytes.create 8192 in
  (* Poll with a 50 ms select so [cancel] and the idle timer are honoured
     mid-stream. *)
  let last_byte = ref (Unix.gettimeofday ()) in
  let idle_timed_out = ref false in
  let idle_expired () = match idle_timeout with
    | Some s -> Unix.gettimeofday () -. !last_byte >= float_of_int s
    | None -> false in
  let rec pump () =
    if !cancel then (try Unix.kill pid Sys.sigterm with _ -> ())
    else if idle_expired () then begin
      idle_timed_out := true;
      try Unix.kill pid Sys.sigterm with _ -> ()
    end else
      match Unix.select [ r ] [] [] 0.05 with
      | exception Unix.Unix_error (Unix.EINTR, _, _) -> pump ()
      | [], _, _ -> pump ()
      | _ ->
          match Unix.read r chunk 0 (Bytes.length chunk) with
          | 0 -> ()
          | n ->
              let s = Bytes.sub_string chunk 0 n in
              last_byte := Unix.gettimeofday ();
              Buffer.add_string all s;
              on_chunk s;
              pump ()
          | exception Unix.Unix_error (Unix.EINTR, _, _) -> pump ()
  in
  pump ();
  Unix.close r;
  let rec wait () =
    match Unix.waitpid [] pid with
    | _, Unix.WEXITED c -> c
    | _ -> -1
    | exception Unix.Unix_error (Unix.EINTR, _, _) -> wait ()
  in
  let curl_exit = wait () in
  let status, curl_error = parse_stderr (try Util.read_whole_file err_path with _ -> "") in
  List.iter (fun p -> try Sys.remove p with _ -> ()) [ body_path; err_path ];
  { status; body = Buffer.contents all; curl_exit; curl_error;
    cancelled = !cancel; idle_timed_out = !idle_timed_out }
