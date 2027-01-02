//! agent-log shows coding sessions in one picker.
//!
//! This program reads the files, summarizes them and shows the text. fzf makes
//! the selection. The key commands of fzf start this program again with the
//! hidden subcommands that have a name with the prefix `_`. The input label of fzf
//! holds the state of the picker. Thus no state files are necessary.

use std::io::{IsTerminal, Write};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};

mod adapters;
mod context;
mod metadata;
mod model;
mod render;
mod scan;
mod search;
mod source;
mod style;

use adapters::Agent;

const USAGE: &str = "\
agent-log — browse Claude Code, pi, Codex and AgY conversations

Usage: agent-log [options] [PATH]

PATH is a transcript or a directory. A transcript (any supported format,
detected by content) opens its turns. A directory limits the picker to the
conversations recorded in it. Without PATH, show conversations from
the current directory.

Options:
  --all             Show conversations from all projects
  --include-empty   Include conversations without a user request
  --agent <name>    Only claude, pi, codex or agy
  -S, --since TIME  Activity at or after TIME
  -U, --until TIME  Activity at or before TIME
  --query <text>    Start with this search
  --no-tools        Hide tool calls and results
  --show-model      Show model (in the picker, use two lines per row)
  --newest          Take the most recent conversation and print it (no picker)
  --full            Print the whole conversation
  --turn <n>        Print turn n as numbered by --list (negative counts from the end)
  --list            Print the picker rows instead of running fzf
  --table           Show sessions with resume commands for each project
  --json            Print a JSON array of sessions (last_activity: Unix seconds)
  --resume          Print resume commands without running them
  --plain           Do not render markdown with glow or bat
  --color <when>    always, never or auto (default: auto; NO_COLOR is honoured)
  -h, --help        Show this help

TIME is relative to launch (-30m, -6h, -3d, -2w) or UTC (YYYY-MM-DD or
'YYYY-MM-DD HH:MM'). A date means midnight. Rows show the last activity
in the interval, even if a conversation continued later. Keep all turns.
Example: agent-log --agent codex --since -3d

AgY: without a transcript, use the binary file modification time and
the task heading.

Output: on a terminal, agent-log renders markdown with glow or bat, and
--full uses a pager. In a pipe, the output is plain markdown.

Search: exact by default. Each space-separated word must occur, in any case.
A conversation matches on its title and all its text, including thinking and
tool traffic. The picker shows a matching passage below the title.
A turn matches on its own text. ctrl-s switches to the fuzzy
search of fzf on the title or the turn text. The input label shows the filters.

Rows are newest first. Printed turns and --full are in chronological order.
No caches or indexes: every request reads the original transcripts.
";

const SESSION_HELP: &str = "enter             open conversation
alt-s             this project / all projects
alt-f             cycle agents (claude, codex, pi, agy, all)
alt-r             clear search and show all projects, agents and times
alt-m             show/hide model and details below titles";
const TURN_HELP: &str = "enter             print selected turns (or the focused turn)
tab / shift-tab   mark/unmark turns";
const COMMON_HELP: &str = "ctrl-o            print whole conversation and exit
alt-a             whole conversation in pager
alt-v             whole conversation in nvim
alt-i             print session id and exit
alt-c             print resume command and exit
ctrl-s            exact/fuzzy search
ctrl-t            show/hide tools
alt-e             expand/collapse context, thinking and tool details
alt-p             show/hide preview
alt-w             wrap/unwrap rows
alt-g / alt-G     oldest / newest row
pgup/pgdn         scroll preview by a page
shift-up/down     scroll preview by a line (also alt-up/down)
mouse wheel       scroll the pane under the pointer
ctrl-/            show/hide help (also alt-h or f1)
esc               close picker";

fn usage() -> String {
    format!(
        "{USAGE}\nConversation picker:\n{SESSION_HELP}\n\nTurn picker:\n{TURN_HELP}\n\n\
         Both pickers:\n{COMMON_HELP}\n"
    )
}

#[derive(Clone, Copy)]
enum Report {
    Table,
    Json,
    Resume,
}

#[derive(Default)]
struct Options {
    include_empty: bool,
    all: bool,
    agent: Option<Agent>,
    since: Option<i64>,
    until: Option<i64>,
    newest: bool,
    full: bool,
    list: bool,
    report: Option<Report>,
    show_model: bool,
    plain: bool,
    no_tools: bool,
    turn: Option<i64>,
    color: Option<String>,
    query: String,
    target: Option<PathBuf>,
}

/// The input label keeps the filter state between fzf commands.
#[derive(Clone, Copy, Default)]
struct State {
    all_time: bool,
    agent: Option<Agent>,
    turns: bool,
    all: bool,
    dialogue: bool,
    fuzzy: bool,
    details: bool,
}

impl State {
    fn label(self) -> String {
        let mut words = vec![match (self.turns, self.all) {
            (true, _) => "turns",
            (false, true) => "all projects",
            (false, false) => "this project",
        }];
        if !self.turns {
            words.push(self.agent.map_or("all agents", Agent::name));
            if self.all_time {
                words.push("all time");
            }
        }
        for (on, word) in [
            (self.dialogue, "dialogue"),
            (self.fuzzy, "fuzzy"),
            (self.details, "details"),
        ] {
            if on {
                words.push(word);
            }
        }
        format!(" {} ", words.join(" · "))
    }

    fn parse(label: &str) -> Self {
        let words: Vec<&str> = label.split(" · ").map(str::trim).collect();
        let has = |word| words.contains(&word);
        State {
            all_time: has("all time"),
            agent: words.iter().find_map(|word| Agent::parse(word)),
            turns: has("turns"),
            all: has("all projects"),
            dialogue: has("dialogue"),
            fuzzy: has("fuzzy"),
            details: has("details"),
        }
    }

