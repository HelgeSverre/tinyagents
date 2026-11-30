## The one place that picks a wire format. Everything above this module
## speaks `ProviderRequest` / `Delta` and never asks which provider it is.

import ./providers/[wire, openai, anthropic]
export wire

proc callOnce*(req: ProviderRequest): (int, string) =
  case req.provider
  of pkOpenai:    openai.callOnce(req)
  of pkAnthropic: anthropic.callOnce(req)

proc runStream*(job: StreamJob) {.thread, nimcall.} =
  case job.req.provider
  of pkOpenai:    openai.runStream(job)
  of pkAnthropic: anthropic.runStream(job)
