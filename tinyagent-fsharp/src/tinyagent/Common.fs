module Tinyagent.Common

open System
open System.IO
open System.Text

// Ulid (Crockford base32, 26 chars, time-first). Monotonic within a process.
module Ulid =
    let private alphabet = "0123456789ABCDEFGHJKMNPQRSTVWXYZ".ToCharArray()
    let private rng = Random.Shared
    let private lockObj = obj()
    let mutable private lastMs = 0L
    let private lastRand = Array.zeroCreate<byte> 10

    let create () : string =
        lock lockObj (fun () ->
            let ms = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds()
            if ms = lastMs then
                // increment lastRand to preserve monotonicity
                let mutable i = 9
                let mutable carry = true
                while carry && i >= 0 do
                    let v = int lastRand.[i] + 1
                    if v > 255 then
                        lastRand.[i] <- 0uy
                        i <- i - 1
                    else
                        lastRand.[i] <- byte v
                        carry <- false
            else
                lastMs <- ms
                rng.NextBytes lastRand
            let sb = StringBuilder(26)
            // 10 chars of timestamp (48 bits)
            let mutable t = ms
            let tchars = Array.zeroCreate<char> 10
            for i in 9 .. -1 .. 0 do
                tchars.[i] <- alphabet.[int (t &&& 0x1FL)]
                t <- t >>> 5
            sb.Append tchars |> ignore
            // 16 chars of randomness (80 bits)
            // Encode 10 bytes → 16 base32 chars
            let b = lastRand
            let get i = int b.[i]
            sb.Append alphabet.[(get 0 &&& 0xFF) >>> 3] |> ignore
            sb.Append alphabet.[((get 0 &&& 0x07) <<< 2) ||| ((get 1 &&& 0xC0) >>> 6)] |> ignore
            sb.Append alphabet.[(get 1 &&& 0x3E) >>> 1] |> ignore
            sb.Append alphabet.[((get 1 &&& 0x01) <<< 4) ||| ((get 2 &&& 0xF0) >>> 4)] |> ignore
            sb.Append alphabet.[((get 2 &&& 0x0F) <<< 1) ||| ((get 3 &&& 0x80) >>> 7)] |> ignore
            sb.Append alphabet.[(get 3 &&& 0x7C) >>> 2] |> ignore
            sb.Append alphabet.[((get 3 &&& 0x03) <<< 3) ||| ((get 4 &&& 0xE0) >>> 5)] |> ignore
            sb.Append alphabet.[get 4 &&& 0x1F] |> ignore
            sb.Append alphabet.[(get 5 &&& 0xF8) >>> 3] |> ignore
            sb.Append alphabet.[((get 5 &&& 0x07) <<< 2) ||| ((get 6 &&& 0xC0) >>> 6)] |> ignore
            sb.Append alphabet.[(get 6 &&& 0x3E) >>> 1] |> ignore
            sb.Append alphabet.[((get 6 &&& 0x01) <<< 4) ||| ((get 7 &&& 0xF0) >>> 4)] |> ignore
            sb.Append alphabet.[((get 7 &&& 0x0F) <<< 1) ||| ((get 8 &&& 0x80) >>> 7)] |> ignore
            sb.Append alphabet.[(get 8 &&& 0x7C) >>> 2] |> ignore
            sb.Append alphabet.[((get 8 &&& 0x03) <<< 3) ||| ((get 9 &&& 0xE0) >>> 5)] |> ignore
            sb.Append alphabet.[get 9 &&& 0x1F] |> ignore
            sb.ToString())

module Time =
    let nowIso () : string =
        DateTimeOffset.UtcNow.ToString("yyyy-MM-dd'T'HH:mm:ss.fff'Z'", Globalization.CultureInfo.InvariantCulture)

module Paths =
    let home =
        let h = Environment.GetEnvironmentVariable "HOME"
        if String.IsNullOrEmpty h then Environment.GetFolderPath Environment.SpecialFolder.UserProfile else h

    let tinyagentDir =
        Path.Combine(home, ".tinyagent")

    let sessionsDir =
        Path.Combine(tinyagentDir, "sessions")

    // Sessions hold tool output: owner-only (0700).
    let ensureSessionsDir () =
        let ownerOnly = UnixFileMode.UserRead ||| UnixFileMode.UserWrite ||| UnixFileMode.UserExecute
        if OperatingSystem.IsWindows() then Directory.CreateDirectory sessionsDir |> ignore
        else
            Directory.CreateDirectory(tinyagentDir, ownerOnly) |> ignore
            Directory.CreateDirectory(sessionsDir, ownerOnly) |> ignore
            File.SetUnixFileMode(sessionsDir, ownerOnly)

    let sessionJsonl (id: string) =
        Path.Combine(sessionsDir, id + ".jsonl")

    let sessionTasksDir (id: string) =
        Path.Combine(sessionsDir, id)

    let taskFile (sessionId: string) (taskId: string) =
        Path.Combine(sessionTasksDir sessionId, sprintf "tasks-%s.json" taskId)

    let taskArchiveDir (sessionId: string) =
        Path.Combine(sessionTasksDir sessionId, "archive")

    let homeShorten (p: string) =
        if not (String.IsNullOrEmpty home) && p.StartsWith home
        then "~" + p.Substring(home.Length)
        else p

module Git =
    let currentBranch (cwd: string) : string =
        try
            let head = Path.Combine(cwd, ".git", "HEAD")
            if File.Exists head then
                let line = File.ReadAllText(head).Trim()
                if line.StartsWith "ref: refs/heads/"
                then line.Substring("ref: refs/heads/".Length)
                else line.Substring(0, min 8 line.Length)
            else "(no git)"
        with _ -> "(no git)"
