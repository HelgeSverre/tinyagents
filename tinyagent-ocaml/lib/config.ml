(* Configuration — everything comes from the environment (SPEC → Providers). *)

type agent_kind = Explorer | Planner | Coder

let agent_kind_to_string = function
  | Explorer -> "explorer"
  | Planner  -> "planner"
  | Coder    -> "coder"

let agent_kind_of_string = function
  | "explorer" -> Some Explorer
  | "planner"  -> Some Planner
  | "coder"    -> Some Coder
  | _          -> None

let all_agents = [ Explorer; Planner; Coder ]

(* The two wire formats. Anything else (Groq, OpenRouter, Ollama, a proxy)
   is reached by pointing a base URL at one of them. *)
type provider = Openai | Anthropic

let provider_to_string = function Openai -> "openai" | Anthropic -> "anthropic"

exception Unknown_provider of string
exception Missing_key of string           (* carries the env var name *)

(* An env var that is set but empty counts as unset, except where the spec
   gives the empty string a meaning (OPENAI_REASONING_EFFORT). *)
let env_nonempty name =
  match Sys.getenv_opt name with Some "" | None -> None | Some v -> Some v

let first_some = List.find_map (fun f -> f ())

let agent_var kind suffix =
  Printf.sprintf "TINYAGENT_%s_%s"
    (String.uppercase_ascii (agent_kind_to_string kind)) suffix

(* TINYAGENT_<AGENT>_PROVIDER → TINYAGENT_PROVIDER → openai *)
let provider_for kind =
  match first_some [ (fun () -> env_nonempty (agent_var kind "PROVIDER"));
                     (fun () -> env_nonempty "TINYAGENT_PROVIDER") ] with
  | None | Some "openai" -> Openai
  | Some "anthropic" -> Anthropic
  | Some other -> raise (Unknown_provider other)

let default_model provider kind =
  match provider, kind with
  | Openai, _ -> "gpt-6-luna"
  | Anthropic, Explorer -> "claude-haiku-5-5"
  | Anthropic, (Planner | Coder) -> "claude-opus-5-5"

(* TINYAGENT_<AGENT>_MODEL → TINYAGENT_MODEL → provider default *)
let model_for kind =
  match first_some [ (fun () -> env_nonempty (agent_var kind "MODEL"));
                     (fun () -> env_nonempty "TINYAGENT_MODEL") ] with
  | Some m -> m
  | None -> default_model (provider_for kind) kind

(* Fail at startup on a typo'd provider, not halfway through a delegate. *)
let validate () = List.iter (fun k -> ignore (provider_for k)) all_agents

let strip_trailing_slash s =
  if Util.ends_with ~suffix:"/" s then String.sub s 0 (String.length s - 1) else s

let base_url = function
  | Openai ->
      strip_trailing_slash (Util.env ~default:"https://api.openai.com/v1" "OPENAI_BASE_URL")
  | Anthropic ->
      strip_trailing_slash (Util.env ~default:"https://api.anthropic.com" "ANTHROPIC_BASE_URL")

let key_var = function Openai -> "OPENAI_API_KEY" | Anthropic -> "ANTHROPIC_API_KEY"

(* Read lazily, at the first request — so --help and --resume replay work
   without keys. *)
let api_key provider =
  let var = key_var provider in
  match env_nonempty var with Some k -> k | None -> raise (Missing_key var)

let anthropic_version = "2023-06-01"

(* Unset → "none" (required for function tools on OpenAI reasoning models);
   set to "" → omit the field. *)
let reasoning_effort () =
  match Sys.getenv_opt "OPENAI_REASONING_EFFORT" with
  | None -> Some "none"
  | Some "" -> None
  | Some v -> Some v

let max_output_tokens = 32_000

let context_window () =
  match Option.bind (env_nonempty "TINYAGENT_CONTEXT_WINDOW") int_of_string_opt with
  | Some n when n > 0 -> n
  | _ -> 1_000_000

(* 30% of the context window for the safe buffer. *)
let safe_buffer_ratio = 0.30

let safe_buffer_budget () =
  int_of_float (float_of_int (context_window ()) *. safe_buffer_ratio)
