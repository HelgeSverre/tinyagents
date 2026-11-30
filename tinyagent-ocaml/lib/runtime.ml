(* Top-level agent runtime:
   - build_request (with safe-buffer eviction + manifest)
   - stream from provider, collect deltas
   - on tool_use: execute, append, resume
   - delegate support: push/pop agent stack, run sub-agent, return its text *)

(* ~~~~~~~~~~~~~~~~~~~~ Callbacks ~~~~~~~~~~~~~~~~~~~~ *)

type callbacks = {
  on_round_start : Config.agent_kind -> unit;       (* a model round-trip begins *)
  on_text : string -> unit;                         (* assistant text tokens *)
  on_tool_start : string -> Yojson.Safe.t -> unit;
  on_tool_end : string -> Yojson.Safe.t -> Types.tool_result -> unit;
  on_delegate_start : unit -> unit;                 (* a sub-agent actually starts *)
  cancel : bool ref;                                (* set by SIGINT *)
}

(* Model round-trips per agent loop before stopping with "loop_cap". *)
let max_rounds = 50
let loop_cap_message = Printf.sprintf "stopped after %d model round-trips" max_rounds

(* Split [agent]'s entries into (kept, evicted). Newest first, stop at the
   first entry that doesn't fit; then start the request at a user turn
   (rule 0), moving anything before it to the evicted side. *)
let apply_safe_buffer ~budget (entries : Session.request_entry list) =
  let rec fit used kept = function
    | [] -> (kept, [])
    | (e : Session.request_entry) :: older ->
        if used + e.tokens > budget then (kept, List.rev (e :: older))
        else fit (used + e.tokens) (e :: kept) older
  in
  let kept, evicted = fit 0 [] (List.rev entries) in
  let rec start_at_user dropped = function
    | e :: rest when not (Session.is_user_turn e) -> start_at_user (e :: dropped) rest
    | kept -> (kept, evicted @ List.rev dropped)
  in
  start_at_user [] kept

(* The history manifest (SPEC → Safe buffer): one line, [last] the newest
   log index. It invites a read_history call only when something was
   dropped. *)
let build_manifest ~last (evicted : Session.request_entry list) : string =
  match List.rev evicted with
  | [] -> Printf.sprintf "History: entries 0..%d are all in context." last
  | newest :: _ ->
      Printf.sprintf
        "History: entries 0..%d are not in context; call read_history to fetch them. \
         Entries %d..%d follow."
        newest.index (newest.index + 1) last

(* ~~~~~~~~~~~~~~~~~~~~ Delta accumulator ~~~~~~~~~~~~~~~~~~~~ *)

(* Accumulates streaming deltas into a list of content blocks + stop/usage. *)
type acc = {
  mutable text_buf : Buffer.t;
  (* Tool call ordering: preserve insertion order (tool_uses list is reversed at end). *)
  mutable tool_uses : (string * string * Buffer.t) list;   (* (id, name, input_json_buf) *)
  mutable stop : Types.stop_reason;
  mutable usage : Types.usage;
  mutable err : string option;
}

let new_acc () = {
  text_buf = Buffer.create 512;
  tool_uses = [];
  stop = Types.End_turn;
  usage = Types.zero_usage;
  err = None;
}

let handle_delta (a : acc) (cb : callbacks) (d : Types.delta) =
  match d with
  | Types.D_text s ->
      Buffer.add_string a.text_buf s;
      cb.on_text s
  | Types.D_tool_use_start { call_id; name } ->
      if not (List.exists (fun (id, _, _) -> id = call_id) a.tool_uses) then
        a.tool_uses <- a.tool_uses @ [ (call_id, name, Buffer.create 64) ]
  | Types.D_tool_use_input_delta { call_id; json_chunk } ->
      (match List.find_opt (fun (id, _, _) -> id = call_id) a.tool_uses with
       | Some (_, _, buf) -> Buffer.add_string buf json_chunk
       | None -> ())
  | Types.D_message_start | Types.D_content_block_stop -> ()
  | Types.D_message_stop { stop_reason; usage } ->
      a.stop <- stop_reason;
      if usage.Types.output_tokens > 0 || usage.input_tokens > 0 then
        a.usage <- usage
  | Types.D_thinking _ -> ()
  | Types.D_error msg ->
      a.err <- Some msg

