//! The reader for Claude Code. Its files are in
//! `~/.claude/projects/<directory>/<uuid>.jsonl`.
//!
//! A record has the form `{type: user|assistant, message: {role, content}}`.
//! The content is a text or a list of blocks. The thinking, the tool calls and
//! the tool results are blocks. Thus a reader that uses only the `text` field
//! loses most of a session.

use serde_json::Value;

use super::{clock, is_empty_thinking, is_tool_block, message_text};
use crate::model::{flatten, Turn};

fn is_turn(record: &Value) -> bool {
    matches!(
        record.get("type").and_then(Value::as_str),
        Some("user") | Some("assistant")
    )
}

pub fn turns(records: &[Value], no_tools: bool) -> Vec<Turn> {
    let mut turns = Vec::new();
    for (index, record) in records.iter().enumerate() {
        if !is_turn(record) {
            continue;
        }
        let Some(message) = record.get("message") else {
            continue;
        };
        let text = flatten(&message_text(message, no_tools));
        if text.is_empty() {
            continue;
        }
        // The types of the blocks give more data than the type of the
        // record. A `user` record with tool_result blocks contains the output
        // of a tool and not the text of a person.
        let kind = match message.get("content") {
            Some(Value::Array(blocks)) => {
                let mut kinds: Vec<&str> = blocks
                    .iter()
                    .filter(|b| !(no_tools && is_tool_block(b)))
                    .filter(|b| !is_empty_thinking(b))
                    .filter_map(|b| b.get("type").and_then(Value::as_str))
                    .collect();
                kinds.dedup();
                kinds.join(",")
            }
            _ => record
                .get("type")
                .and_then(Value::as_str)
                .unwrap_or("?")
                .to_string(),
        };
        turns.push(Turn {
            key: (index + 1).to_string(),
            kind,
            time: clock(
                record
                    .get("timestamp")
                    .and_then(Value::as_str)
                    .unwrap_or(""),
            ),
            text,
        });
    }
    turns
}