    fn current() -> Self {
        std::env::var("FZF_INPUT_LABEL")
            .map(|label| Self::parse(&label))
            .unwrap_or_default()
    }
}

/// Write text to the output.
///
/// Rust disables SIGPIPE. Thus `println!` to a closed pipe stops the program
/// with an error. A command such as `agent-log --list | head` closes the pipe.
/// This function stops the program without an error.
fn emit(text: &str) {
    use std::io::ErrorKind;
    let mut out = std::io::stdout().lock();
    match out.write_all(text.as_bytes()).and_then(|_| out.flush()) {
        Err(e) if e.kind() == ErrorKind::BrokenPipe => std::process::exit(0),
        _ => {}
    }
}

fn emit_rows(rows: &[String]) {
    if !rows.is_empty() {
        emit(&format!("{}\n", rows.join("\n")));
    }
}

fn fail(message: &str) -> ! {
    eprintln!("agent-log: {message}");
    std::process::exit(2);
}

fn time_bound(value: &str, now: i64) -> Option<i64> {
    if let Some(seconds) = value.strip_prefix('@') {
        return seconds.parse().ok();
    }
    if let Some(offset) = value.strip_prefix('-') {
        let scale = match offset.as_bytes().last()? {
            b'm' => 60,
            b'h' => 3600,
            b'd' => 86400,
            b'w' => 604_800,
            _ => return None,
        };
        let count = &offset[..offset.len() - 1];
        if !count.bytes().all(|b| b.is_ascii_digit()) {
            return None;
        }
        return now.checked_sub(count.parse::<i64>().ok()?.checked_mul(scale)?);
    }
    let date = match value.len() {
        10 => format!("{value} 00:00"),
        16 => value.to_string(),
        _ => return None,
    };
    let seconds = adapters::parse_timestamp(&format!("{date}:00"))?;
    (scan::format_when(seconds) == date).then_some(seconds)
}

fn now_seconds() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs() as i64
}

fn parse_args(args: &[String]) -> Options {
    let now = now_seconds();
    let bound = |value: &str| {
        time_bound(value, now).unwrap_or_else(|| fail(&format!("invalid time: {value}")))
    };
    let mut opts = Options::default();
    let mut index = 0;
    while index < args.len() {
        let arg = args[index].as_str();
        let mut next = || {
            index += 1;
            args.get(index)
                .cloned()
                .unwrap_or_else(|| fail(&format!("{arg} needs a value")))
        };
        match arg {
            "-h" | "--help" => {
                emit(&usage());
                std::process::exit(0);
            }
            "--include-empty" => opts.include_empty = true,
            "--all" => opts.all = true,
            "--newest" => opts.newest = true,
            "--full" => opts.full = true,
            "--list" => opts.list = true,
            "--table" | "--json" | "--resume" => {
                if opts.report.is_some() {
                    fail("choose one of --table, --json or --resume");
                }
                opts.report = Some(match arg {
                    "--table" => Report::Table,
                    "--json" => Report::Json,
                    _ => Report::Resume,
                });
            }
            "--show-model" => opts.show_model = true,
            "--plain" => opts.plain = true,
            "--no-tools" => opts.no_tools = true,
            "--color" => opts.color = Some(next()),
            "--query" => opts.query = next(),
            other if other.starts_with("--color=") => {
                opts.color = Some(other.trim_start_matches("--color=").to_string())
            }
            "-S" | "--since" => opts.since = Some(bound(&next())),
            "-U" | "--until" => opts.until = Some(bound(&next())),
            "--agent" => {
                let name = next();
                opts.agent = Some(
                    Agent::parse(&name).unwrap_or_else(|| fail(&format!("unknown agent: {name}"))),
                );
            }
            "--turn" => {
                let value = next();
                opts.turn =
                    Some(value.parse().unwrap_or_else(|_| {
                        fail(&format!("--turn wants an integer, got {value}"))
                    }));
            }
            other if other.starts_with("--") => fail(&format!("unknown flag: {other}")),
            other => {
                if opts.target.is_some() {
                    fail(&format!("extra argument: {other}"));
                }
                opts.target = Some(PathBuf::from(other));
            }
        }
        index += 1;
    }
    if opts.report.is_some() && (opts.list || opts.full || opts.turn.is_some()) {
        fail("session reports cannot use --list, --full or --turn");
    }
    if opts
        .since
        .zip(opts.until)
        .is_some_and(|(start, end)| start > end)
    {
        fail("--since must not be later than --until");
    }
    opts
}

/// The value of `--color` at any position. The hidden subcommands read their
/// arguments directly.
fn colour_choice(argv: &[String]) -> Option<&str> {
    if let Some(inline) = argv.iter().find_map(|a| a.strip_prefix("--color=")) {
        return Some(inline);
    }
    argv.iter()
        .position(|a| a == "--color")
        .and_then(|i| argv.get(i + 1))
        .map(String::as_str)
}

fn home() -> PathBuf {
    std::env::var("HOME").map(PathBuf::from).unwrap_or_default()
}

/// The sessions to list, and whether they come from all the projects.
///
/// A directory other than the home of the user can hold the directories of
/// the agents, like a home that ~/Work/evals keeps from a run. Then list all
/// the conversations in it. Only the contents of the directory decide, not
/// the query, so a search cannot change the scope.
fn find_sessions(opts: &Options, cwd: &Path) -> (Vec<model::Session>, bool) {
    let stores = scan::other_home_roots(cwd);
    let user_home = home().canonicalize().unwrap_or_else(|_| home());
    if opts.target.is_some() && cwd != user_home && stores.iter().any(|(_, root)| root.is_dir()) {
        return (collect_sessions(opts, cwd, stores, true), true);
    }
    (
        collect_sessions(opts, cwd, scan::roots(&home()), opts.all),
        opts.all,
    )
}

