//! `anthropic` wire format — Messages, SSE. The session log already stores
//! Anthropic-shaped blocks, so the request is the log nearly verbatim.

use std::collections::HashMap;
use std::sync::atomic::AtomicBool;

use serde_json::{json, Value};

use crate::config::{self, Provider};
use crate::types::{ContentBlock, Delta, Message, Request, StopReason, Usage};

use super::sse::{Event, Sse};
use super::{http, usage_of, HttpResponse, Wire};

pub struct Anthropic;

fn messages_out(msgs: &[Message]) -> Value {
    Value::Array(
        msgs.iter()
            .map(|m| {
                json!({
                    "role": m.role.as_str(),
                    "content": m.content.iter().map(ContentBlock::to_json).collect::<Vec<_>>(),
                })
            })
            .collect(),
    )
}

fn tools_out(tools: &[(String, String, Value)]) -> Value {
    Value::Array(
        tools
            .iter()
            .map(|(name, desc, schema)| {
                json!({"name": name, "description": desc, "input_schema": schema})
            })
            .collect(),
    )
}

fn build_body(req: &Request, stream: bool, max_tokens: u32) -> Value {
    let mut body = json!({
        "model": req.model,
        "max_tokens": max_tokens,
        "system": req.system,
        "messages": messages_out(&req.messages),
    });
    if !req.tools.is_empty() {
        body["tools"] = tools_out(&req.tools);
    }
    if stream {
        body["stream"] = json!(true);
    }
    body
}

fn url() -> String {
    format!("{}/v1/messages", config::base_url(Provider::Anthropic))
}

fn headers(stream: bool) -> Vec<(String, String)> {
    let key = config::api_key(Provider::Anthropic).unwrap_or_default();
    let mut h = vec![
        ("x-api-key".to_string(), key),
        (
            "anthropic-version".to_string(),
            config::ANTHROPIC_VERSION.to_string(),
        ),
    ];
    if stream {
        h.push(("accept".to_string(), "text/event-stream".to_string()));
    }
    h
}

fn missing_key_response() -> HttpResponse {
    let var = config::api_key(Provider::Anthropic)
        .err()
        .unwrap_or_default();
    HttpResponse {
        status: 0,
        body: String::new(),
        curl_exit: 1,
        curl_error: format!("{} is not set", var),
        cancelled: false,
        idle_timed_out: false,
    }
}

impl Wire for Anthropic {
    fn stream(
        &self,
        req: &Request,
        on_delta: &mut dyn FnMut(Delta),
        cancel: &AtomicBool,
    ) -> HttpResponse {
        if config::api_key(Provider::Anthropic).is_err() {
            return missing_key_response();
        }
        let body = build_body(req, true, config::MAX_OUTPUT_TOKENS).to_string();
        let headers = headers(true);

        // content_block index → tool_use id, for routing input_json_delta.
        let mut ids: HashMap<u64, String> = HashMap::new();
        let mut usage = Usage::default();
        let mut stop = StopReason::EndTurn;
        let mut stopped = false;

        let mut handle = |ev: &Event| {
            let Ok(j) = serde_json::from_str::<Value>(&ev.data) else {
                return;
            };
            let ty = j.get("type").and_then(Value::as_str).unwrap_or("");
            let idx = j.get("index").and_then(Value::as_u64).unwrap_or(0);
            match ty {
                "message_start" => {
                    if let Some(u) = j.get("message").and_then(|m| m.get("usage")) {
                        usage = usage_of(u);
                    }
                    on_delta(Delta::MessageStart);
                }
                "content_block_start" => {
                    let cb = j.get("content_block").unwrap_or(&Value::Null);
                    if cb.get("type").and_then(Value::as_str) == Some("tool_use") {
                        let id = cb
                            .get("id")
                            .and_then(Value::as_str)
                            .unwrap_or("")
                            .to_string();
                        ids.insert(idx, id.clone());
                        let name = cb
                            .get("name")
                            .and_then(Value::as_str)
                            .unwrap_or("")
                            .to_string();
                        on_delta(Delta::ToolUseStart { call_id: id, name });
                    }
                }
                "content_block_delta" => {
                    let d = j.get("delta").unwrap_or(&Value::Null);
                    match d.get("type").and_then(Value::as_str).unwrap_or("") {
                        "text_delta" => on_delta(Delta::Text(
                            d.get("text")
                                .and_then(Value::as_str)
                                .unwrap_or("")
                                .to_string(),
                        )),
                        "thinking_delta" => on_delta(Delta::Thinking(
                            d.get("thinking")
                                .and_then(Value::as_str)
                                .unwrap_or("")
                                .to_string(),
                        )),
                        "input_json_delta" => {
                            if let Some(call_id) = ids.get(&idx) {
                                on_delta(Delta::ToolUseDelta {
                                    call_id: call_id.clone(),
                                    json_chunk: d
                                        .get("partial_json")
                                        .and_then(Value::as_str)
                                        .unwrap_or("")
                                        .to_string(),
                                });
                            }
                        }
                        _ => {}
                    }
                }
                "content_block_stop" => on_delta(Delta::ContentBlockStop),
                "message_delta" => {
                    if let Some(u) = j.get("usage") {
                        let u2 = usage_of(u);
                        usage = Usage {
                            input_tokens: usage.input_tokens.max(u2.input_tokens),
                            output_tokens: u2.output_tokens,
                            cache_read: usage.cache_read.max(u2.cache_read),
                        };
                    }
                    if let Some(r) = j
                        .get("delta")
                        .and_then(|d| d.get("stop_reason"))
                        .and_then(Value::as_str)
                    {
                        stop = StopReason::parse(r);
                    }
                }
                "message_stop" => {
                    if !stopped {
                        stopped = true;
                        on_delta(Delta::Stop {
                            reason: stop.clone(),
                            usage,
                        });
                    }
                }
                "error" => {
                    let msg = j
                        .get("error")
                        .and_then(|e| e.get("message"))
                        .and_then(Value::as_str)
                        .unwrap_or(&ev.data)
                        .to_string();
                    on_delta(Delta::Error(msg));
                }
                _ => {}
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
            // `message_stop` guards against a duplicate; this covers streams
            // that end without one.
            handle(&Event {
                name: None,
                data: "{\"type\":\"message_stop\"}".to_string(),
            });
        }
        resp
    }

    fn create_once(&self, req: &Request, max_tokens: u32) -> HttpResponse {
        if config::api_key(Provider::Anthropic).is_err() {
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
