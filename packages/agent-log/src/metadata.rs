//! A borrowing projection of JSONL metadata. Content is validated and skipped,
//! not decoded, copied, flattened or retained while listing conversations.

use std::borrow::Cow;
use std::path::Path;

use serde::de::Visitor;
use serde::{Deserialize, Deserializer};
use serde_json::Value;
use sonic_rs::LazyValue;
use std::fmt;

use crate::adapters::{self, Agent};
use crate::model::{flatten, Session};

/// Borrow ordinary JSON strings directly. Unlike a lazy JSON value, this
/// does not retain a fat JSON slice or parse each scalar a second time.
#[derive(Default)]
struct Text<'a>(Option<Cow<'a, str>>);

impl<'de: 'a, 'a> Deserialize<'de> for Text<'a> {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct TextVisitor;
        impl<'de> Visitor<'de> for TextVisitor {
            type Value = Text<'de>;
            fn expecting(&self, out: &mut fmt::Formatter<'_>) -> fmt::Result {
                out.write_str("a metadata string or null")
            }
            fn visit_borrowed_str<E>(self, value: &'de str) -> Result<Self::Value, E> {
                Ok(Text(Some(Cow::Borrowed(value))))
            }
            fn visit_str<E>(self, value: &str) -> Result<Self::Value, E> {
                Ok(Text(Some(Cow::Owned(value.to_owned()))))
            }
            fn visit_string<E>(self, value: String) -> Result<Self::Value, E> {
                Ok(Text(Some(Cow::Owned(value))))
            }
            fn visit_unit<E>(self) -> Result<Self::Value, E> {
                Ok(Text(None))
            }
            fn visit_bool<E>(self, _: bool) -> Result<Self::Value, E> {
                Ok(Text(None))
            }
            fn visit_i64<E>(self, _: i64) -> Result<Self::Value, E> {
                Ok(Text(None))
            }
            fn visit_u64<E>(self, _: u64) -> Result<Self::Value, E> {
                Ok(Text(None))
            }
            fn visit_f64<E>(self, _: f64) -> Result<Self::Value, E> {
                Ok(Text(None))
            }
            fn visit_seq<A: serde::de::SeqAccess<'de>>(
                self,
                mut seq: A,
            ) -> Result<Self::Value, A::Error> {
                while seq.next_element::<serde::de::IgnoredAny>()?.is_some() {}
                Ok(Text(None))
            }
            fn visit_map<A: serde::de::MapAccess<'de>>(
                self,
                mut map: A,
            ) -> Result<Self::Value, A::Error> {
                while map
                    .next_entry::<serde::de::IgnoredAny, serde::de::IgnoredAny>()?
                    .is_some()
                {}
                Ok(Text(None))
            }
        }
        deserializer.deserialize_any(TextVisitor)
    }
}

#[derive(Default, Deserialize)]
#[serde(default)]
struct Body<'a> {
    #[serde(borrow)]
    id: Text<'a>,
    cwd: Text<'a>,
    model: Text<'a>,
    #[serde(rename = "type")]
    kind: Text<'a>,
    role: Text<'a>,
    #[serde(deserialize_with = "lazy_content")]
    content: Option<Content<'a>>,
}

#[derive(Default, Deserialize)]
#[serde(default)]
struct Record<'a> {
    #[serde(borrow, rename = "type")]
    kind: Text<'a>,
    #[serde(alias = "created_at")]
    timestamp: Text<'a>,
    content: Text<'a>,
    cwd: Text<'a>,
    id: Text<'a>,
    #[serde(rename = "aiTitle")]
    title: Text<'a>,
    #[serde(rename = "isMeta")]
    is_meta: bool,
    #[serde(rename = "isCompactSummary")]
    is_compact_summary: bool,
    provider: Text<'a>,
    #[serde(rename = "modelId")]
    model_id: Text<'a>,
    message: Option<Body<'a>>,
    payload: Option<Body<'a>>,
}

fn text<'a>(raw: &'a Text<'_>) -> Option<&'a str> {
    raw.0.as_deref()
}

enum Content<'a> {
    Lazy(LazyValue<'a>),
    Parsed(&'a Value),
}

fn lazy_content<'de, D: Deserializer<'de>>(d: D) -> Result<Option<Content<'de>>, D::Error> {
    Ok(Option::<LazyValue>::deserialize(d)?.map(Content::Lazy))
}

