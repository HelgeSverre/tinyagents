//! `openai` wire format — Chat Completions, SSE. Anything OpenAI-compatible
//! works through `OPENAI_BASE_URL`.

use std::collections::HashMap;
use std::sync::atomic::AtomicBool;

use serde_json::{json, Value};

use crate::config::{self, Provider};
use crate::types::{ContentBlock, Delta, Message, Request, Role, StopReason, Usage};

use super::sse::{Event, Sse};
use super::{http, HttpResponse, Wire};

pub struct OpenAi;

fn text_of(content: &[ContentBlock]) -> String {
    content
        .iter()
        .filter_map(|b| match b {
            ContentBlock::Text(s) => Some(s.as_str()),
            _ => None,
        })
        .collect()
}

/// One neutral message can fan out: each tool_result is its own `tool` message.
fn message_out(m: &Message) -> Vec<Value> {
    match m.role {
        Role::User => {
            let mut out: Vec<Value> = m
                .content
                .iter()
                .filter_map(|b| match b {
                    ContentBlock::ToolResult {
                        call_id,
                        content,
                        is_error,
                    } => Some(json!({
                        "role": "tool",
                        "tool_call_id": call_id,
                        "content": if *is_error { format!("Error: {}", content) } else { content.clone() },
                    })),
                    _ => None,
                })
                .collect();
            let text = text_of(&m.content);
            if !text.is_empty() {
                out.push(json!({"role": "user", "content": text}));
            }
            out
        }
        Role::Assistant => {
            let tool_calls: Vec<Value> = m
                .content
                .iter()
                .filter_map(|b| match b {
                    ContentBlock::ToolUse {
                        call_id,
                        name,
                        input,
                    } => Some(json!({
                        "id": call_id,
                        "type": "function",
                        "function": {"name": name, "arguments": input.to_string()},
                    })),
                    _ => None,
                })
                .collect();
            let text = text_of(&m.content);
            let content = if text.is_empty() {
                Value::Null
            } else {
                Value::String(text)
            };
            let mut msg = json!({"role": "assistant", "content": content});
            if !tool_calls.is_empty() {
                msg["tool_calls"] = Value::Array(tool_calls);
            }
            vec![msg]
        }
    }
}

fn tools_out(tools: &[(String, String, Value)]) -> Value {
    Value::Array(
        tools
            .iter()
            .map(|(name, desc, schema)| {
                json!({
                    "type": "function",
                    "function": {"name": name, "description": desc, "parameters": schema},
                })
            })
            .collect(),
    )
}

fn build_body(req: &Request, stream: bool, max_tokens: u32) -> Value {
    let mut messages = vec![json!({"role": "system", "content": req.system})];
    for m in &req.messages {
        messages.extend(message_out(m));
    }
    let mut body = json!({
        "model": req.model,
        "max_completion_tokens": max_tokens,
        "messages": messages,
    });
    if stream {
        body["stream"] = json!(true);
        body["stream_options"] = json!({"include_usage": true});
    }
    if let Some(effort) = config::reasoning_effort() {
        body["reasoning_effort"] = json!(effort);
    }
    if !req.tools.is_empty() {
        body["tools"] = tools_out(&req.tools);
    }
    body
}

fn url() -> String {
    format!("{}/chat/completions", config::base_url(Provider::OpenAi))
}

fn headers(stream: bool) -> Vec<(String, String)> {
    let key = config::api_key(Provider::OpenAi).unwrap_or_default();
    let mut h = vec![("Authorization".to_string(), format!("Bearer {}", key))];
    if stream {
        h.push(("Accept".to_string(), "text/event-stream".to_string()));
    }
    h
}

fn missing_key_response() -> HttpResponse {
    let var = config::api_key(Provider::OpenAi).err().unwrap_or_default();
    HttpResponse {
        status: 0,
        body: String::new(),
        curl_exit: 1,
        curl_error: format!("{} is not set", var),
        cancelled: false,
        idle_timed_out: false,
    }
}

fn usage_of(v: &Value) -> Usage {
    let get = |o: &Value, k: &str| o.get(k).and_then(Value::as_u64).unwrap_or(0);
    Usage {
        input_tokens: get(v, "prompt_tokens"),
        output_tokens: get(v, "completion_tokens"),
        cache_read: v
            .get("prompt_tokens_details")
            .map(|d| get(d, "cached_tokens"))
            .unwrap_or(0),
    }
}

