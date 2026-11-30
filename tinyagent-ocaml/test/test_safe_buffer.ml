(* Non-LLM assertions: safe-buffer eviction, read_history, request repair,
   ids and timestamps. Runs against a throwaway HOME, never the real one. *)
open Tinyagent_lib

let make_msg agent role text : Types.message =
  { role; agent; content = [ Types.Text text ] }

let tmp_home () =
  let dir = Filename.temp_file "tinyagent-test" "" in
  Sys.remove dir;
  Unix.mkdir dir 0o700;
  Unix.putenv "HOME" dir;
  dir

let test_safe_buffer_and_history () =
  let session = Session.create ~cwd:"/tmp" ~agent:"coder" ~model:"gpt-6-luna" () in
  (* 50 pseudo-turns of ~50k chars each: ~1.25M tokens against a 300k budget. *)
  let huge = String.make 50_000 'x' in
  let msgs = ref [] in
  for i = 1 to 50 do
    let user_text = Printf.sprintf "Question %d %s" i huge in
    let asst_text = Printf.sprintf "Answer %d %s" i huge in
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
    msgs := !msgs @ [ make_msg Config.Coder User user_text; make_msg Config.Coder Assistant asst_text ]
  done;
  ignore !msgs;
  let budget = Config.safe_buffer_budget () in
  let entries = Session.request_entries ~agent:Coder session in
  assert (List.length entries = 100);
  let kept, evicted = Runtime.apply_safe_buffer ~budget entries in
  Printf.printf "budget %d tokens; %d entries, %d kept, %d evicted\n"
    budget (List.length entries) (List.length kept) (List.length evicted);
  assert (evicted <> [] && kept <> []);
  assert (List.length kept + List.length evicted = List.length entries);
  (* the kept tail fits; the walk stopped at the first entry that didn't
     (rule 0 may then move one more assistant entry to the evicted side) *)
  let sum = List.fold_left (fun n (e : Session.request_entry) -> n + e.tokens) 0 in
  let n = List.length evicted in
  let e1 = List.nth evicted (n - 1) and e2 = List.nth evicted (n - 2) in
  assert (sum kept <= budget && sum kept + e1.tokens + e2.tokens > budget);
  (* rule 0: the request starts at a user turn *)
  assert (Session.is_user_turn (List.hd kept));
  let last = Session.last_index session in
  let k = (List.nth evicted (List.length evicted - 1)).index in
  assert (Runtime.build_manifest ~last evicted
          = Printf.sprintf "History: entries 0..%d are not in context; call read_history \
                            to fetch them. Entries %d..%d follow." k (k + 1) last);
  assert (Runtime.build_manifest ~last:7 [] = "History: entries 0..7 are all in context.");
  let ctx : Tool.run_ctx = {
    session; agent = Coder; run_delegate = None; cancel = ref false;
  } in
  let r = Tool_read_history.run ctx (`Assoc [
    "offset", `Int 0; "limit", `Int 5;
    "types", `List [ `String "message" ]; "query", `String "question 3" ]) in
  assert (not r.is_error && Util.starts_with ~prefix:"[" r.content);
  assert (Str.string_match (Str.regexp {|\[[0-9]+\] [0-9T:.-]+Z message coder/user: |}) r.content 0);
  (* offset is an entry index; limit caps the result *)
  let r3 = Tool_read_history.run ctx (`Assoc [ "offset", `Int 10; "limit", `Int 2 ]) in
  assert (List.map (fun l -> String.sub l 0 4) (String.split_on_char '\n' r3.content)
          = [ "[10]"; "[11]" ]);
  let r2 = Tool_read_history.run ctx (`Assoc [ "expand_index", `Int 3 ]) in
  assert (not r2.is_error && (Yojson.Safe.from_string r2.content |> Yojson.Safe.Util.member "type")
                             = `String "message");
  (* resume works from the .jsonl alone *)
  let files = Sys.readdir (Util.sessions_dir ()) |> Array.to_list in
  assert (List.for_all (fun f -> not (Util.ends_with ~suffix:".meta.json" f)) files);
  match Session.resume session.id with
  | Some s ->
      assert (s.cwd = "/tmp" && s.agent = "coder");
      assert ((Session.last_usage ~agent:Coder s).output_tokens = 300)
  | None -> assert false

let tu id : Types.content_block = Types.mk_tool_use ~call_id:id ~name:"bash" ~input:(`Assoc [])
let tr id : Types.content_block = Types.mk_tool_result ~call_id:id ~content:"ok" ~is_error:false
let msg role content : Types.message = { role; agent = Coder; content }

let results (m : Types.message) =
  List.filter_map (function
    | Types.Tool_result { call_id; is_error; _ } -> Some (call_id, is_error) | _ -> None) m.content

let test_repair () =
  let open Types in
  (* rule 2: dangling tool_use gets a synthetic error result *)
  (match Provider.sanitize [ msg User [ Text "hi" ]; msg Assistant [ tu "a" ] ] with
   | [ _; _; last ] -> assert (results last = [ ("a", true) ])
   | _ -> assert false);
  (* rule 3: orphan result removed; rule 4: duplicate call ids keep the first *)
  let out = Provider.sanitize [
    msg User [ tr "zz"; Text "hi" ];
    msg Assistant [ tu "a" ]; msg User [ tr "a"; tr "a" ];
    msg Assistant [ tu "a"; tu "b" ]; msg User [ tr "b" ] ] in
  (match out with
   | [ u; _; r1; a2; r2 ] ->
       assert (results u = []);
       assert (results r1 = [ ("a", false) ]);
       assert (List.length a2.content = 1);
       assert (results r2 = [ ("b", false) ])
   | l -> Printf.printf "got %d messages\n" (List.length l); assert false);
  (* rule 5: same-role messages merge, tool results lead *)
  (match Provider.sanitize [
     msg User [ Text "q" ]; msg Assistant [ tu "c" ];
     msg User [ Text "also" ]; msg User [ tr "c" ] ] with
   | [ _; _; m ] ->
       (match m.content with Tool_result _ :: Text _ :: [] -> () | _ -> assert false)
   | _ -> assert false)

(* A sub-agent's request: its briefs plus its own entries, nothing else. *)
let test_delegate_entries () =
  let s = Session.create ~cwd:"/tmp" ~agent:"coder" ~model:"m" () in
  let say agent role text = Session.append s (Msg {
    role; agent; content = `List [ Types.content_block_to_yojson (Types.Text text) ];
    usage = None; stop_reason = None }) in
  say "coder" "user" "hi";
  Session.append s (Delegate_start { from_ = "coder"; to_ = "explorer"; parent_call_id = "c1"; brief = "look" });
  say "explorer" "assistant" "found";
  Session.append s (Delegate_end { from_ = "coder"; to_ = "explorer"; parent_call_id = "c1"; summary = "found" });
  let texts agent =
    Session.request_entries ~agent s |> Session.to_messages ~agent
    |> List.concat_map (fun (m : Types.message) ->
         List.filter_map (function Types.Text t -> Some t | _ -> None) m.content) in
  (* legacy log: no explorer user message, the delegate_start stands in *)
  assert (texts Explorer = [ "look"; "found" ]);
  assert (texts Coder = [ "hi" ]);
  (* current log: the brief is also the explorer's user message, used once *)
  Session.append s (Delegate_start { from_ = "coder"; to_ = "explorer"; parent_call_id = "c2"; brief = "again" });
  say "explorer" "user" "again";
  say "explorer" "assistant" "done";
  Session.append s (Delegate_end { from_ = "coder"; to_ = "explorer"; parent_call_id = "c2"; summary = "done" });
  assert (texts Explorer = [ "look"; "found"; "again"; "done" ]);
  assert (texts Coder = [ "hi" ])

let test_summaries () =
  let r content = Types.ok_result content in
  assert (Repl.result_summary "bash" `Null (r "a\nb\nexit=0") = "exit=0 · 2 lines");
  assert (Repl.result_summary "read" `Null (r "x:1-1 (of 1)\nhi") = "1 lines");
  assert (Repl.result_summary "write" (`Assoc [ "content", `String "hi" ]) (r "wrote") = "2 bytes");
  assert (Repl.result_summary "grep" `Null (r "") = "no matches");
  assert (Repl.result_summary "bash" `Null (Types.err_result Types.cancelled_content) = "cancelled");
  assert (Repl.arg_summary "grep" (`Assoc [ "pattern", `String "x"; "path", `String "lib" ]) = "x in lib");
  assert (Repl.arg_summary "read_history" (`Assoc []) = "0+20");
  let long = String.make 100 'x' in
  assert (Repl.arg_summary "bash" (`Assoc [ "command", `String long ])
          = String.make 79 'x' ^ "…");
  assert (Repl.arg_summary "bash" (`Assoc [ "command", `String (String.make 80 'x') ])
          = String.make 80 'x');
  assert (Repl.result_summary "read_history" `Null (r "[1] a\n[2] b") = "2 entries")

let test_ids () =
  let id = Util.ulid () in
  assert (String.length id = 26 && Util.starts_with ~prefix:"01" id);
  let ts = Util.iso_now () in
  assert (String.length ts = 24 && ts.[19] = '.' && ts.[23] = 'Z')

let () =
  let home = tmp_home () in
  test_safe_buffer_and_history ();
  test_repair ();
  test_delegate_entries ();
  test_summaries ();
  test_ids ();
  ignore (Sys.command (Printf.sprintf "rm -rf %s" (Filename.quote home)));
  print_endline "OK"
