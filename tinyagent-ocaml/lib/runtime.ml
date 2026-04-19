(* Top-level agent runtime:
   - build_request (with safe-buffer eviction + manifest)
   - stream from provider, collect deltas
   - on tool_use: execute, append, resume
   - delegate support: push/pop agent stack, run sub-agent, return its text *)

(* ~~~~~~~~~~~~~~~~~~~~ Callbacks & options ~~~~~~~~~~~~~~~~~~~~ *)

type callbacks = {
  on_text : string -> unit;          (* assistant text tokens *)
  on_tool_start : string -> Yojson.Safe.t -> unit;
  on_tool_end   : string -> Types.tool_result -> unit;
  on_agent_switch : Config.agent_kind -> unit;
  on_status : string -> unit;        (* footer activity *)
  cancel : bool ref;                 (* set to true to cancel streaming *)
}

let null_callbacks () : callbacks = {
  on_text = (fun _ -> ());
  on_tool_start = (fun _ _ -> ());
  on_tool_end = (fun _ _ -> ());
  on_agent_switch = (fun _ -> ());
  on_status = (fun _ -> ());
  cancel = ref false;
}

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
  let used = ref 0 in
  let start = ref n in
  for i = n - 1 downto 0 do
    let t = rough_tokens arr.(i) in
    if !used + t <= budget then begin
      used := !used + t;
      start := i
    end
  done;
  let kept = Array.sub arr !start (n - !start) |> Array.to_list in
  let evicted = Array.sub arr 0 !start |> Array.to_list in
  (kept, evicted)

(* Build the manifest describing evicted entries. *)
let build_manifest (evicted : Types.message list) : string =
  match evicted with
  | [] -> ""
  | _ ->
      let n = List.length evicted in
      let previews = List.mapi (fun i (m : Types.message) ->
        let text = List.filter_map (function
          | Types.Text s -> Some s
          | Types.Tool_use { name; _ } -> Some (Printf.sprintf "(tool_use %s)" name)
          | Types.Tool_result { content; _ } -> Some (Printf.sprintf "(tool_result: %s)"
                                                        (Util.truncate_preview ~max_bytes:80 content))
          | _ -> None) m.content
          |> String.concat " "
        in
        Printf.sprintf "  %d [%s/%s]: %s" i
          (Config.agent_kind_to_string m.agent)
          (Types.role_to_string m.role)
          (Util.truncate_preview ~max_bytes:120 text)
      ) evicted |> String.concat "\n" in
      Printf.sprintf
        "Entries 0..%d have been evicted from the safe buffer.\n\
         Call `read_history` to fetch any of them.\n\
         Previews:\n%s" (n - 1) previews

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

(* ~~~~~~~~~~~~~~~~~~~~ Streaming dispatch ~~~~~~~~~~~~~~~~~~~~ *)

let stream_provider (spec : Agent.spec) ~system ~messages ~tools ~max_tokens
                    ~on_delta ~cancel : int =
  match spec.provider with
  | Anthropic ->
      Anthropic.stream ~system ~messages ~tools ~model:spec.model ~max_tokens
                       ~on_delta ~cancel
  | Groq_ ->
      Groq.stream ~system ~messages ~tools ~model:spec.model ~max_tokens
                  ~on_delta ~cancel

(* ~~~~~~~~~~~~~~~~~~~~ One round-trip (request → response) ~~~~~~~~~~~~~~~~~~~~ *)

