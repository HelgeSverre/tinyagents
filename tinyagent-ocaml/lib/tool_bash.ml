(* bash(command, timeout_s?) — stream stdout+stderr, cap at 100KB / 2000 lines,
   kill on timeout. Uses /bin/bash -lc to inherit PATH + aliases not needed. *)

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

let run (ctx : Tool.run_ctx) (input : Yojson.Safe.t) : Types.tool_result =
  let _ = ctx in
  let open Yojson.Safe.Util in
  try
    let cmd = member "command" input |> to_string in
    let timeout = try member "timeout_s" input |> to_int with _ -> 120 in
    begin
      let (r, w) = Unix.pipe () in
      Unix.set_nonblock r;
      (* 2>&1 merge streams for simplicity. *)
      let argv = [| "/bin/bash"; "-lc"; cmd ^ " 2>&1" |] in
      (* stdin is the user's terminal (or a pipe in --prompt mode): never hand it over. *)
      let null = Unix.openfile "/dev/null" [ Unix.O_RDONLY ] 0 in
      let pid = Unix.create_process "/bin/bash" argv null w w in
      Unix.close null;
      Unix.close w;
      let buf = Buffer.create 4096 in
      let chunk = Bytes.create 8192 in
      let lines = ref 0 in
      let bytes_read = ref 0 in
      let truncated = ref false in
      let start = Unix.gettimeofday () in
      let running = ref true in
      let timed_out = ref false in
      while !running do
        if Unix.gettimeofday () -. start > float_of_int timeout then begin
          (try Unix.kill pid Sys.sigkill with _ -> ());
          timed_out := true;
          running := false
        end else begin
          let (rs, _, _) = try Unix.select [r] [] [] 0.1 with _ -> ([],[],[]) in
          if rs <> [] then begin
            let n = try Unix.read r chunk 0 (Bytes.length chunk)
                    with Unix.Unix_error ((Unix.EAGAIN|Unix.EWOULDBLOCK), _, _) -> -1 in
            if n = 0 then running := false
            else if n > 0 then begin
              let piece = Bytes.sub_string chunk 0 n in
              ctx.on_stream piece;
              if !bytes_read < max_bytes then begin
                let remaining = max_bytes - !bytes_read in
                let take = min n remaining in
                Buffer.add_substring buf piece 0 take;
                bytes_read := !bytes_read + take;
                if take < n then truncated := true;
                for i = 0 to take - 1 do
                  if piece.[i] = '\n' then incr lines
                done;
                if !lines >= max_lines then begin
                  truncated := true;
                  bytes_read := max_bytes  (* stop capturing further *)
                end
              end else truncated := true
            end
          end;
          (match try Unix.waitpid [Unix.WNOHANG] pid with _ -> (0, Unix.WEXITED 0) with
           | (0, _) -> ()
           | _ ->
               (* Drain. *)
               (try
                 Unix.clear_nonblock r;
                 let rec drain () =
                   let n = Unix.read r chunk 0 (Bytes.length chunk) in
                   if n > 0 then begin
                     let piece = Bytes.sub_string chunk 0 n in
                     ctx.on_stream piece;
                     if !bytes_read < max_bytes then begin
                       let remaining = max_bytes - !bytes_read in
                       let take = min n remaining in
                       Buffer.add_substring buf piece 0 take;
                       bytes_read := !bytes_read + take;
                       if take < n then truncated := true
                     end else truncated := true;
                     drain ()
                   end
                 in drain ()
               with _ -> ());
               running := false)
        end
      done;
      (try Unix.close r with _ -> ());
      let content = Buffer.contents buf in
      let content =
        if !timed_out
        then content ^ Printf.sprintf "\n[timed out after %ds]" timeout
        else content
      in
      { Types.content;
        is_error = !timed_out;
        truncated = !truncated;
        original_bytes = String.length content }
    end
  with
  | Yojson.Safe.Util.Type_error (msg, _) -> Types.err_result ("bad input: " ^ msg)
  | e -> Types.err_result (Printexc.to_string e)

let tool : Tool.t = {
  name = "bash";
  description = "Run a shell command via /bin/bash -lc. Streams stdout+stderr, truncates at 100KB/2000 lines.";
  input_schema = schema;
  run;
}
