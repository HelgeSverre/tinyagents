module Tinyagent.Resources

open System.IO
open System.Reflection

let private asm = Assembly.GetExecutingAssembly()

let readEmbedded (logicalName: string) : string =
    use s = asm.GetManifestResourceStream logicalName
    if isNull s then
        failwithf "embedded resource not found: %s (available: %s)"
            logicalName
            (String.concat ", " (asm.GetManifestResourceNames()))
    use r = new StreamReader(s)
    r.ReadToEnd()

let explorerPrompt () = readEmbedded "prompts.explorer.md"
let plannerPrompt () = readEmbedded "prompts.planner.md"
let coderPrompt ()   = readEmbedded "prompts.coder.md"