fn user_title(body: &Body<'_>) -> Option<String> {
    match &body.content {
        None => Some(String::new()),
        Some(Content::Parsed(value)) => Some(adapters::user_title(value)),
        Some(Content::Lazy(raw)) => {
            let value = serde_json::from_str(raw.as_raw_str()).ok()?;
            Some(adapters::user_title(&value))
        }
    }
}

fn field<'a>(value: &'a Value, key: &str) -> Text<'a> {
    Text(value.get(key).and_then(Value::as_str).map(Cow::Borrowed))
}

fn body(value: &Value) -> Body<'_> {
    Body {
        id: field(value, "id"),
        cwd: field(value, "cwd"),
        model: field(value, "model"),
        kind: field(value, "type"),
        role: field(value, "role"),
        content: value.get("content").map(Content::Parsed),
    }
}

pub fn summarize_records(
    agent: Agent,
    path: &Path,
    records: &[Value],
    mtime: i64,
    until: Option<i64>,
) -> Session {
    let mut summary = Summary::new(path, agent, until);
    for value in records {
        let record = Record {
            kind: field(value, "type"),
            timestamp: field(
                value,
                if agent == Agent::Agy {
                    "created_at"
                } else {
                    "timestamp"
                },
            ),
            content: field(value, "content"),
            cwd: field(value, "cwd"),
            id: field(value, "id"),
            title: field(value, "aiTitle"),
            is_meta: value["isMeta"] == true,
            is_compact_summary: value["isCompactSummary"] == true,
            provider: field(value, "provider"),
            model_id: field(value, "modelId"),
            message: value.get("message").map(body),
            payload: value.get("payload").map(body),
        };
        summary.update(record).expect("content already parsed");
    }
    summary.finish(mtime)
}

/// Inspect every record with bounded working buffers. A different first cwd
/// definitively excludes Claude/Codex files; pi can change cwd later.
pub fn summarize(
    path: &Path,
    mtime: i64,
    cwd: Option<&str>,
    scratch: &mut Vec<u8>,
    query: &crate::search::Query<'_>,
    until: Option<i64>,
) -> Option<Session> {
    let mut preamble = false;
    let mut summary: Option<Summary> = None;
    let mut incompatible = false;
    let mut excluded = false;
    let mut matches = crate::search::Matches::new(query);
    loop {
        let mut reread = false;
        crate::source::lines(path, scratch, |line| {
            let record = match sonic_rs::from_str::<Record<'_>>(line) {
                Ok(record) => record,
                Err(_) if serde_json::from_str::<serde::de::IgnoredAny>(line).is_ok() => {
                    incompatible = true;
                    return false;
                }
                Err(_) => return true,
            };
            let state = match &mut summary {
                Some(state) => state,
                None => {
                    let Some(agent) = adapters::detect_record(
                        text(&record.kind).unwrap_or_default(),
                        record.payload.is_some(),
                        record.message.is_some(),
                        text(&record.content),
                    ) else {
                        preamble = true;
                        return true;
                    };
                    let state = summary.insert(Summary::new(path, agent, until));
                    // Replay the prefix without keeping an unbounded copy in memory.
                    if preamble {
                        reread = true;
                        return false;
                    }
                    state
                }
            };
            matches.record(state.agent, line);
            if state.update(record).is_none() {
                incompatible = true;
                return false;
            }
            excluded = matches!(state.agent, Agent::Claude | Agent::Codex)
                && !state.result.cwd.is_empty()
                && cwd.is_some_and(|here| here != state.result.cwd);
            !excluded
        })?;
        if !reread {
            break;
        }
    }
    if incompatible {
        return fallback(path, mtime, query, until);
    }
    if excluded {
        return None;
    }
    let session = summary?.finish(mtime);
    matches.finish(session)
}

struct Summary {
    result: Session,
    agent: Agent,
    until: i64,
    latest_in_range: Option<i64>,
}

impl Summary {
    fn new(path: &Path, agent: Agent, until: Option<i64>) -> Self {
        Self {
            until: until.unwrap_or(i64::MAX),
            latest_in_range: None,
            result: Session {
                path: path.to_string_lossy().into_owned(),
                id: if agent == Agent::Agy {
                    crate::scan::agy_id(path).unwrap_or_default().into()
                } else if agent == Agent::Claude {
                    path.file_stem()
                        .unwrap_or_default()
                        .to_string_lossy()
                        .into_owned()
                } else {
                    String::new()
                },
                agent: agent.name(),
                cwd: String::new(),
                last_activity: 0,
                model: String::new(),
                title: String::new(),
                generated_title: String::new(),
                excerpt: String::new(),
            },
            agent,
        }
    }

