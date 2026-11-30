(* Top-level agent runtime:
   - build_request (with safe-buffer eviction + manifest)
   - stream from provider, collect deltas
   - on tool_use: execute, append, resume
   - delegate support: push/pop agent stack, run sub-agent, return its text *)

(* ~~~~~~~~~~~~~~~~~~~~ Callbacks ~~~~~~~~~~~~~~~~~~~~ *)

type callbacks = {
  on_text : string -> unit;                         (* assistant text tokens *)
  on_tool_start : string -> Yojson.Safe.t -> unit;
  on_tool_output : string -> unit;                  (* streamed tool output *)
  on_tool_end   : string -> Types.tool_result -> unit;
  on_agent_switch : Config.agent_kind -> unit;
  cancel : bool ref;                                (* set by SIGINT *)
}

(* Model round-trips per agent loop before stopping with "loop_cap". *)
let max_rounds = 50

(* Rough token estimate: 4 chars/token.  Good enough for eviction. *)
let rough_tokens (m : Types.message) : int =
  let total = List.fold_left (fun acc b ->
    acc + (match b with
      | Types.Text s -> String.length s
      | Types.Thinking s -> String.length s
      | Types.Tool_use { input; _ } -> String.length (Yojson.Safe.to_string input) + 32
      | Types.Tool_result { content; _ } -> String.length content + 16)
  ) 0 m.content in
  (total / 4) + 1

(* Split messages into (kept-tail, evicted-head) so the tail fits in budget.
   Newest first; walk from end. *)
