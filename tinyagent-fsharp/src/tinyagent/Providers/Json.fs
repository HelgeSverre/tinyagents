module Tinyagent.Providers.Json

open System
open System.IO
open System.Text
open System.Text.Json

// Utilities for building and reading JSON without the full ceremony of typed DUs.
// We carry JsonElement around as the structured "any" in tool I/O.

let opts =
    let o = JsonSerializerOptions()
    o.PropertyNamingPolicy <- null
    o.WriteIndented <- false
    o

let jsonString (json: string) : JsonElement =
    (JsonDocument.Parse json).RootElement.Clone()

let elementToString (e: JsonElement) : string =
    use ms = new MemoryStream()
    (
        use w = new Utf8JsonWriter(ms)
        e.WriteTo w
    )
    Encoding.UTF8.GetString(ms.ToArray())

let tryGet (e: JsonElement) (name: string) : JsonElement option =
    let ok, v = e.TryGetProperty name
    if ok then Some v else None

let getString (e: JsonElement) (name: string) : string option =
    match tryGet e name with
    | Some v when v.ValueKind = JsonValueKind.String -> Some (v.GetString())
    | _ -> None

let getInt (e: JsonElement) (name: string) : int option =
    match tryGet e name with
    | Some v when v.ValueKind = JsonValueKind.Number -> Some (v.GetInt32())
    | _ -> None

let getBool (e: JsonElement) (name: string) : bool option =
    match tryGet e name with
    | Some v when v.ValueKind = JsonValueKind.True  -> Some true
    | Some v when v.ValueKind = JsonValueKind.False -> Some false
    | _ -> None

let getArray (e: JsonElement) (name: string) : JsonElement[] =
    match tryGet e name with
    | Some v when v.ValueKind = JsonValueKind.Array ->
        [| for x in v.EnumerateArray() -> x |]
    | _ -> [||]

let writerTo (sb: StringBuilder) : Utf8JsonWriter * MemoryStream =
    let ms = new MemoryStream()
    let w = new Utf8JsonWriter(ms)
    w, ms

let buildString (fn: Utf8JsonWriter -> unit) : string =
    use ms = new MemoryStream()
    (
        use w = new Utf8JsonWriter(ms)
        fn w
    )
    Encoding.UTF8.GetString(ms.ToArray())

let buildElement (fn: Utf8JsonWriter -> unit) : JsonElement =
    jsonString (buildString fn)