fn collect_sessions(
    opts: &Options,
    cwd: &Path,
    roots: Vec<(Agent, PathBuf)>,
    all: bool,
) -> Vec<model::Session> {
    let mut paths = Vec::new();
    let mut agy = Vec::new();
    let mut logs = Vec::new();
    // Match the first writable path in modules/home/agent-sandbox/launch.py.
    let workspace = (!all).then(|| {
        use sha2::{Digest, Sha256};
        format!("{:x}", Sha256::digest(cwd.as_os_str().as_encoded_bytes()))
    });
    let mut project_brain = None;
    for (agent, root) in roots {
        if opts.agent.is_some_and(|want| want != agent) {
            continue;
        }
        if agent != Agent::Agy {
            scan::find_files(&root, "jsonl", &mut paths);
        } else if root.ends_with("brain") {
            project_brain = workspace.as_ref().map(|key| root.join(key));
            scan::find_files(&root, "jsonl", &mut logs);
        } else {
            let directory = workspace.as_ref().map(|key| root.join(key));
            scan::find_files(directory.as_deref().unwrap_or(&root), "pb", &mut agy);
        }
    }
    paths.extend(logs.into_iter().filter(|path| scan::agy_id(path).is_some()));
    let here = cwd.to_string_lossy();
    let terms = scan::search_terms(&opts.query);
    let mut sessions = scan::summarize_all(
        &paths,
        opts.agent,
        &terms,
        (!all).then_some(here.as_ref()),
        opts.until,
    );
    // Use the workspace key only when AgY did not record a directory.
    if let Some(brain) = project_brain {
        for session in &mut sessions {
            if session.cwd.is_empty() && Path::new(&session.path).starts_with(&brain) {
                session.cwd = here.to_string();
            }
        }
    }
    // A readable transcript takes precedence even if its text or directory does not match.
    let mut recorded: std::collections::HashSet<_> = sessions
        .iter()
        .filter(|s| s.agent == "agy")
        .map(|s| s.id.clone())
        .collect();
    if !terms.is_empty() {
        for path in &paths {
            if let Some(id) = scan::agy_id(path) {
                if !recorded.contains(id)
                    && scan::turn_record(path, 1).is_some_and(|(agent, _)| agent == Agent::Agy)
                {
                    recorded.insert(id.to_owned());
                }
            }
        }
    }
    let query = search::Query::new(&terms);
    for path in agy {
        if let Some(mut session) = scan::agy_session(&path) {
            if !all {
                session.cwd = here.to_string();
            }
            if !recorded.contains(&session.id) {
                sessions.extend(search::Matches::new(&query).finish(session));
            }
        }
    }
    sessions.retain(|s| {
        (all || s.cwd == here)
            && (opts.include_empty || !s.title.is_empty())
            && opts.since.is_none_or(|start| s.last_activity >= start)
            && opts.until.is_none_or(|end| s.last_activity <= end)
    });
    sessions.sort_by(|a, b| {
        b.last_activity
            .cmp(&a.last_activity)
            .then_with(|| a.path.cmp(&b.path))
    });
    sessions
}

#[derive(Clone, Copy)]
enum SessionLayout<'a> {
    Picker(&'a [String]),
    List { show_model: bool },
}

fn activity_age(seconds: i64) -> String {
    match seconds {
        ..=59 => "now".into(),
        60..=3599 => format!("{}m ago", seconds / 60),
        3600..=86_399 => format!("{}h ago", seconds / 3600),
        86_400..=604_799 => format!("{}d ago", seconds / 86_400),
        604_800..=31_535_999 => format!("{}w ago", seconds / 604_800),
        _ => format!("{}y ago", seconds / 31_536_000),
    }
}

/// Search full text on demand. Keep paths and IDs in fields 2 and 4.
fn session_rows(
    sessions: &[model::Session],
    show_project: bool,
    layout: SessionLayout<'_>,
) -> Vec<String> {
    let now = now_seconds();
    let model_width = sessions
        .iter()
        .map(|s| model::flatten(&s.model).chars().count())
        .max()
        .unwrap_or(1)
        .max(1);
    sessions
        .iter()
        .map(|s| {
            let project = if show_project {
                let name = Path::new(&s.cwd)
                    .file_name()
                    .unwrap_or_default()
                    .to_string_lossy();
                let name =
                    if matches!(layout, SessionLayout::Picker(_)) && name.chars().count() > 18 {
                        format!("{}…", model::truncate(&name, 17))
                    } else {
                        name.into_owned()
                    };
                style::dim(&format!("[{name}] "))
            } else {
                String::new()
            };
            let name = model::flatten(&s.model);
            let when = scan::format_when(s.last_activity);
            let agent = style::dim(&format!("{:<6}", s.agent));
            match layout {
                SessionLayout::Picker(terms) => {
                    let mut title = s.display_title().to_owned();
                    let mut snippet = String::new();
                    if !s.excerpt.is_empty() {
                        let hit = excerpt(&s.excerpt, terms);
                        if s.excerpt == title {
                            title = hit;
                        } else {
                            snippet = format!("\n {} {hit}", style::dim("↳"));
                        }
                    }
                    let age = style::dim(&format!("{:<7}", activity_age(now - s.last_activity)));
                    let model = if name.is_empty() {
                        String::new()
                    } else {
                        style::dim(&format!("[{name}] "))
                    };
                    let details = format!("{}  {agent} {model}{project}", style::dim(&when));
                    format!(
                        "{age}  {agent} {project}\t{}\t{title}\t{}\t{details}\t{snippet}",
                        s.path, s.id
                    )
                }
                SessionLayout::List { show_model } => {
                    let name = if name.is_empty() { "?" } else { &name };
                    let label = format!("[{name}]");
                    let model = style::dim(&format!("{label:<width$} ", width = model_width + 2));
                    format!(
                        "{}  {agent} {project}{}{}\t{}\t\t{}",
                        style::dim(&when),
                        if show_model { &model } else { "" },
                        s.display_title(),
                        s.path,
                        s.id
                    )
                }
            }
        })
        .collect()
}

