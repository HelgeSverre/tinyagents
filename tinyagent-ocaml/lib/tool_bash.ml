(* bash(command, timeout_s?) — SPEC → Platform notes:
   - `bash -c <command>` with stdin = /dev/null, stdout and stderr on one pipe
     (merged, so there is nothing to drain concurrently);
   - the child calls setsid() before exec, so it leads its own process group
     and the terminal's Ctrl-C reaches only us; on timeout or cancel we kill
     the whole group: SIGTERM, then SIGKILL after 2 s;
   - output is captured up to 100 KB / 2000 lines; it is not echoed to the
     terminal (SPEC → Session shape), only summarised. *)

let schema : Yojson.Safe.t = `Assoc [
  "type", `String "object";
  "properties", `Assoc [
    "command",   `Assoc [ "type", `String "string";
                          "description", `String "Shell command to execute." ];
    "timeout_s", `Assoc [ "type", `String "integer";
                          "description", `String "Timeout in seconds (default 120)." ];
  ];
  "required", `List [ `String "command" ];
]

let max_bytes = 100 * 1024
let max_lines = 2000

(* fork + setsid + exec: Unix.create_process can't start a new group.
   Safe here: the program never spawns domains. *)
let spawn cmd out_fd =
  match Unix.fork () with
  | 0 ->
      (try
         ignore (Unix.setsid ());
         Sys.set_signal Sys.sigpipe Sys.Signal_default;   (* we ignore it; exec keeps that *)
         let null = Unix.openfile "/dev/null" [ Unix.O_RDONLY ] 0 in
         Unix.dup2 null Unix.stdin;
         Unix.dup2 out_fd Unix.stdout;
         Unix.dup2 out_fd Unix.stderr;
         Unix.execvp "bash" [| "bash"; "-c"; cmd |]
       with _ -> Unix._exit 127)
  | pid -> pid

let reap pid =
  match Unix.waitpid [ Unix.WNOHANG ] pid with
  | 0, _ -> None
  | _, Unix.WEXITED c -> Some c
  | _, (Unix.WSIGNALED s | Unix.WSTOPPED s) -> Some (128 + abs s)
  | exception Unix.Unix_error (Unix.ECHILD, _, _) -> Some (-1)
  | exception Unix.Unix_error (Unix.EINTR, _, _) -> None

let group_alive pgid =
  match Unix.kill (-pgid) 0 with
  | () -> true
  | exception Unix.Unix_error (Unix.ESRCH, _, _) -> false
  | exception Unix.Unix_error _ -> false

(* SIGTERM the group, wait up to 2 s for it to empty, then SIGKILL. *)
let kill_group pgid =
  (try Unix.kill (-pgid) Sys.sigterm with Unix.Unix_error _ -> ());
  let deadline = Unix.gettimeofday () +. 2.0 in
  let rec wait () =
    ignore (reap pgid);
    if group_alive pgid then
      if Unix.gettimeofday () < deadline then (ignore (Unix.select [] [] [] 0.05); wait ())
      else (try Unix.kill (-pgid) Sys.sigkill with Unix.Unix_error _ -> ())
  in
  (try wait () with Unix.Unix_error _ -> ());
  let rec final () =
    match Unix.waitpid [] pgid with
    | _ -> ()
    | exception Unix.Unix_error (Unix.EINTR, _, _) -> final ()
    | exception Unix.Unix_error _ -> ()
  in
  final ()

type ending = Exited of int | Timed_out | Cancelled

let run (ctx : Tool.run_ctx) (input : Yojson.Safe.t) : Types.tool_result =
  let open Yojson.Safe.Util in
  match member "command" input with
  | `String cmd ->
      let timeout = match member "timeout_s" input with `Int n when n > 0 -> n | _ -> 120 in
      let r, w = Unix.pipe ~cloexec:true () in
      let pid = spawn cmd w in
      Unix.close w;
      Unix.set_nonblock r;
      let buf = Buffer.create 4096 and chunk = Bytes.create 8192 in
      let seen = ref 0 and lines = ref 0 and truncated = ref false in
      let capture piece =
        seen := !seen + String.length piece;
        String.iter (fun c ->
          if !truncated then ()
          else if Buffer.length buf >= max_bytes || !lines >= max_lines then truncated := true
          else begin
            Buffer.add_char buf c;
            if c = '\n' then incr lines
          end) piece
      in
      (* Read what is available now; false once the pipe hit EOF. *)
      let rec drain () =
        match Unix.read r chunk 0 (Bytes.length chunk) with
        | 0 -> false
        | n -> capture (Bytes.sub_string chunk 0 n); drain ()
        | exception Unix.Unix_error ((Unix.EAGAIN | Unix.EWOULDBLOCK | Unix.EINTR), _, _) -> true
      in
      let deadline = Unix.gettimeofday () +. float_of_int timeout in
      let rec loop () =
        if !(ctx.cancel) then (kill_group pid; Cancelled)
        else if Unix.gettimeofday () > deadline then (kill_group pid; Timed_out)
        else begin
          let open_ =
            match Unix.select [ r ] [] [] 0.1 with
            | [], _, _ -> true
            | _ -> drain ()
            | exception Unix.Unix_error (Unix.EINTR, _, _) -> true
          in
          match reap pid with
          | Some code -> ignore (drain ()); Exited code   (* leftovers; don't wait on grandchildren *)
          | None when open_ -> loop ()
          | None ->
              (* EOF but still running (closed its stdout): just wait. *)
              ignore (Unix.select [] [] [] 0.05); loop ()
        end
      in
      let ending = loop () in
      Unix.close r;
      let out = Buffer.contents buf in
      let sep = if out = "" || Util.ends_with ~suffix:"\n" out then "" else "\n" in
      let content, is_error = match ending with
        (* a non-zero exit is not an error (SPEC → Tool semantics) *)
        | Exited c -> (Printf.sprintf "%s%sexit=%d" out sep c, false)
        | Timed_out -> (Printf.sprintf "%s%skilled after %ds timeout" out sep timeout, true)
        | Cancelled -> (Types.cancelled_content, true)
      in
      { Types.content; is_error; truncated = !truncated; original_bytes = !seen }
  | _ -> Types.err_result "bad input: `command` must be a string"

let tool : Tool.t = {
  name = "bash";
  description = "Run a shell command via `bash -c`. Captures stdout+stderr, truncates at 100KB/2000 lines, reports exit=<n>.";
  input_schema = schema;
  run;
}