    fn update(&mut self, record: Record<'_>) -> Option<()> {
        let result = &mut self.result;
        let agent = self.agent;
        if let Some(stamp) = text(&record.timestamp).and_then(adapters::parse_timestamp) {
            result.last_activity = result.last_activity.max(stamp);
            if stamp <= self.until {
                self.latest_in_range = self.latest_in_range.max(Some(stamp));
            }
        }
        let kind = text(&record.kind).unwrap_or_default();
        match agent {
            Agent::Claude => {
                if result.cwd.is_empty() {
                    if let Some(cwd) = text(&record.cwd) {
                        result.cwd = cwd.to_owned();
                    }
                }
                if kind == "ai-title" {
                    if let Some(title) = text(&record.title) {
                        result.generated_title = flatten(title);
                    }
                }
                if matches!(kind, "user" | "assistant") {
                    if let Some(message) = record.message {
                        if result.model.is_empty() {
                            if let Some(model) = text(&message.model) {
                                result.model = model.to_owned();
                            }
                        }
                        if kind == "user"
                            && !record.is_meta
                            && !record.is_compact_summary
                            && result.title.is_empty()
                        {
                            result.title = user_title(&message)?;
                        }
                    }
                }
            }
            Agent::Pi => match kind {
                "session" => {
                    if let Some(cwd) = text(&record.cwd) {
                        result.cwd = cwd.to_owned();
                    }
                    if let Some(id) = text(&record.id) {
                        result.id = id.to_owned();
                    }
                }
                "model_change" => {
                    result.model = format!(
                        "{}/{}",
                        text(&record.provider).unwrap_or("?"),
                        text(&record.model_id).unwrap_or("?")
                    );
                }
                "message" if result.title.is_empty() => {
                    if let Some(message) = record.message {
                        if text(&message.role) == Some("user") {
                            result.title = user_title(&message)?;
                        }
                    }
                }
                _ => {}
            },
            Agent::Agy => {
                if result.cwd.is_empty() {
                    if let Some(cwd) = text(&record.cwd) {
                        result.cwd = cwd.to_owned();
                    }
                }
                if kind == "USER_INPUT" && result.title.is_empty() {
                    let content = text(&record.content).unwrap_or_default().trim();
                    let request = content
                        .strip_prefix("<USER_REQUEST>")
                        .map_or(content, |body| {
                            body.split("</USER_REQUEST>").next().unwrap_or_default()
                        });
                    result.title = flatten(request);
                }
            }
            Agent::Codex => {
                if let Some(payload) = record.payload {
                    if result.id.is_empty() {
                        if let Some(id) = text(&payload.id) {
                            result.id = id.to_owned();
                        }
                    }
                    if result.cwd.is_empty() {
                        if let Some(cwd) = text(&payload.cwd) {
                            result.cwd = cwd.to_owned();
                        }
                    }
                    if let Some(model) = text(&payload.model) {
                        result.model = model.to_owned();
                    }
                    if result.title.is_empty()
                        && text(&payload.kind) == Some("message")
                        && text(&payload.role) == Some("user")
                    {
                        result.title = user_title(&payload)?;
                    }
                }
            }
        }
        Some(())
    }

    fn finish(mut self, mtime: i64) -> Session {
        // If every record is too new, keep the real time so the filter excludes it.
        if let Some(stamp) = self.latest_in_range {
            self.result.last_activity = stamp;
        } else if self.result.last_activity <= 0 {
            self.result.last_activity = mtime;
        }
        self.result
    }
}

fn fallback(
    path: &Path,
    mtime: i64,
    query: &crate::search::Query<'_>,
    until: Option<i64>,
) -> Option<Session> {
    let (records, _) = crate::scan::parse_file(path)?;
    let agent = adapters::detect(&records)?;
    let session = summarize_records(agent, path, &records, mtime, until);
    let mut matches = crate::search::Matches::new(query);
    for record in &records {
        matches.text(&adapters::text(agent, record));
    }
    matches.finish(session)
}