/// The turns in chronological order: the position, the record key, and the
/// kind, time and text fields. With search terms, keep only the turns that
/// contain all of them, and start the text near the first match.
fn turn_rows(path: &Path, no_tools: bool, terms: &[String]) -> Vec<(usize, String, String)> {
    scan::turns(path, no_tools)
        .unwrap_or_else(|| fail(&format!("cannot read transcript {}", path.display())))
        .into_iter()
        .enumerate()
        .filter(|(_, t)| search::contains_all(&t.text, terms))
        .map(|(index, t)| {
            // Without terms, keep all text: fzf searches the row in the fuzzy
            // mode. The UI clips rows instead of hiding body fields with
            // --with-nth (which would also hide matches).
            let text = if terms.is_empty() {
                t.text.clone()
            } else {
                excerpt(&t.text, terms)
            };
            (
                index + 1,
                t.key.clone(),
                format!(
                    "{}\t{}\t{text}",
                    style::dim(&format!("{:<14}", model::truncate(&t.kind, 14))),
                    style::dim(&format!("{:>8}", t.time)),
                ),
            )
        })
        .collect()
}

/// The text from shortly before the first match, with the matches marked.
/// This program does the exact search, thus fzf marks no matches.
fn excerpt(text: &str, terms: &[String]) -> String {
    let ranges = search::ranges(text, terms);
    let Some(&(first, _)) = ranges.first() else {
        return text.to_string();
    };
    let start = text[..first]
        .char_indices()
        .rev()
        .nth(30)
        .map_or(0, |(index, _)| index);
    let mut out = String::from(if start > 0 { "…" } else { "" });
    let mut at = start;
    for (from, to) in ranges {
        out.push_str(&text[at..from]);
        out.push_str(&style::matched(&text[from..to]));
        at = to;
    }
    out.push_str(&text[at..]);
    out
}

/// Write markdown. On a terminal, render it with glow or bat, in a pager if
/// `paged`. These programs change the line breaks, and this makes a file
/// incorrect. Thus a pipe gets the text without changes.
fn show(text: &str, render: bool, paged: bool) {
    if !std::io::stdout().is_terminal() {
        emit(text);
        return;
    }
    if render {
        let renderers: [(&str, &[&str]); 2] = if paged {
            [
                ("glow", &["-p", "-"]),
                (
                    "bat",
                    &["--language=markdown", "--style=plain", "--paging=always"],
                ),
            ]
        } else {
            [
                ("glow", &["-"]),
                (
                    "bat",
                    &["--language=markdown", "--style=plain", "--paging=never"],
                ),
            ]
        };
        for (program, args) in renderers {
            if pipe_through(program, args, text) {
                return;
            }
        }
    }
    if paged {
        page(text);
    } else {
        emit(text);
    }
}

/// Render markdown only on a terminal and without --plain. Colour applies to
/// the text that is not rendered.
fn output_style(plain: bool, colour: Option<&str>) -> bool {
    let render = !plain && std::io::stdout().is_terminal();
    style::set(!render && style::resolve(colour));
    render
}

fn page(text: &str) {
    if let Ok(pager) = std::env::var("PAGER") {
        if !pager.trim().is_empty() && pipe_through("sh", &["-c", &pager], text) {
            return;
        }
    }
    if pipe_through("less", &["-R"], text) {
        return;
    }
    emit(text);
}

/// Quote a value for use inside an fzf action string. fzf gives the
/// action to `$SHELL -c`. A transcript path contains the name of the
/// project directory, and that name can contain `$(…)`, a backtick or a
/// quote. Single quotes make the value literal; `'\''` gives one literal
/// quote.
fn shell_quote(text: &str) -> String {
    format!("'{}'", text.replace('\'', "'\\''"))
}

/// Write the conversation to a private file and open nvim on it. A fixed
/// name in /tmp is not safe: an other user can predict the name, put a
/// symbolic link there, or read the transcript. Thus create the file with
/// `O_EXCL` and mode 0600, prefer `XDG_RUNTIME_DIR`, and remove the file
/// after nvim stops.
fn view_in_nvim(text: &str) {
    use std::os::unix::fs::OpenOptionsExt;
    let dir = std::env::var("XDG_RUNTIME_DIR")
        .map(PathBuf::from)
        .ok()
        .filter(|d| d.is_dir())
        .unwrap_or_else(std::env::temp_dir);
    for attempt in 0..100 {
        let path = dir.join(format!("agent-log-{}-{attempt}.md", std::process::id()));
        let mut file = match std::fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .open(&path)
        {
            Ok(file) => file,
            Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => continue,
            Err(e) => fail(&format!("cannot create {}: {e}", path.display())),
        };
        let _ = file.write_all(text.as_bytes());
        drop(file);
        let _ = Command::new("nvim").arg("-R").arg(&path).status();
        let _ = std::fs::remove_file(&path);
        return;
    }
    fail("cannot create a temporary file");
}

/// Send `text` to the input of a command. The result is false if the program
/// is not available. Then the caller can try the next program.
fn pipe_through(program: &str, args: &[&str], text: &str) -> bool {
    let Ok(mut child) = Command::new(program)
        .args(args)
        .stdin(Stdio::piped())
        .spawn()
    else {
        return false;
    };
    if let Some(stdin) = child.stdin.as_mut() {
        let _ = stdin.write_all(text.as_bytes());
    }
    let _ = child.wait();
    true
}

