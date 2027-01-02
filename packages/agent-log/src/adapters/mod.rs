//! The detection of the format and the reader for each agent.
//!
//! The detection uses the content of the records and not the path. Thus a
//! transcript that a person copies to another directory still works.

use serde_json::Value;

use crate::model::{flatten, Block, Turn};

pub mod claude;
pub mod codex;
pub mod pi;

/// Check each block separately. Setup and the request can share a message.
pub fn user_title(content: &Value) -> String {
    match content {
        Value::String(text) => flatten(request_text(text)),
        Value::Array(parts) => parts
            .iter()
            .filter(|part| {
                matches!(
                    part.get("type").and_then(Value::as_str),
                    None | Some("text" | "input_text")
                )
            })
            .filter_map(|part| part.get("text").and_then(Value::as_str))
            .map(request_text)
            .map(flatten)
            .filter(|part| !part.is_empty())
            .collect::<Vec<_>>()
            .join(" "),
        _ => String::new(),
    }
}

fn request_text(mut text: &str) -> &str {
    loop {
        text = text.trim();
        match crate::context::prefix(text) {
            Some(block) if crate::context::is_setup(block.tag) => text = block.rest,
            // Claude records local commands and their output as user messages.
            Some(block)
                if block.complete
                    && matches!(
                        block.tag,
                        "task-notification"
                            | "scheduled-task"
                            | "command-name"
                            | "command-message"
                            | "command-args"
                            | "local-command-caveat"
                            | "local-command-stdout"
                            | "local-command-stderr"
                    ) =>
            {
                text = block.rest;
            }
            _ => {
                if text.starts_with("This session is being continued from a previous conversation that ran out of context.") {
                    return "";
                }
                if text.starts_with("# Context from my IDE setup:") {
                    return text
                        .split_once("## My request for Codex:")
                        .map_or(text, |(_, request)| request.trim());
                }
                return text;
            }
        }
    }
}

fn content_text(content: &Value) -> String {
    match content {
        Value::String(text) => text.clone(),
        Value::Array(parts) => parts
            .iter()
            .filter_map(|part| part.get("text").and_then(Value::as_str))
            .collect::<Vec<_>>()
            .join(" "),
        _ => String::new(),
    }
}

fn is_tool_block(block: &Value) -> bool {
    matches!(
        block.get("type").and_then(Value::as_str),
        Some("tool_use" | "tool_result" | "toolCall" | "toolResult")
    )
}

fn is_empty_thinking(block: &Value) -> bool {
    block.get("type").and_then(Value::as_str) == Some("thinking")
        && block
            .get("thinking")
            .and_then(Value::as_str)
            .unwrap_or("")
            .is_empty()
}

fn block_text(block: &Value) -> String {
    match block.get("type").and_then(Value::as_str) {
        Some("text") => block
            .get("text")
            .and_then(Value::as_str)
            .unwrap_or("")
            .into(),
        Some("thinking") => block
            .get("thinking")
            .and_then(Value::as_str)
            .unwrap_or("")
            .into(),
        Some("tool_use" | "toolCall") => {
            let name = block.get("name").and_then(Value::as_str).unwrap_or("?");
            let args = block
                .get("input")
                .or_else(|| block.get("arguments"))
                .map(Value::to_string)
                .unwrap_or_default();
            format!("{name} {args}")
        }
        Some("tool_result" | "toolResult") => content_text(&block["content"]),
        _ => String::new(),
    }
}

fn message_text(message: &Value, no_tools: bool) -> String {
    match message.get("content") {
        Some(Value::String(text)) => text.clone(),
        Some(Value::Array(blocks)) => blocks
            .iter()
            .filter(|b| !(no_tools && is_tool_block(b)))
            .map(block_text)
            .filter(|s| !s.is_empty())
            .collect::<Vec<_>>()
            .join(" "),
        _ => String::new(),
    }
}