fn stop_of_finish(r: &str) -> StopReason {
    match r {
        "tool_calls" => StopReason::ToolUse,
        "length" => StopReason::MaxTokens,
        _ => StopReason::EndTurn,
    }
}

impl Wire for OpenAi {
    fn stream(
        &self,
        req: &Request,
        on_delta: &mut dyn FnMut(Delta),
        cancel: &AtomicBool,
    ) -> HttpResponse {
        if config::api_key(Provider::OpenAi).is_err() {
            return missing_key_response();
        }
        let body = build_body(req, true, config::MAX_OUTPUT_TOKENS).to_string();
        let headers = headers(true);

        // tool_calls are keyed by `index`; only the first chunk carries the id.
        let mut ids: HashMap<u64, String> = HashMap::new();
        let mut stop = StopReason::EndTurn;
        let mut usage = Usage::default();
        let mut stopped = false;

        let mut handle = |ev: &Event| {
            if ev.data == "[DONE]" {
                if !stopped {
                    stopped = true;
                    on_delta(Delta::Stop {
                        reason: stop.clone(),
                        usage,
                    });
                }
                return;
            }
            let Ok(j) = serde_json::from_str::<Value>(&ev.data) else {
                return;
            };
            if let Some(e) = j.get("error").filter(|v| !v.is_null()) {
                let msg = e
                    .get("message")
                    .and_then(Value::as_str)
                    .map(str::to_string)
                    .unwrap_or_else(|| e.to_string());
                on_delta(Delta::Error(msg));
            }
            if let Some(u) = j.get("usage").filter(|v| v.is_object()) {
                usage = usage_of(u);
            }
            if let Some(choices) = j.get("choices").and_then(Value::as_array) {
                for choice in choices {
                    let delta = choice.get("delta").unwrap_or(&Value::Null);
                    if let Some(text) = delta.get("content").and_then(Value::as_str) {
                        if !text.is_empty() {
                            on_delta(Delta::Text(text.to_string()));
                        }
                    }
                    if let Some(tcs) = delta.get("tool_calls").and_then(Value::as_array) {
                        for tc in tcs {
                            let idx = tc.get("index").and_then(Value::as_u64).unwrap_or(0);
                            let f = tc.get("function");
                            let name = f
                                .and_then(|x| x.get("name"))
                                .and_then(Value::as_str)
                                .unwrap_or("");
                            let args = f
                                .and_then(|x| x.get("arguments"))
                                .and_then(Value::as_str)
                                .unwrap_or("");
                            let id = match ids.get(&idx).cloned() {
                                Some(id) => id,
                                None => {
                                    let id = tc
                                        .get("id")
                                        .and_then(Value::as_str)
                                        .filter(|s| !s.is_empty())
                                        .map(str::to_string)
                                        .unwrap_or_else(|| format!("call_{}", idx));
                                    ids.insert(idx, id.clone());
                                    on_delta(Delta::ToolUseStart {
                                        call_id: id.clone(),
                                        name: name.to_string(),
                                    });
                                    id
                                }
                            };
                            if !args.is_empty() {
                                on_delta(Delta::ToolUseDelta {
                                    call_id: id,
                                    json_chunk: args.to_string(),
                                });
                            }
                        }
                    }
                    if let Some(r) = choice.get("finish_reason").and_then(Value::as_str) {
                        stop = stop_of_finish(r);
                    }
                }
            }
        };

        let mut parser = Sse::new();
        let resp = http::post(
            &url(),
            &headers,
            &body,
            &mut |chunk| parser.feed(chunk, &mut handle),
            cancel,
            Some(config::idle_timeout()),
        );
        parser.finish(&mut handle);
        if !resp.cancelled {
            // Emit the final Stop at end of stream when `[DONE]` never came.
            handle(&Event {
                name: None,
                data: "[DONE]".to_string(),
            });
        }
        resp
    }

    fn create_once(&self, req: &Request, max_tokens: u32) -> HttpResponse {
        if config::api_key(Provider::OpenAi).is_err() {
            return missing_key_response();
        }
        let body = build_body(req, false, max_tokens).to_string();
        let cancel = AtomicBool::new(false);
        http::post(
            &url(),
            &headers(false),
            &body,
            &mut |_| {},
            &cancel,
            Some(config::idle_timeout()),
        )
    }
}