#[derive(Clone, Copy, PartialEq)]
enum Picker {
    Sessions,
    Turns,
}

/// The commands that a picker gives to fzf. `rows` gets the query and reads
/// the state from the input label. `conversation` is the transcript, as a path or
/// as a field of the focused row.
struct Commands {
    rows: String,
    preview: String,
    conversation: String,
}

/// The result of a picker: the query, the key that closed it, its state and
/// the selected rows.
struct Picked {
    query: String,
    action: String,
    state: State,
    rows: Vec<String>,
}

fn run_fzf(
    exe: &str,
    rows: &[String],
    picker: Picker,
    state: State,
    query: &str,
    commands: &Commands,
    args: &[String],
) -> Option<Picked> {
    let exe = shell_quote(exe);
    // The tools change the preview of a conversation, and the rows of a
    // turn picker.
    let (help, footer, hidden, tools) = match picker {
        Picker::Sessions => (
            SESSION_HELP,
            "enter open   alt-f agent   alt-s scope   alt-m layout",
            ",hidden",
            "refresh-preview".to_string(),
        ),
        Picker::Turns => (
            TURN_HELP,
            "enter print   tab mark   ctrl-t tools   alt-e details",
            "",
            format!("reload({})+first", commands.rows),
        ),
    };
    let footer = format!("{footer}\nalt-p preview   ctrl-s mode   ctrl-/ help   esc close");
    let empty = match picker {
        Picker::Sessions => "No matching conversations\nctrl-u clear query   alt-r reset filters",
        Picker::Turns => "No matching turns.  ctrl-u clear query",
    };
    // fzf cancels the previous reload when a new character arrives.
    let delay = if picker == Picker::Sessions {
        "sleep 0.06; exec "
    } else {
        ""
    };
    let mut child = Command::new("fzf")
        .args([
            "--style=minimal",
            "--reverse",
            "--ansi",
            "--delimiter=\t",
            "--no-sort",
            "-i",
            "--no-wrap",
            "--no-hscroll",
            "--info=inline-right",
            "--no-separator",
            "--border=top",
            "--border-label-pos=2",
            "--padding=1,1,0",
            "--gap=0",
            "--pointer=▌",
            "--marker=●",
            "--color=fg+:cyan:bold,bg+:-1,pointer:cyan,prompt:-1,header:dim,label:bold,footer:dim",
            "--header-first",
            "--footer-border=top",
            "--print-query",
            "--bind=start:hide-header+first",
            "--bind=f1:toggle-header",
            "--bind=alt-h:toggle-header",
            "--bind=ctrl-/:toggle-header",
            "--bind=alt-w:toggle-wrap",
            "--bind=alt-p:toggle-preview",
            "--bind=alt-g:last,alt-G:first",
            // Paging the list changes the focused row and restarts its
            // preview. These bindings scroll the existing preview instead.
            "--bind=pgup:preview-page-up,pgdn:preview-page-down",
            "--bind=shift-up:preview-up,shift-down:preview-down",
            "--bind=alt-up:preview-up,alt-down:preview-down",
            "--bind=preview-scroll-up:preview-up,preview-scroll-down:preview-down",
            "--wrap-sign=↳ ",
            "--ellipsis=…",
        ])
        .arg("--prompt=› ")
        .arg("--input-border=top")
        .arg("--input-label-pos=2")
        .arg(format!("--input-label={}", state.label()))
        .arg("--bind=ctrl-u:clear-query")
        .arg(format!("--query={query}"))
        .args(state.fuzzy.then_some("--bind=start:+unbind(change)"))
        .args((!state.fuzzy).then_some("--disabled"))
        .arg(format!("--header={help}\n{COMMON_HELP}"))
        .arg(format!("--footer={footer}"))
        .arg(format!(
            "--bind=result-final:transform-footer:if [ \"$FZF_MATCH_COUNT\" = 0 ]; then echo '{empty}'; else echo '{footer}'; fi"
        ))
        .arg(format!("--preview={}", commands.preview))
        .arg(format!(
            "--preview-window=right,55%,wrap,border-left{hidden},<74(down,50%,border-top{hidden})"
        ))
        .arg(format!("--bind=change:reload({delay}{})", commands.rows))
        .arg(format!(
            "--bind=ctrl-s:transform({exe} _toggle fuzzy)+reload({})",
            commands.rows
        ))
        .arg(format!(
            "--bind=ctrl-t:transform({exe} _toggle dialogue)+{tools}"
        ))
        .arg(format!(
            "--bind=alt-e:transform({exe} _toggle details)+refresh-preview+show-preview"
        ))
        .arg(format!(
            "--bind=alt-a:execute({exe} _page {})",
            commands.conversation
        ))
        .arg(format!(
            "--bind=alt-v:execute({exe} _view {})",
            commands.conversation
        ))
        .arg(format!("--bind=enter:transform({exe} _accept enter)"))
        .arg(format!("--bind=ctrl-o:transform({exe} _accept all)"))
        .arg(format!("--bind=alt-i:transform({exe} _accept id)"))
        .arg(format!("--bind=alt-c:transform({exe} _accept resume)"))
        .args(args)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()
        .unwrap_or_else(|e| fail(&format!("cannot run fzf: {e}")));
    {
        let stdin = child.stdin.as_mut().expect("piped");
        let end = if picker == Picker::Sessions {
            '\0'
        } else {
            '\n'
        };
        for row in rows {
            if write!(stdin, "{row}{end}").is_err() {
                break;
            }
        }
    }
    let output = child.wait_with_output().ok()?;
    if !output.status.success() {
        return None;
    }
    // `--print-query` writes the query first. `_accept` adds the key and the
    // input label. The selected rows follow.
    let text = String::from_utf8_lossy(&output.stdout);
    let mut lines = text.lines().map(str::to_string);
    let query = lines.next()?;
    let action = lines.next()?;
    let state = State::parse(&lines.next()?);
    let rows: Vec<String> = lines.filter(|line| !line.is_empty()).collect();
    (!rows.is_empty()).then_some(Picked {
        query,
        action,
        state,
        rows,
    })
}

