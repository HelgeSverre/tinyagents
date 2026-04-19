(* Static defaults; tunable via env vars. *)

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

(* Models per agent. Override via env. *)
let coder_model () =
  Util.env ~default:"claude-opus-4-7" "TINYAGENT_CODER_MODEL"

let planner_model () =
  Util.env ~default:"claude-opus-4-7" "TINYAGENT_PLANNER_MODEL"

let explorer_model () =
  Util.env ~default:"meta-llama/llama-4-scout-17b-16e-instruct" "TINYAGENT_EXPLORER_MODEL"

let anthropic_base () = Util.env ~default:"https://api.anthropic.com" "ANTHROPIC_BASE_URL"
let groq_base      () = Util.env ~default:"https://api.groq.com/openai/v1" "GROQ_BASE_URL"
let anthropic_version = "2023-06-01"

(* Context windows — used for safe-buffer budget. *)
let context_window_for agent =
  match agent with
  | Coder | Planner -> 200_000    (* Claude Opus *)
  | Explorer        -> 128_000    (* Llama Scout *)

(* 30% of the model's context window for safe buffer. *)
let safe_buffer_ratio = 0.30

let safe_buffer_budget agent =
  int_of_float (float_of_int (context_window_for agent) *. safe_buffer_ratio)

let max_tokens_for agent =
  match agent with
  | Coder | Planner -> 8192
  | Explorer        -> 4096

(* API keys. *)
let anthropic_key () = Util.env_opt "ANTHROPIC_API_KEY"
let groq_key      () = Util.env_opt "GROQ_API_KEY"