fn message_blocks(content: &Value, no_tools: bool) -> Vec<Block> {
    match content {
        Value::String(text) => vec![Block::text(text.clone())],
        Value::Array(blocks) => blocks
            .iter()
            .filter(|b| !(is_empty_thinking(b) || no_tools && is_tool_block(b)))
            .map(|block| match block.get("type").and_then(Value::as_str) {
                Some("thinking") => Block::detail("thinking", block_text(block)),
                Some("tool_use" | "toolCall") => Block::detail(
                    format!(
                        "tool: {}",
                        block.get("name").and_then(Value::as_str).unwrap_or("?")
                    ),
                    block
                        .get("input")
                        .or_else(|| block.get("arguments"))
                        .map(|value| serde_json::to_string_pretty(value).unwrap_or_default())
                        .unwrap_or_default(),
                ),
                Some("tool_result" | "toolResult") => {
                    Block::detail("tool result", block_text(block))
                }
                _ => Block::text(
                    block
                        .get("text")
                        .and_then(Value::as_str)
                        .unwrap_or("")
                        .into(),
                ),
            })
            .filter(|block| !block.text.is_empty())
            .collect(),
        _ => Vec::new(),
    }
}

pub fn blocks(agent: Agent, record: &Value, no_tools: bool) -> (String, Vec<Block>) {
    match agent {
        Agent::Claude => (
            record
                .get("type")
                .and_then(Value::as_str)
                .unwrap_or("?")
                .into(),
            message_blocks(&record["message"]["content"], no_tools),
        ),
        Agent::Pi => (
            record["message"]
                .get("role")
                .and_then(Value::as_str)
                .unwrap_or("?")
                .into(),
            pi::blocks(&record["message"], no_tools),
        ),
        Agent::Codex => codex::blocks(record),
        Agent::Agy => {
            let role = match record["type"].as_str().unwrap_or_default() {
                "USER_INPUT" => "user".into(),
                "PLANNER_RESPONSE" => "assistant".into(),
                kind if !no_tools => format!("tool: {kind}"),
                _ => return (String::new(), Vec::new()),
            };
            (role, message_blocks(&record["content"], no_tools))
        }
    }
}

/// Search text for one record, independent of display formatting or folding.
pub fn text(agent: Agent, record: &Value) -> String {
    let kind = record.get("type").and_then(Value::as_str).unwrap_or("");
    let text = match agent {
        Agent::Claude if matches!(kind, "user" | "assistant") => {
            message_text(&record["message"], false)
        }
        Agent::Agy => message_text(record, false),
        Agent::Pi if kind == "message" => pi::message_text(&record["message"], false),
        Agent::Codex => codex::payload_parts(&record["payload"])
            .map(|(_, text)| text)
            .unwrap_or_default(),
        _ => String::new(),
    };
    crate::model::flatten(&text)
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Agent {
    Claude,
    Pi,
    Codex,
    Agy,
}

impl Agent {
    pub fn name(self) -> &'static str {
        match self {
            Self::Claude => "claude",
            Self::Pi => "pi",
            Self::Codex => "codex",
            Self::Agy => "agy",
        }
    }

    pub fn parse(name: &str) -> Option<Agent> {
        match name {
            "claude" => Some(Agent::Claude),
            "pi" => Some(Agent::Pi),
            "codex" => Some(Agent::Codex),
            "agy" => Some(Agent::Agy),
            _ => None,
        }
    }
}

/// The first record that identifies the agent can follow a long preamble.
pub fn detect(records: &[Value]) -> Option<Agent> {
    records.iter().find_map(|record| {
        detect_record(
            record.get("type")?.as_str()?,
            record.get("payload").is_some(),
            record.get("message").is_some(),
            record.get("content").and_then(Value::as_str),
        )
    })
}