/// The key commands of fzf. They read the state from `FZF_INPUT_LABEL`.
fn hidden_command(argv: &[String]) {
    let arg = |index: usize, name: &str| -> String {
        argv.get(index)
            .cloned()
            .unwrap_or_else(|| fail(&format!("{} needs a {name}", argv[0])))
    };
    let state = State::current();
    match argv[0].as_str() {
        "_sessions" => {
            let mut opts = parse_args(&argv[1..]);
            opts.all |= state.all;
            if state.all_time {
                opts.since = None;
                opts.until = None;
            }
            opts.agent = state.agent.or(opts.agent);
            if state.fuzzy {
                // fzf filters the titles itself.
                opts.query.clear();
            }
            style::set(style::resolve(opts.color.as_deref().or(Some("always"))));
            let cwd = opts
                .target
                .clone()
                .unwrap_or_else(|| std::env::current_dir().unwrap_or_default());
            let (sessions, all) = find_sessions(&opts, &cwd);
            let terms = scan::search_terms(&opts.query);
            for row in session_rows(&sessions, all, SessionLayout::Picker(&terms)) {
                emit(&format!("{row}\0"));
            }
        }
        "_turns" => {
            let opts = parse_args(&argv[1..]);
            let path = opts.target.unwrap_or_else(|| fail("_turns needs a path"));
            style::set(style::resolve(opts.color.as_deref().or(Some("always"))));
            let query = if state.fuzzy { "" } else { &opts.query };
            let rows: Vec<String> = turn_rows(
                &path,
                opts.no_tools || state.dialogue,
                &scan::search_terms(query),
            )
            .into_iter()
            .rev()
            .map(|(_, key, fields)| format!("{key}\t{fields}"))
            .collect();
            emit_rows(&rows);
        }
        "_preview" => {
            let path = PathBuf::from(arg(1, "path"));
            let key = argv
                .iter()
                .position(|a| a == "--turn")
                .and_then(|i| argv.get(i + 1));
            style::set(style::resolve(colour_choice(argv)));
            emit(&render::readable(
                &path,
                key.map(String::as_str),
                state.details || argv.iter().any(|a| a == "--expanded"),
                state.dialogue || argv.iter().any(|a| a == "--no-tools"),
            ));
        }
        "_page" => {
            let path = PathBuf::from(arg(1, "path"));
            let render = output_style(false, None);
            let no_tools = state.dialogue || argv.iter().any(|a| a == "--no-tools");
            show(&render::full(&path, no_tools), render, true);
        }
        "_view" => {
            let path = PathBuf::from(arg(1, "path"));
            // The file holds markdown; nvim adds the colours.
            style::set(false);
            view_in_nvim(&render::full(&path, state.dialogue));
        }
        "_toggle" => {
            let mut next = state;
            let extra = match arg(1, "state").as_str() {
                "reset" => {
                    next.agent = None;
                    next.all = true;
                    next.all_time = true;
                    "+change-border-label( Conversations )"
                }
                "agent" => {
                    next.agent = match state.agent {
                        None => Some(Agent::Claude),
                        Some(Agent::Claude) => Some(Agent::Codex),
                        Some(Agent::Codex) => Some(Agent::Pi),
                        Some(Agent::Pi) => Some(Agent::Agy),
                        Some(Agent::Agy) => None,
                    };
                    ""
                }
                "all" => {
                    next.all = !next.all;
                    ""
                }
                "dialogue" => {
                    next.dialogue = !next.dialogue;
                    ""
                }
                "details" => {
                    next.details = !next.details;
                    ""
                }
                "fuzzy" => {
                    next.fuzzy = !next.fuzzy;
                    // The exact search runs in this program at each change
                    // of the query. The fuzzy search runs in fzf.
                    if next.fuzzy {
                        "+unbind(change)+enable-search"
                    } else {
                        "+rebind(change)+disable-search"
                    }
                }
                other => fail(&format!("unknown state: {other}")),
            };
            emit(&format!("change-input-label({}){extra}", next.label()));
            if next.fuzzy != state.fuzzy && !next.turns {
                emit(if next.fuzzy {
                    "+change-ghost(Search titles)"
                } else {
                    "+change-ghost(Search full transcripts)"
                });
            }
        }
        "_accept" => {
            // fzf writes these lines after the query and before the rows.
            emit(&format!(
                "print({})+print({})+accept",
                arg(1, "key"),
                state.label().trim()
            ));
        }
        other => fail(&format!("unknown command: {other}")),
    }
}

fn print_resume(path: &Path) {
    if let Some(command) = scan::summarize_file(path).and_then(|s| s.resume()) {
        emit(&format!("{command}\n"));
    } else {
        fail("no resume command for this session");
    }
}

fn print_report(report: Report, sessions: &[model::Session]) {
    if matches!(report, Report::Json) {
        let rows: Vec<_> = sessions
            .iter()
            .map(|s| {
                serde_json::json!({
                    "agent": s.agent, "id": s.id, "cwd": s.cwd, "path": s.path,
                    "model": s.model, "title": s.title, "last_activity": s.last_activity,
                    "resume": s.resume(),
                })
            })
            .collect();
        emit(&format!("{}\n", serde_json::Value::Array(rows)));
        return;
    }
    if matches!(report, Report::Resume) {
        for command in sessions.iter().filter_map(model::Session::resume) {
            emit(&format!("{command}\n"));
        }
        return;
    }
    print_table(sessions);
}