let run_one_round (spec : Agent.spec) (session : Session.t)
                  (history : Types.message list)
                  (cb : callbacks) : Types.message * Types.stop_reason =
  let budget = Config.safe_buffer_budget spec.kind in
  let (kept, evicted) = apply_safe_buffer ~budget history in
  let manifest = build_manifest evicted in
  let task_md = match Tasks.find_active session.id with
    | Some t -> Tasks.render_markdown t
    | None -> "none" in
  let system = Agent.render_prompt spec ~session ~manifest ~task_md in
  let tools = Tool.to_wire spec.tools in
  let max_tokens = Config.max_tokens_for spec.kind in
  let a = new_acc () in
  cb.on_status "streaming";
  let _ = stream_provider spec ~system ~messages:kept ~tools ~max_tokens
    ~on_delta:(fun d -> handle_delta a cb d)
    ~cancel:cb.cancel in
  cb.on_status "idle";
  let blocks = acc_to_blocks a in
  let stop = match a.err with
    | Some msg ->
        cb.on_text ("\n[error: " ^ msg ^ "]\n");
        Types.End_turn
    | None -> a.stop
  in
  let blocks =
    match a.err with
    | Some msg -> blocks @ [ Types.Text ("\n[error: " ^ msg ^ "]\n") ]
    | None -> blocks
  in
  let msg : Types.message = {
    role = Assistant;
    agent = spec.kind;
    content = blocks;
  } in
  (* Log the assistant message. *)
  let content_json = `List (List.map Types.content_block_to_yojson blocks) in
  Session.append session (Msg {
    role = "assistant"; agent = Config.agent_kind_to_string spec.kind;
    content = content_json;
    usage = Some a.usage;
    stop_reason = Some (Types.stop_reason_to_string stop);
  });
  (msg, stop)

(* ~~~~~~~~~~~~~~~~~~~~ Tool execution ~~~~~~~~~~~~~~~~~~~~ *)

let execute_tool_uses (spec : Agent.spec) (session : Session.t)
                      (msg : Types.message) (cb : callbacks)
                      ~(run_delegate : Config.agent_kind -> string -> string)
                      : Types.message =
  let results = List.filter_map (fun (cb_block : Types.content_block) ->
    match cb_block with
    | Types.Tool_use { call_id; name; input } ->
        let agent_s = Config.agent_kind_to_string spec.kind in
        Session.append session (Tool_use { call_id; name; input; agent = agent_s });
        cb.on_tool_start name input;
        cb.on_status (Printf.sprintf "%s(…)" name);
        let ctx : Tool.run_ctx = {
          session;
          agent = spec.kind;
          cwd = session.cwd;
          run_delegate = Some run_delegate;
          on_stream = (fun _ -> ());  (* tool_bash already handles streaming to TUI via this, but we keep scrollback uncluttered *)
        } in
        let result =
          match Tool.find spec.tools name with
          | None ->
              Types.err_result ("unknown tool: " ^ name)
          | Some t ->
              (try t.run ctx input
               with e -> Types.err_result ("tool crashed: " ^ Printexc.to_string e))
        in
        Session.append session (Tool_result {
          call_id;
          is_error = result.is_error;
          content = result.content;
          truncated = result.truncated;
          original_bytes = result.original_bytes;
        });
        cb.on_tool_end name result;
        cb.on_status "idle";
        Some (Types.mk_tool_result ~call_id ~content:result.content
                ~is_error:result.is_error)
    | _ -> None
  ) msg.content in
  { role = User; agent = spec.kind; content = results }

(* ~~~~~~~~~~~~~~~~~~~~ Agent loop ~~~~~~~~~~~~~~~~~~~~ *)

(* Forward decl trick: mutual recursion between agent_loop and run_delegate. *)
let rec run_agent (session : Session.t) (spec : Agent.spec)
                  (initial_history : Types.message list)
                  (cb : callbacks) : string =
  cb.on_agent_switch spec.kind;
  let history = ref initial_history in
  let final_text = ref "" in
  let running = ref true in
  while !running do
    if !(cb.cancel) then running := false
    else begin
      let (asst_msg, stop) = run_one_round spec session !history cb in
      history := !history @ [ asst_msg ];
      (* Capture final text for return. *)
      let txt = List.filter_map (function Types.Text s -> Some s | _ -> None)
                  asst_msg.content |> String.concat "" in
      if txt <> "" then final_text := txt;
      match stop with
      | Types.Tool_use ->
          let run_delegate (target : Config.agent_kind) (brief : string) : string =
            Session.append session (Delegate_start {
              from_ = Config.agent_kind_to_string spec.kind;
              to_ = Config.agent_kind_to_string target;
              brief;
            });
            let sub_spec = Agent.spec_for target in
            (* Sub-agent gets its own clean history: just the brief. *)
            let sub_history : Types.message list = [
              { role = User; agent = target;
                content = [ Text brief ] }
            ] in
            let summary = run_agent session sub_spec sub_history cb in
            Session.append session (Delegate_end {
              parent_call_id = "";  (* not tracked separately yet *)
              summary;
            });
            cb.on_agent_switch spec.kind;
            summary
          in
          let user_msg = execute_tool_uses spec session asst_msg cb ~run_delegate in
          history := !history @ [ user_msg ]
      | _ -> running := false
    end
  done;
  !final_text

(* ~~~~~~~~~~~~~~~~~~~~ Entry from user ~~~~~~~~~~~~~~~~~~~~ *)

let user_turn (session : Session.t) (spec : Agent.spec)
              (prior_history : Types.message list)
              (user_text : string)
              (cb : callbacks) : Types.message list =
  let user_msg : Types.message = {
    role = User; agent = spec.kind;
    content = [ Types.Text user_text ];
  } in
  Session.append session (Msg {
    role = "user"; agent = Config.agent_kind_to_string spec.kind;
    content = `List [ Types.content_block_to_yojson (Types.Text user_text) ];
    usage = None; stop_reason = None;
  });
  let history = prior_history @ [ user_msg ] in
  let _ = run_agent session spec history cb in
  (* Reload from session file for durability. *)
  Session.reconstruct_messages session
