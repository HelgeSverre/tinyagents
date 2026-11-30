(* Synthetic safe-buffer eviction + read_history smoke test. *)
open Tinyagent_lib

let make_msg agent role text : Types.message =
  { role; agent; content = [ Types.Text text ] }

let () =
  (* Craft a fake session by writing JSONL entries, then call read_history
     through Session.load_entries to verify the manifest path works. *)
  let session =
    Session.create ~cwd:"/tmp" ~agent:"coder"
      ~model:"gpt-6-luna" () in
  (* 50 pseudo-turns of ~50k chars each. Total ~5MB / ~1.25M tokens.
     Budget is 30% of TINYAGENT_CONTEXT_WINDOW (default 1M = 300k tokens). We expect massive eviction. *)
  let huge = String.make 50_000 'x' in
  let msgs = ref [] in
  for i = 1 to 50 do
    let user_text = Printf.sprintf "Question %d %s" i huge in
    let asst_text = Printf.sprintf "Answer %d %s" i huge in
    (* Log user message. *)
    Session.append session (Msg {
      role = "user"; agent = "coder";
      content = `List [ Types.content_block_to_yojson (Types.Text user_text) ];
      usage = None; stop_reason = None;
    });
    Session.append session (Msg {
      role = "assistant"; agent = "coder";
      content = `List [ Types.content_block_to_yojson (Types.Text asst_text) ];
      usage = Some { input_tokens = 1000; output_tokens = 300; cache_read = 0 };
      stop_reason = Some "end_turn";
    });
    msgs := !msgs @ [
      make_msg Config.Coder User user_text;
      make_msg Config.Coder Assistant asst_text;
    ]
  done;
  let budget = Config.safe_buffer_budget () in
  let (kept, evicted) = Runtime.apply_safe_buffer ~budget !msgs in
  Printf.printf "budget tokens: %d\n" budget;
  Printf.printf "total msgs   : %d\n" (List.length !msgs);
  Printf.printf "kept         : %d\n" (List.length kept);
  Printf.printf "evicted      : %d\n" (List.length evicted);
  let manifest = Runtime.build_manifest evicted in
  Printf.printf "manifest.len : %d\n" (String.length manifest);
  assert (List.length evicted > 0);
  assert (List.length kept > 0);
  Printf.printf "\nmanifest preview:\n%s\n"
    (if String.length manifest > 600
     then String.sub manifest 0 600 ^ "…" else manifest);
  (* Now test read_history tool. *)
  let ctx : Tool.run_ctx = {
    session; agent = Coder; cwd = session.cwd;
    run_delegate = None; on_stream = (fun _ -> ());
  } in
  let r = Tool_read_history.run ctx (`Assoc [
    "offset", `Int 0;
    "limit",  `Int 5;
    "types",  `List [ `String "message" ];
    "query",  `String "Question 3"
  ]) in
  Printf.printf "\nread_history result (error=%b):\n%s\n"
    r.is_error
    (if String.length r.content > 600
     then String.sub r.content 0 600 ^ "…" else r.content);
  assert (not r.is_error);
  assert (String.length r.content > 0);
  (* Also expand_index. *)
  let r2 = Tool_read_history.run ctx (`Assoc [
    "expand_index", `Int 3
  ]) in
  Printf.printf "\nexpand_index=3 (length %d):\n%s\n"
    (String.length r2.content)
    (String.sub r2.content 0 (min 200 (String.length r2.content)));
  print_endline "\nOK"