fn clipped(text: &str, width: usize) -> String {
    if text.chars().nth(width).is_some() {
        format!("{}…", model::truncate(text, width - 1))
    } else {
        text.to_owned()
    }
}

fn print_table(sessions: &[model::Session]) {
    let width = std::env::var("COLUMNS")
        .ok()
        .and_then(|n| n.parse::<usize>().ok())
        .unwrap_or(132)
        .clamp(60, 240);
    let compact = width < 112;
    let project_name = |s: &model::Session| {
        let name = Path::new(&s.cwd)
            .file_name()
            .and_then(|v| v.to_str())
            .unwrap_or("—");
        model::flatten(name)
    };
    let project_width = sessions
        .iter()
        .map(|s| project_name(s).chars().count())
        .max()
        .unwrap_or(0)
        .clamp(7, if compact { 14 } else { 18 });
    let title_width = width - 20 - project_width - if compact { 0 } else { 55 };
    let header = format!(
        "{:<16}  {:<project_width$}  {:<title_width$}{}",
        "LAST ACTIVE UTC",
        "PROJECT",
        "TITLE",
        if compact { "" } else { "  RESUME IN PROJECT" }
    );
    emit(&format!(
        "{}\n{}\n",
        style::bold(header.trim_end()),
        style::dim(&"─".repeat(width))
    ));
    for s in sessions {
        let project = clipped(&project_name(s), project_width);
        let title = clipped(s.display_title(), title_width);
        let command = s
            .command()
            .unwrap_or_else(|| format!("{} (no resume ID)", s.agent));
        let when = style::dim(&scan::format_when(s.last_activity));
        let project = style::bold(&format!("{project:<project_width$}"));
        let command = style::assistant(&command);
        if compact {
            emit(&format!("{when}  {project}  {title}\n    {command}\n"));
        } else {
            emit(&format!(
                "{when}  {project}  {title:<title_width$}  {command}\n"
            ));
        }
    }
}

/// Print the session id of a transcript.
fn print_id(path: &Path) {
    let id = scan::summarize_file(path).map(|s| s.id).unwrap_or_default();
    emit(&format!("{id}\n"));
}

