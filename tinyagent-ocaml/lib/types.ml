(* Core data types. ADTs + hand-rolled JSON codecs: derived codecs default
   to an adjacent-tag encoding that doesn't match Anthropic's
   `{"type":"text",...}` internal-tag convention. *)

type role = User | Assistant

let role_to_string = function User -> "user" | Assistant -> "assistant"
let role_of_string = function
  | "user" -> User | "assistant" -> Assistant
  | s -> failwith ("unknown role: " ^ s)

(* A content block on a message — text, tool_use (model → tool),
   tool_result (tool → model), or thinking (optional). *)
type content_block =
  | Text of string
  | Tool_use of { call_id : string; name : string; input : Yojson.Safe.t }
  | Tool_result of { call_id : string; content : string; is_error : bool }
  | Thinking of string

(* Inline-record constructors can't be called from outside this module, so
   expose smart constructors. *)
let mk_tool_use ~call_id ~name ~input =
  Tool_use { call_id; name; input }

let mk_tool_result ~call_id ~content ~is_error =
  Tool_result { call_id; content; is_error }

let content_block_to_yojson (cb : content_block) : Yojson.Safe.t =
  match cb with
  | Text s ->
      `Assoc [ "type", `String "text"; "text", `String s ]
  | Tool_use { call_id; name; input } ->
      `Assoc [
        "type",  `String "tool_use";
        "id",    `String call_id;
        "name",  `String name;
        "input", input;
      ]
  | Tool_result { call_id; content; is_error } ->
      `Assoc [
        "type",         `String "tool_result";
        "tool_use_id",  `String call_id;
        "content",      `String content;
        "is_error",     `Bool is_error;
      ]
  | Thinking s ->
      `Assoc [ "type", `String "thinking"; "thinking", `String s ]

let content_block_of_yojson (j : Yojson.Safe.t) : content_block =
  let open Yojson.Safe.Util in
  match member "type" j |> to_string with
  | "text" -> Text (member "text" j |> to_string)
  | "tool_use" ->
      Tool_use {
        call_id = member "id" j |> to_string;
        name    = member "name" j |> to_string;
        input   = member "input" j;
      }
  | "tool_result" ->
      let content =
        match member "content" j with
        | `String s -> s
        | `List blocks ->
            (* Anthropic allows tool_result content to be a list of blocks. *)
            blocks
            |> List.map (fun b ->
              match Yojson.Safe.Util.member "text" b with
              | `String s -> s
              | _ -> Yojson.Safe.to_string b)
            |> String.concat ""
        | other -> Yojson.Safe.to_string other
      in
      let is_error =
        match member "is_error" j with `Bool b -> b | _ -> false
      in
      Tool_result {
        call_id = member "tool_use_id" j |> to_string;
        content; is_error;
      }
  | "thinking" -> Thinking (member "thinking" j |> to_string)
  | t -> failwith ("unknown content block type: " ^ t)

(* A message in the conversation history. *)
type message = {
  role    : role;
  content : content_block list;
  agent   : Config.agent_kind;           (* which agent owned this message *)
}

(* Token usage. *)
type usage = { input_tokens : int; output_tokens : int; cache_read : int }
let zero_usage = { input_tokens = 0; output_tokens = 0; cache_read = 0 }

let usage_of_yojson j =
  let open Yojson.Safe.Util in
  let get k = try member k j |> to_int with _ -> 0 in
  { input_tokens  = get "input_tokens";
    output_tokens = get "output_tokens";
    cache_read    = get "cache_read_input_tokens" }

(* The log's neutral shape: {"in","out","cache_read"}. *)
let usage_of_log j =
  let open Yojson.Safe.Util in
  let get k = try member k j |> to_int with _ -> 0 in
  { input_tokens = get "in"; output_tokens = get "out"; cache_read = get "cache_read" }

let usage_to_yojson u : Yojson.Safe.t =
  `Assoc [ "in", `Int u.input_tokens;
           "out", `Int u.output_tokens;
           "cache_read", `Int u.cache_read ]

type stop_reason =
  | End_turn | Tool_use | Max_tokens | Stop_sequence
  | Loop_cap                      (* 50 round-trips in one agent loop *)
  | Cancelled                     (* SIGINT *)
  | Unknown of string

let stop_reason_of_string = function
  | "end_turn" -> End_turn
  | "tool_use" -> Tool_use
  | "max_tokens" -> Max_tokens
  | "stop_sequence" -> Stop_sequence
  | "loop_cap" -> Loop_cap
  | "cancelled" -> Cancelled
  | s -> Unknown s

let stop_reason_to_string = function
  | End_turn -> "end_turn"
  | Tool_use -> "tool_use"
  | Max_tokens -> "max_tokens"
  | Stop_sequence -> "stop_sequence"
  | Loop_cap -> "loop_cap"
  | Cancelled -> "cancelled"
  | Unknown s -> s

(* Result from a tool. *)
type tool_result = {
  content : string;
  is_error : bool;
  truncated : bool;
  original_bytes : int;
}

let ok_result s =
  { content = s; is_error = false; truncated = false; original_bytes = String.length s }

(* The result content of a tool cancelled by SIGINT (SPEC → Data model). *)
let cancelled_content = "[cancelled by user]"

let err_result s =
  { content = s; is_error = true; truncated = false; original_bytes = String.length s }

(* Stream delta event (provider-agnostic). *)
type delta =
  | D_text of string
  | D_tool_use_start of { call_id : string; name : string }
  | D_tool_use_input_delta of { call_id : string; json_chunk : string }
  | D_message_start
  | D_content_block_stop
  | D_message_stop of { stop_reason : stop_reason; usage : usage }
  | D_thinking of string
  | D_error of string

(* One provider request, wire-format neutral. Tools are (name, description,
   JSON Schema) triples straight from the registry. *)
type request = {
  system : string;
  messages : message list;
  tools : (string * string * Yojson.Safe.t) list;
  model : string;
}

(* The provider answered with an error (HTTP status, `{"error":…}` body,
   mid-stream error event) or curl failed. Aborts the turn. *)
exception Provider_error of string
