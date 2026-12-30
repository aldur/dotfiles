//! The reader for pi. Its files are in
//! `~/.pi/agent/sessions/<directory>/<time>_<uuid>.jsonl`.
//!
//! A `session` record starts the file and gives the working directory. A
//! `model_change` record gives the provider and the model. Each turn is a
//! `message` record. Its content is a text or a list of blocks with the types
//! `text`, `thinking`, `toolCall` and `toolResult`.
//!
//! Pi 1.4 stores system instructions in message `sections` fields.

use serde_json::Value;

use super::clock;
use crate::model::{flatten, Block, Turn};

pub fn blocks(message: &Value, no_tools: bool) -> Vec<Block> {
    let mut blocks = super::message_blocks(&message["content"], no_tools);
    if message["role"] == "system" {
        if let Some(sections) = message.get("sections").and_then(Value::as_object) {
            for (name, value) in sections {
                if let Some(text) = value.as_str().filter(|text| !text.is_empty()) {
                    blocks.push(Block::text(format!("{name}:\n{text}")));
                }
            }
        }
    }
    blocks
}

pub fn message_text(message: &Value, no_tools: bool) -> String {
    if message["role"] != "system" {
        return super::message_text(message, no_tools);
    }
    blocks(message, no_tools)
        .into_iter()
        .map(|block| block.text)
        .collect::<Vec<_>>()
        .join("\n\n")
}

pub fn turns(records: &[Value], no_tools: bool) -> Vec<Turn> {
    let mut turns = Vec::new();
    for (index, record) in records.iter().enumerate() {
        if record.get("type").and_then(Value::as_str) != Some("message") {
            continue;
        }
        let Some(message) = record.get("message") else {
            continue;
        };
        let text = flatten(&message_text(message, no_tools));
        if text.is_empty() {
            continue;
        }
        turns.push(Turn {
            key: (index + 1).to_string(),
            kind: message
                .get("role")
                .and_then(Value::as_str)
                .unwrap_or("?")
                .to_string(),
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