fn main() {
    let argv: Vec<String> = std::env::args().skip(1).collect();
    if argv.first().is_some_and(|a| a.starts_with('_')) {
        hidden_command(&argv);
        return;
    }
    let exe = std::env::current_exe()
        .map(|p| p.to_string_lossy().to_string())
        .unwrap_or_else(|_| "agent-log".to_string());

    let opts = parse_args(&argv);
    let cwd = std::env::current_dir().unwrap_or_default();
    let terms = scan::search_terms(&opts.query);

    // A directory argument limits the picker. A file argument opens that
    // file.
    let (target, cwd) = match &opts.target {
        Some(path) if path.is_dir() => (None, path.canonicalize().unwrap_or_else(|_| path.clone())),
        Some(path) => (Some(path.clone()), cwd),
        None => (None, cwd),
    };

    if let Some(report) = opts.report {
        if target.is_some() {
            fail("session reports need a directory, not a transcript");
        }
        let (mut sessions, _) = find_sessions(&opts, &cwd);
        if opts.newest {
            sessions.truncate(1);
        }
        style::set(style::resolve(opts.color.as_deref()));
        print_report(report, &sessions);
        return;
    }

    // The turn picker continues the state and the query of the conversation
    // picker.
    let mut state = State {
        all_time: opts.since.is_none() && opts.until.is_none(),
        agent: opts.agent,
        all: opts.all,
        dialogue: opts.no_tools,
        ..State::default()
    };
    let mut query = opts.query.clone();

    let target = match target {
        Some(path) => path,
        None => {
            style::set(style::resolve(opts.color.as_deref().or(
                // Rows for fzf keep their colours; fzf reads them with --ansi.
                (!opts.list).then_some("always"),
            )));
            let (sessions, all) = find_sessions(&opts, &cwd);
            if opts.list {
                emit_rows(&session_rows(
                    &sessions,
                    all,
                    SessionLayout::List {
                        show_model: opts.show_model,
                    },
                ));
                return;
            }
            if sessions.is_empty() && opts.newest {
                eprintln!("agent-log: no matching conversations");
                std::process::exit(1);
            }
            if opts.newest {
                PathBuf::from(&sessions[0].path)
            } else {
                state.all = all;
                let rows = session_rows(&sessions, all, SessionLayout::Picker(&terms));
                // NUL separates records so fzf can show multiple lines.
                // Field 2 of each layout is the title for fuzzy search.
                let compact = "{1}\t{3}{6}";
                let details = "\t{3}\t\n {5}{6}";
                let (fields, alternate_fields) = if opts.show_model {
                    (details, compact)
                } else {
                    (compact, details)
                };
                // Keep the same time limits when fzf reloads the rows.
                let mut rows_command = format!("{} _sessions", shell_quote(&exe));
                if opts.target.is_some() {
                    rows_command.push(' ');
                    rows_command.push_str(&shell_quote(&cwd.to_string_lossy()));
                }
                if opts.include_empty {
                    rows_command.push_str(" --include-empty");
                }
                let mut label = String::from("Conversations");
                if let Some(start) = opts.since {
                    label.push_str(&format!("  ·  since {} UTC", scan::format_when(start)));
                    rows_command.push_str(&format!(" --since @{start}"));
                }
                if let Some(end) = opts.until {
                    label.push_str(&format!("  ·  until {} UTC", scan::format_when(end)));
                    rows_command.push_str(&format!(" --until @{end}"));
                }
                let commands = Commands {
                    rows: format!("{rows_command} --query {{q}}"),
                    preview: format!("{} _preview {{2}} --color=always", shell_quote(&exe)),
                    conversation: "{2}".into(),
                };
                let Some(picked) = run_fzf(
                    &exe,
                    &rows,
                    Picker::Sessions,
                    state,
                    &opts.query,
                    &commands,
                    &[
                        format!("--border-label= {label} "),
                        "--ghost=Search full transcripts".into(),
                        "--tabstop=1".into(),
                        "--nth=2".into(),
                        "--read0".into(),
                        "--accept-nth=1..4".into(),
                        format!(
                            "--bind=alt-r:transform({} _toggle reset)+clear-query+reload({})",
                            shell_quote(&exe),
                            commands.rows
                        ),
                        format!("--with-nth={fields}"),
                        format!("--bind=alt-m:change-with-nth({alternate_fields}|{fields})"),
                        format!(
                            "--bind=alt-f:transform({} _toggle agent)+reload({})",
                            shell_quote(&exe),
                            commands.rows
                        ),
                        format!(
                            "--bind=alt-s:transform({} _toggle all)+reload({})",
                            shell_quote(&exe),
                            commands.rows
                        ),
                    ],
                ) else {
                    return;
                };
                let path = picked.rows[0]
                    .split('\t')
                    .nth(1)
                    .unwrap_or_default()
                    .to_string();
                if path.is_empty() {
                    return;
                }
                let path = PathBuf::from(path);
                match picked.action.as_str() {
                    "id" => return print_id(&path),
                    "resume" => return print_resume(&path),
                    "all" => {
                        let render = output_style(opts.plain, opts.color.as_deref());
                        show(&render::full(&path, picked.state.dialogue), render, false);
                        return;
                    }
                    _ => {}
                }
                state = picked.state;
                // A fuzzy query matched the title, not the turns.
                query = if state.fuzzy {
                    String::new()
                } else {
                    picked.query
                };
                path
            }
        }
    };

    if !target.is_file() {
        fail(&format!("{} not found", target.display()));
    }

    if scan::agy_session(&target).is_some() {
        if opts.turn.is_some() {
            fail("no AgY transcript for this binary file");
        }
        return emit(&render::full(&target, opts.no_tools));
    }

    if let Some(n) = opts.turn {
        let rows = turn_rows(&target, opts.no_tools, &[]);
        let total = rows.len() as i64;
        let index = if n < 0 { total + n } else { n - 1 };
        if index < 0 || index >= total {
            fail(&format!("--turn {n} out of range (have {total} turns)"));
        }
        let render = output_style(opts.plain, opts.color.as_deref());
        let key = &rows[index as usize].1;
        show(
            &format!("{}{}", render::header(&target), render::turn(&target, key)),
            render,
            false,
        );
        return;
    }

    if opts.full || opts.newest {
        let render = output_style(opts.plain, opts.color.as_deref());
        show(&render::full(&target, opts.no_tools), render, render);
        return;
    }

    if opts.list {
        style::set(style::resolve(opts.color.as_deref()));
        let rows: Vec<String> = turn_rows(&target, opts.no_tools, &terms)
            .into_iter()
            .rev()
            .map(|(position, _, fields)| format!("{position}\t{fields}"))
            .collect();
        emit_rows(&rows);
        return;
    }

    style::set(style::resolve(opts.color.as_deref().or(Some("always"))));
    state.turns = true;
    let mut rows = turn_rows(&target, state.dialogue, &scan::search_terms(&query));
    if rows.is_empty() && !query.is_empty() {
        // The words of a conversation search can be in different turns.
        query.clear();
        rows = turn_rows(&target, state.dialogue, &[]);
    }
    if rows.is_empty() {
        eprintln!("agent-log: {} has no turns", target.display());
        std::process::exit(1);
    }
    let display: Vec<String> = rows
        .iter()
        .rev()
        .map(|(_, key, fields)| format!("{key}\t{fields}"))
        .collect();
    let path = shell_quote(&target.to_string_lossy());
    let commands = Commands {
        rows: format!("{} _turns {path} --query {{q}}", shell_quote(&exe)),
        preview: format!(
            "{} _preview {path} --turn {{1}} --color=always",
            shell_quote(&exe)
        ),
        conversation: path,
    };
    let Some(picked) = run_fzf(
        &exe,
        &display,
        Picker::Turns,
        state,
        &query,
        &commands,
        &[
            "--border-label= Turns ".into(),
            "--ghost=Search turns".into(),
            "--tabstop=2".into(),
            "--nth=-1".into(),
            "--multi".into(),
            // Hide the internal record key, not the searchable body.
            "--with-nth=2,3,4".into(),
            // Select a row above the cursor. This is the opposite of tab.
            "--bind=shift-tab:toggle+up".into(),
        ],
    ) else {
        return;
    };

    let render = output_style(opts.plain, opts.color.as_deref());
    match picked.action.as_str() {
        "id" => return print_id(&target),
        "resume" => return print_resume(&target),
        "all" => return show(&render::full(&target, picked.state.dialogue), render, false),
        _ => {}
    }
    let mut keys: Vec<usize> = picked
        .rows
        .iter()
        .filter_map(|line| line.split('\t').next()?.trim().parse().ok())
        .collect();
    keys.sort_unstable();
    keys.dedup();
    let mut body = render::header(&target);
    for (index, key) in keys.iter().enumerate() {
        if index > 0 {
            body.push_str(&format!("\n{}\n\n", style::rule()));
        }
        body.push_str(&render::turn(&target, &key.to_string()));
    }
    show(&body, render, false);
}
