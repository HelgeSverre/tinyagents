// `delegate(agent, brief)` — the schema lives here; the sub-agent loop is run
// by the agent runtime (see agentloop.ts), which knows the calling agent and
// therefore whether the delegation is legal.

export const delegateSchema = {
  name: "delegate",
  description: "Run a sub-agent (explorer|planner) with a brief; returns its final text.",
  input_schema: {
    type: "object",
    properties: {
      agent: { type: "string", enum: ["explorer", "planner"] },
      brief: { type: "string" },
    },
    required: ["agent", "brief"],
  },
};
