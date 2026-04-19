module Tinyagent.Session.Meta

open System
open System.IO
open System.Text
open System.Text.Json
open Tinyagent.Common
open Tinyagent.Providers.Json

type Meta = {
    Id: string
    CreatedAt: string
    UpdatedAt: string
    Pwd: string
    GitBranch: string
    LastAgent: string
    LastModel: string
    EntryCount: int
    TokensIn: int
    TokensOut: int
    CacheRead: int
}

let empty id pwd agent model =
    let now = Time.nowIso ()
    {
        Id = id
        CreatedAt = now
        UpdatedAt = now
        Pwd = pwd
        GitBranch = Git.currentBranch pwd
        LastAgent = agent
        LastModel = model
        EntryCount = 0
        TokensIn = 0
        TokensOut = 0
        CacheRead = 0
    }

let toJson (m: Meta) : string =
    use ms = new MemoryStream()
    (
        let opts = JsonWriterOptions(Indented = true)
        use w = new Utf8JsonWriter(ms, opts)
        w.WriteStartObject()
        w.WriteString("id", m.Id)
        w.WriteString("created_at", m.CreatedAt)
        w.WriteString("updated_at", m.UpdatedAt)
        w.WriteString("pwd", m.Pwd)
        w.WriteString("git_branch", m.GitBranch)
        w.WriteString("last_agent", m.LastAgent)
        w.WriteString("last_model", m.LastModel)
        w.WriteNumber("entry_count", m.EntryCount)
        w.WritePropertyName "tokens"
        w.WriteStartObject()
        w.WriteNumber("in", m.TokensIn)
        w.WriteNumber("out", m.TokensOut)
        w.WriteNumber("cache_read", m.CacheRead)
        w.WriteEndObject()
        w.WriteEndObject()
    )
    Encoding.UTF8.GetString(ms.ToArray())

let save (m: Meta) : unit =
    Paths.ensureSessionsDir ()
    File.WriteAllText(Paths.sessionMeta m.Id, toJson m)

let load (id: string) : Meta option =
    let p = Paths.sessionMeta id
    if not (File.Exists p) then None
    else
        try
            let doc = JsonDocument.Parse(File.ReadAllText p)
            let r = doc.RootElement
            let tokens = tryGet r "tokens"
            Some {
                Id = getString r "id" |> Option.defaultValue id
                CreatedAt = getString r "created_at" |> Option.defaultValue ""
                UpdatedAt = getString r "updated_at" |> Option.defaultValue ""
                Pwd = getString r "pwd" |> Option.defaultValue ""
                GitBranch = getString r "git_branch" |> Option.defaultValue ""
                LastAgent = getString r "last_agent" |> Option.defaultValue "coder"
                LastModel = getString r "last_model" |> Option.defaultValue ""
                EntryCount = getInt r "entry_count" |> Option.defaultValue 0
                TokensIn   = tokens |> Option.bind (fun t -> getInt t "in")   |> Option.defaultValue 0
                TokensOut  = tokens |> Option.bind (fun t -> getInt t "out")  |> Option.defaultValue 0
                CacheRead  = tokens |> Option.bind (fun t -> getInt t "cache_read") |> Option.defaultValue 0
            }
        with _ -> None