pub fn detect_record(
    kind: &str,
    has_payload: bool,
    has_message: bool,
    content: Option<&str>,
) -> Option<Agent> {
    match kind {
        "session_meta" | "response_item" | "turn_context" | "event_msg" | "compacted"
            if has_payload =>
        {
            Some(Agent::Codex)
        }
        "USER_INPUT" | "PLANNER_RESPONSE" if content.is_some_and(|s| !s.trim().is_empty()) => {
            Some(Agent::Agy)
        }
        "session" => Some(Agent::Pi),
        "message" if has_message => Some(Agent::Pi),
        "user" | "assistant" | "ai-title" | "summary" => Some(Agent::Claude),
        _ => None,
    }
}

/// `no_tools` removes the tool blocks and not the full turns. An assistant
/// turn frequently contains the thinking, a tool call and the answer. If you
/// remove the full turn, you also remove the answer.
pub fn turns(agent: Agent, records: &[Value], no_tools: bool) -> Vec<Turn> {
    match agent {
        Agent::Claude => claude::turns(records, no_tools),
        Agent::Pi => pi::turns(records, no_tools),
        Agent::Codex => codex::turns(records, no_tools),
        Agent::Agy => records
            .iter()
            .enumerate()
            .filter_map(|(index, record)| {
                let (kind, blocks) = blocks(agent, record, no_tools);
                let text = flatten(
                    &blocks
                        .into_iter()
                        .map(|b| b.text)
                        .collect::<Vec<_>>()
                        .join("\n"),
                );
                (!text.is_empty()).then(|| Turn {
                    key: (index + 1).to_string(),
                    kind,
                    time: clock(record["created_at"].as_str().unwrap_or_default()),
                    text,
                })
            })
            .collect(),
    }
}

/// Make a time in seconds from an RFC 3339 text such as
/// `2026-08-10T14:38:31.021Z`.
///
pub fn parse_timestamp(stamp: &str) -> Option<i64> {
    let bytes = stamp.as_bytes();
    if bytes.len() < 19 {
        return None;
    }
    let num = |from: usize, to: usize| -> Option<i64> { stamp.get(from..to)?.parse().ok() };
    let (year, month, day) = (num(0, 4)?, num(5, 7)?, num(8, 10)?);
    let (hour, min, sec) = (num(11, 13)?, num(14, 16)?, num(17, 19)?);

    let suffix = stamp.get(19..)?;
    let zone = if let Some(fraction) = suffix.strip_prefix('.') {
        fraction.trim_start_matches(|c: char| c.is_ascii_digit())
    } else {
        suffix
    };
    let offset = match zone.as_bytes() {
        b"" | b"Z" | b"z" => 0,
        [sign @ (b'+' | b'-'), _, _, b':', _, _] => {
            let hours = zone.get(1..3)?.parse::<i64>().ok()?;
            let minutes = zone.get(4..6)?.parse::<i64>().ok()?;
            if !(0..24).contains(&hours) || !(0..60).contains(&minutes) {
                return None;
            }
            (hours * 3600 + minutes * 60) * if *sign == b'-' { -1 } else { 1 }
        }
        _ => return None,
    };

    // The days from the epoch, with the algorithm of Howard Hinnant.
    let year = if month <= 2 { year - 1 } else { year };
    let era = if year >= 0 { year } else { year - 399 } / 400;
    let year_of_era = year - era * 400;
    let day_of_year = (153 * (if month > 2 { month - 3 } else { month + 9 }) + 2) / 5 + day - 1;
    let day_of_era = year_of_era * 365 + year_of_era / 4 - year_of_era / 100 + day_of_year;
    let days = era * 146_097 + day_of_era - 719_468;

    Some(days * 86_400 + hour * 3_600 + min * 60 + sec - offset)
}

/// The `HH:MM:SS` part of an RFC 3339 text, for the time column.
pub fn clock(stamp: &str) -> String {
    let Some(seconds) = parse_timestamp(stamp) else {
        return String::new();
    };
    let t = seconds.rem_euclid(86_400);
    format!("{:02}:{:02}:{:02}", t / 3600, t / 60 % 60, t % 60)
}
