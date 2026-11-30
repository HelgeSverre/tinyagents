module Tinyagent.Providers.Provider

open System.Threading
open System.Threading.Tasks
open Tinyagent.Providers.Wire

// The one seam between the agent loop and the two wire formats.
let stream (fmt: Format) : Request -> (Delta -> unit) -> CancellationToken -> Task<unit> =
    match fmt with
    | OpenAI    -> Tinyagent.Providers.OpenAI.stream
    | Anthropic -> Tinyagent.Providers.Anthropic.stream

let complete (fmt: Format) : Request -> Task<Result<string, string>> =
    match fmt with
    | OpenAI    -> Tinyagent.Providers.OpenAI.complete
    | Anthropic -> Tinyagent.Providers.Anthropic.complete
