// `task_*` tools (SPECIFICATION.md → Tasks). The store lives in session.ts;
// this module owns the schemas and the tool semantics.

import fs from "node:fs";

import { fail, type ToolCtx, type ToolResult } from "./registry";

const createSchema = {
  type: "object",
  properties: {
    title: { type: "string" },
    items: { type: "array", items: { type: "string" } },
  },
  required: ["title", "items"],
};

const updateSchema = {
  type: "object",
  properties: { id: { type: "string" }, status: { type: "string" }, text: { type: "string" } },
  required: ["id"],
};

const emptySchema = { type: "object", properties: {} };

export const taskSchemas = {
  create: {
    name: "task_create",
    description: "Create a new task list (archives any prior active list).",
    input_schema: createSchema,
  },
  update: {
    name: "task_update",
    description: "Update a task's status or text by id.",
    input_schema: updateSchema,
  },
  list: {
    name: "task_list",
    description: "Return the active task list as markdown.",
    input_schema: emptySchema,
  },
  getActive: {
    name: "task_get_active",
    description: "Return the active task list as raw JSON.",
    input_schema: emptySchema,
  },
};

export async function taskCreate(input: any, ctx: ToolCtx): Promise<ToolResult> {
  if (typeof input?.title !== "string" || !Array.isArray(input?.items)) {
    return fail("missing required field: title/items");
  }
  const items = input.items.map((v: unknown) => String(v));
  const doc = ctx.tasks.create(input.title, items);
  return {
    content: JSON.stringify({ task_id: doc.id, items: doc.items.length }),
    isError: false,
    truncated: false,
    originalBytes: 0,
    summary: "ok",
  };
}

export async function taskUpdate(input: any, ctx: ToolCtx): Promise<ToolResult> {
  if (typeof input?.id !== "string") return fail("missing required field: id");
  const doc = ctx.tasks.load();
  if (!doc) return fail("no active task list");
  const item = (doc.items ?? []).find((it: any) => it.id === input.id);
  if (!item) return fail(`no such task id: ${input.id}`);
  if (typeof input.status === "string") item.status = input.status;
  if (typeof input.text === "string") item.text = input.text;
  doc.updated_at = new Date().toISOString();
  ctx.tasks.save(doc);
  return { content: "ok", isError: false, truncated: false, originalBytes: 0, summary: "ok" };
}

export async function taskList(_input: any, ctx: ToolCtx): Promise<ToolResult> {
  const md = ctx.tasks.renderMarkdown();
  const content = md || "no active task list";
  return {
    content,
    isError: false,
    truncated: false,
    originalBytes: Buffer.byteLength(content, "utf8"),
    summary: "ok",
  };
}

export async function taskGetActive(_input: any, ctx: ToolCtx): Promise<ToolResult> {
  // The active task file's JSON verbatim, or `null`.
  const doc = ctx.tasks.load();
  let content = "null";
  try {
    const file = ctx.tasks.currentFile();
    if (doc && file) content = fs.readFileSync(file, "utf8");
  } catch {
    /* fall back to null */
  }
  return {
    content,
    isError: false,
    truncated: false,
    originalBytes: Buffer.byteLength(content, "utf8"),
    summary: "ok",
  };
}