let apply_safe_buffer ~budget (msgs : Types.message list) : Types.message list * Types.message list =
  let arr = Array.of_list msgs in
  let n = Array.length arr in
  (* newest first; stop at the first message that doesn't fit *)
  let rec fit i used =
    if i < 0 then 0
    else
      let used = used + rough_tokens arr.(i) in
      if used > budget then i + 1 else fit (i - 1) used
  in
  let start = ref (fit (n - 1) 0) in
  let kept = Array.sub arr !start (n - !start) |> Array.to_list in
  let evicted = Array.sub arr 0 !start |> Array.to_list in
  (kept, evicted)

(* The manifest for messages that fell out of the safe buffer. Previews are
   labelled by role only: read_history indexes JSONL entries, not
   messages, so message positions would be misleading as indices. *)
let build_manifest ~log_entries (evicted : Types.message list) : string =
  match evicted with
  | [] -> ""
  | _ ->
      let previews = List.map (fun (m : Types.message) ->
        let text = List.filter_map (function
          | Types.Text s -> Some s
          | Types.Tool_use { name; _ } -> Some (Printf.sprintf "(tool_use %s)" name)
          | Types.Tool_result { content; _ } -> Some (Printf.sprintf "(tool_result: %s)"
                                                        (Util.truncate_preview ~max_bytes:80 content))
          | _ -> None) m.content
          |> String.concat " "
        in
        Printf.sprintf "  - [%s/%s] %s"
          (Config.agent_kind_to_string m.agent)
          (Types.role_to_string m.role)
          (Util.truncate_preview ~max_bytes:120 text)
      ) evicted |> String.concat "\n" in
      Printf.sprintf
        "The oldest %d messages of this conversation are no longer in context.\n\
         The session log has entries 0..%d; call `read_history` (offset/limit, \
         types, role, query) to fetch summaries, `expand_index` for one full entry.\n\
         Previews of the evicted messages, oldest first:\n%s"
        (List.length evicted) (max 0 (log_entries - 1)) previews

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

let run_one_round (spec : Agent.spec) (session : Session.t)
                  (history : Types.message list)
                  (cb : callbacks) : Types.message * Types.stop_reason =
  let (kept, evicted) = apply_safe_buffer ~budget:(Config.safe_buffer_budget ()) history in
  let manifest =
    if evicted = [] then ""
    else build_manifest ~log_entries:(List.length (Session.load_entries session)) evicted in
  let task_md = match Tasks.find_active session.id with
    | Some t -> Tasks.render_markdown t
    | None -> "none" in
  let req : Types.request = {
    system = Agent.render_prompt spec ~cwd:session.cwd ~manifest ~task_md;
    messages = kept;
    tools = Tool.to_wire spec.tools;
    model = spec.model;
  } in
  let a = new_acc () in
  let resp = Provider.stream spec.provider req
    ~on_delta:(fun d -> handle_delta a cb d) ~cancel:cb.cancel in
  (* A failed request is not part of the conversation: report it and abort
     the turn without logging an assistant message. *)
  (match Provider.error_message resp, a.err with
   | Some msg, _ | None, Some msg -> raise (Types.Provider_error msg)
   | None, None -> ());
  let blocks, stop =
    if resp.cancelled then
      (* keep streamed text; drop half-received tool calls *)
      (List.filter (function Types.Text _ -> true | _ -> false) (acc_to_blocks a), Types.Cancelled)
    else (acc_to_blocks a, a.stop) in
  let msg : Types.message = { role = Assistant; agent = spec.kind; content = blocks } in
  (* never log an empty assistant message *)
  if blocks <> [] then
    Session.append session (Msg {
      role = "assistant"; agent = Config.agent_kind_to_string spec.kind;
      content = `List (List.map Types.content_block_to_yojson blocks);
      usage = Some a.usage;
      stop_reason = Some (Types.stop_reason_to_string stop);
    });
  (msg, stop)

(* ~~~~~~~~~~~~~~~~~~~~ Tool execution ~~~~~~~~~~~~~~~~~~~~ *)

(* Every logged tool_use gets a result, also after a cancel. *)
let execute_tool_uses (spec : Agent.spec) (session : Session.t)
                      (calls : (string * string * Yojson.Safe.t) list) (cb : callbacks)
                      ~(run_delegate : parent_call_id:string -> Config.agent_kind -> string -> string)
                      : Types.message =
  let agent = Config.agent_kind_to_string spec.kind in
  let results = List.map (fun (call_id, name, input) ->
    Session.append session (Tool_use { agent; call_id; name; input });
    let result =
      if !(cb.cancel) then Types.err_result "cancelled by user before it ran"
      else begin
        cb.on_tool_start name input;
        let ctx : Tool.run_ctx = {
          session;
          agent = spec.kind;
          run_delegate = Some (run_delegate ~parent_call_id:call_id);
          on_stream = cb.on_tool_output;
          cancel = cb.cancel;
        } in
        let r =
          match Tool.find spec.tools name with
          | None -> Types.err_result ("unknown tool: " ^ name)
          | Some t ->
              (try t.run ctx input with
               | (Types.Provider_error _ | Config.Missing_key _) as e -> raise e
               | e -> Types.err_result ("tool crashed: " ^ Printexc.to_string e))
        in
        cb.on_tool_end name r;
        r
      end
    in
    Session.append session (Tool_result {
      agent; call_id;
      is_error = result.is_error;
      content = result.content;
      truncated = result.truncated;
      original_bytes = result.original_bytes;
    });
    Types.mk_tool_result ~call_id ~content:result.content ~is_error:result.is_error
  ) calls in
  { role = User; agent = spec.kind; content = results }

(* ~~~~~~~~~~~~~~~~~~~~ Agent loop ~~~~~~~~~~~~~~~~~~~~ *)

(* Runs [spec] until a round has no tool calls. Returns its final text and
   the stop reason that ended the loop. *)
let rec run_agent (session : Session.t) (spec : Agent.spec)
                  (initial_history : Types.message list)
                  (cb : callbacks) : string * Types.stop_reason =
  cb.on_agent_switch spec.kind;
  let from_ = Config.agent_kind_to_string spec.kind in
  let run_delegate ~parent_call_id (target : Config.agent_kind) (brief : string) =
    let to_ = Config.agent_kind_to_string target in
    Session.append session (Delegate_start { from_; to_; parent_call_id; brief });
    (* The sub-agent starts clean: just the brief. *)
    let sub_history : Types.message list =
      [ { role = User; agent = target; content = [ Text brief ] } ] in
    let close summary =
      Session.append session (Delegate_end { from_; to_; parent_call_id; summary });
      cb.on_agent_switch spec.kind
    in
    match run_agent session (Agent.spec_for target) sub_history cb with
    | (summary, _) -> close summary; summary
    | exception e -> close ("[delegate failed: " ^ Printexc.to_string e ^ "]"); raise e
  in
  let rec loop round history final_text =
    if !(cb.cancel) then (final_text, Types.Cancelled)
    else if round >= max_rounds then (final_text, Types.Loop_cap)
    else
      let (asst_msg, stop) = run_one_round spec session history cb in
      let final_text =
        match List.filter_map (function Types.Text s -> Some s | _ -> None)
                asst_msg.content with
        | [] -> final_text
        | ts -> String.concat "" ts
      in
      let history = history @ [ asst_msg ] in
      (* Run tools whenever the turn has any, whatever stop_reason says:
         some compatible servers report `stop` alongside tool calls. *)
      match List.filter_map (fun (b : Types.content_block) ->
              match b with
              | Tool_use { call_id; name; input } -> Some (call_id, name, input)
              | _ -> None) asst_msg.content with
      | [] -> (final_text, stop)
      | calls ->
          let results = execute_tool_uses spec session calls cb ~run_delegate in
          loop (round + 1) (history @ [ results ]) final_text
  in
  loop 0 initial_history ""

(* ~~~~~~~~~~~~~~~~~~~~ Entry from user ~~~~~~~~~~~~~~~~~~~~ *)

(* Log the user's message, run the agent to completion. Returns the stop
   reason that ended the turn. Raises [Types.Provider_error] on failure.
   Keys are checked by the caller before anything is written. *)
let user_turn (session : Session.t) (spec : Agent.spec)
              (prior_history : Types.message list)
              (user_text : string)
              (cb : callbacks) : Types.stop_reason =
  let user_msg : Types.message = {
    role = User; agent = spec.kind;
    content = [ Types.Text user_text ];
  } in
  Session.append session (Msg {
    role = "user"; agent = Config.agent_kind_to_string spec.kind;
    content = `List [ Types.content_block_to_yojson (Types.Text user_text) ];
    usage = None; stop_reason = None;
  });
  snd (run_agent session spec (prior_history @ [ user_msg ]) cb)
