module Tinyagent.Providers.Sse

open System
open System.IO
open System.Threading
open System.Threading.Tasks
open System.Collections.Generic

// A tiny line-based SSE reader. We consume `event: X` and `data: Y` pairs
// and emit (eventName, dataBuffer) pairs. Multi-line data lines are joined
// with '\n' per the spec. Blank line terminates an event.

type SseEvent = { EventName: string; Data: string }

let readEvents (stream: Stream) (ct: CancellationToken) : IAsyncEnumerable<SseEvent> =
    let reader = new StreamReader(stream)
    let mutable evName = ""
    let dataBuf = System.Text.StringBuilder()
    { new IAsyncEnumerable<SseEvent> with
        member _.GetAsyncEnumerator ct2 =
            let linkedCt = CancellationTokenSource.CreateLinkedTokenSource(ct, ct2)
            let mutable current = Unchecked.defaultof<SseEvent>
            { new IAsyncEnumerator<SseEvent> with
                member _.Current = current
                member _.MoveNextAsync() =
                    ValueTask<bool>(task {
                        let mutable ended = false
                        let mutable emitted = false
                        while not ended && not emitted do
                            let! line = reader.ReadLineAsync(linkedCt.Token).AsTask()
                            if isNull line then
                                ended <- true
                            elif line = "" then
                                if dataBuf.Length > 0 || evName <> "" then
                                    current <- { EventName = evName; Data = dataBuf.ToString() }
                                    evName <- ""
                                    dataBuf.Clear() |> ignore
                                    emitted <- true
                            elif line.StartsWith ":" then
                                () // comment, ignore
                            elif line.StartsWith "event:" then
                                evName <- line.Substring(6).TrimStart()
                            elif line.StartsWith "data:" then
                                let d = line.Substring(5)
                                let d = if d.StartsWith " " then d.Substring 1 else d
                                if dataBuf.Length > 0 then dataBuf.Append '\n' |> ignore
                                dataBuf.Append d |> ignore
                            else
                                () // unknown field — ignore
                        return emitted
                    })
                member _.DisposeAsync() =
                    linkedCt.Dispose()
                    reader.Dispose()
                    ValueTask.CompletedTask
            }
    }