(* Collect the accumulator into a content_block list. *)
let acc_to_blocks (a : acc) : Types.content_block list =
  let text = Buffer.contents a.text_buf in
  let blocks = if text = "" then [] else [ Types.Text text ] in
  let tus = List.map (fun (call_id, name, buf) ->
    let raw = Buffer.contents buf in
    let input =
      if raw = "" then `Assoc []
      else try Yojson.Safe.from_string raw with _ -> `String raw
    in
    Types.mk_tool_use ~call_id ~name ~input
  ) a.tool_uses in
  blocks @ tus

(* ~~~~~~~~~~~~~~~~~~~~ One round-trip (request → response) ~~~~~~~~~~~~~~~~~~~~ *)

(* Every request is rebuilt from the log (SPEC → Rebuilding a request). *)
let run_one_round (spec : Agent.spec) (session : Session.t) (cb : callbacks)
    : Types.message * Types.stop_reason =
  let entries = Session.request_entries ~agent:spec.kind session in
  let kept, evicted = apply_safe_buffer ~budget:(Config.safe_buffer_budget ()) entries in
  let task_md = match Tasks.find_active session.id with
    | Some t -> Tasks.render_markdown t
    | None -> "none" in
  let req : Types.request = {
    system = Agent.render_prompt spec ~cwd:session.cwd ~manifest:(build_manifest ~last:(Session.last_index session) evicted) ~task_md;
    messages = Session.to_messages ~agent:spec.kind kept;
    tools = Tool.to_wire spec.tools;
    model = spec.model;
  } in
  cb.on_round_start spec.kind;
  let a = new_acc () in
  let resp = Provider.stream spec.provider req
    ~on_delta:(fun d -> handle_delta a cb d) ~cancel:cb.cancel in
  (* A failed request is not part of the conversation: report it and abort
     the turn without logging an assistant message. *)
  (match Provider.error_message ~provider:spec.provider resp, a.err with
   | Some msg, _ | None, Some msg -> raise (Types.Provider_error msg)
   | None, None -> ());
  let blocks, stop =
    if resp.cancelled then
      (* keep streamed text; drop half-received tool calls *)
      (List.filter (function Types.Text _ -> true | _ -> false) (acc_to_blocks a), Types.Cancelled)
    else (acc_to_blocks a, a.stop) in
  let msg : Types.message = { role = Assistant; agent = spec.kind; content = blocks } in
  (* never log an empty assistant message; a cancelled one has no usage *)
  if blocks <> [] then
    Session.append session (Msg {
      role = "assistant"; agent = Config.agent_kind_to_string spec.kind;
      content = `List (List.map Types.content_block_to_yojson blocks);
      usage = (if stop = Types.Cancelled then None else Some a.usage);
      stop_reason = Some (Types.stop_reason_to_string stop);
    });
  (msg, stop)

(* ~~~~~~~~~~~~~~~~~~~~ Tool execution ~~~~~~~~~~~~~~~~~~~~ *)

(* Tools run in order; each call logs its tool_use then its tool_result.
   Every logged tool_use gets a result, also after a cancel. *)
let execute_tool_uses (spec : Agent.spec) (session : Session.t)
                      (calls : (string * string * Yojson.Safe.t) list) (cb : callbacks)
                      ~(run_delegate : parent_call_id:string -> Config.agent_kind -> string -> Types.tool_result) =
  let agent = Config.agent_kind_to_string spec.kind in
  List.iter (fun (call_id, name, input) ->
    Session.append session (Tool_use { agent; call_id; name; input });
    let result =
      if !(cb.cancel) then Types.err_result Types.cancelled_content
      else begin
        cb.on_tool_start name input;
        let ctx : Tool.run_ctx = {
          session;
          agent = spec.kind;
          run_delegate = Some (run_delegate ~parent_call_id:call_id);
          cancel = cb.cancel;
        } in
        let r =
          match Tool.find spec.tools name with
          | None -> Types.err_result ("unknown tool: " ^ name)
          | Some t ->
              (try t.run ctx input with
               | Types.Provider_error msg as e ->
                   (* a sub-agent's provider error ends the delegate, then the turn *)
                   cb.on_tool_end name input (Types.err_result msg); raise e
               | Config.Missing_key _ as e -> raise e
               | e -> Types.err_result ("tool crashed: " ^ Printexc.to_string e))
        in
        cb.on_tool_end name input r;
        r
      end
    in
    Session.append session (Tool_result {
      agent; call_id;
      is_error = result.is_error;
      content = result.content;
      truncated = result.truncated;
      original_bytes = result.original_bytes;
    })) calls

(* ~~~~~~~~~~~~~~~~~~~~ Agent loop ~~~~~~~~~~~~~~~~~~~~ *)

(* Runs [spec] until a round has no tool calls. Returns its final text and
   the stop reason that ended the loop. *)
let rec run_agent (session : Session.t) (spec : Agent.spec) (cb : callbacks)
    : string * Types.stop_reason =
  let from_ = Config.agent_kind_to_string spec.kind in
  let run_delegate ~parent_call_id (target : Config.agent_kind) (brief : string)
      : Types.tool_result =
    let to_ = Config.agent_kind_to_string target in
    (* SPEC → Data model: the brief is logged twice, the second time as the
       sub-agent's own user message, which is what its request is built from *)
    Session.append session (Delegate_start { from_; to_; parent_call_id; brief });
    Session.append session (Msg {
      role = "user"; agent = to_;
      content = `List [ Types.content_block_to_yojson (Types.Text brief) ];
      usage = None; stop_reason = None });
    cb.on_delegate_start ();
    let close summary = Session.append session (Delegate_end { from_; to_; parent_call_id; summary }) in
    match run_agent session (Agent.spec_for target) cb with
    | (summary, Types.Cancelled) -> close summary; Types.err_result Types.cancelled_content
    | (summary, Types.Loop_cap) -> close summary; Types.err_result loop_cap_message
    | (summary, _) -> close summary; Types.ok_result summary
    | exception e -> close ("[delegate failed: " ^ Printexc.to_string e ^ "]"); raise e
  in
  let rec loop round final_text =
    if !(cb.cancel) then (final_text, Types.Cancelled)
    else if round >= max_rounds then (final_text, Types.Loop_cap)
    else
      let (asst_msg, stop) = run_one_round spec session cb in
      let final_text =
        match List.filter_map (function Types.Text s -> Some s | _ -> None)
                asst_msg.content with
        | [] -> final_text
        | ts -> String.concat "" ts
      in
      (* Run tools whenever the turn has any, whatever stop_reason says:
         some compatible servers report `stop` alongside tool calls. *)
      match List.filter_map (fun (b : Types.content_block) ->
              match b with
              | Tool_use { call_id; name; input } -> Some (call_id, name, input)
              | _ -> None) asst_msg.content with
      | [] -> (final_text, stop)
      | calls ->
          execute_tool_uses spec session calls cb ~run_delegate;
          loop (round + 1) final_text
  in
  loop 0 ""

(* ~~~~~~~~~~~~~~~~~~~~ Entry from user ~~~~~~~~~~~~~~~~~~~~ *)

(* Log the user's message, run the agent to completion. Returns the stop
   reason that ended the turn. Raises [Types.Provider_error] on failure.
   Keys are checked by the caller before anything is written. *)
let user_turn (session : Session.t) (spec : Agent.spec) (user_text : string)
    (cb : callbacks) : Types.stop_reason =
  Session.append session (Msg {
    role = "user"; agent = Config.agent_kind_to_string spec.kind;
    content = `List [ Types.content_block_to_yojson (Types.Text user_text) ];
    usage = None; stop_reason = None;
  });
  snd (run_agent session spec cb)
