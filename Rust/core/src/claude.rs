//! Claude Code, the command line tool: finding it, its status, and asking it one question at a time.

use std::{
    collections::HashMap,
    env, fs,
    fs::File,
    io::{BufRead, BufReader, Write},
    path::PathBuf,
    process::{ChildStdout, Command, Stdio},
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, Ordering::Relaxed},
        mpsc::{self, RecvTimeoutError},
    },
    thread,
    time::{Duration, Instant},
};

use base64::{Engine, prelude::BASE64_STANDARD};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

use crate::{
    dictation::{CleanText, WritingRequest, clean_transcript, clean_writing, writing_message},
    files::failed,
    http::CancelFlag,
    png_palette::FileError,
    shell::{CommandInput, Listener, ProgramRun, first_program, home, quiet_pipe, say},
};

const NO_ANSWER: &str = "Claude Code didn't answer.";

// Finding it

/// Folders searched for it: apps opened from the Finder start with a bare PATH.
fn folders() -> Vec<PathBuf> {
    let home = home();
    let inside = [".local/bin", "/opt/homebrew/bin", "/usr/local/bin", ".claude/local", ".npm-global/bin", ".bun/bin"];
    let nvm = home.join(".nvm/versions/node");
    let mut versions: Vec<PathBuf> = fs::read_dir(nvm).into_iter().flatten().flatten().map(|e| e.path()).collect();
    versions.sort_by(|a, b| b.cmp(a));
    inside.iter().map(|f| home.join(f)).chain(versions.into_iter().map(|v| v.join("bin"))).collect()
}

/// Where `claude` is, or nothing when it isn't installed.
#[uniffi::export]
pub fn claude_path() -> Option<String> {
    first_program(folders().into_iter().map(|f| f.join("claude")))
}

/// What to add to the environment it runs in.
#[uniffi::export]
pub fn claude_environment() -> HashMap<String, String> {
    let usual = env::var("PATH").unwrap_or_else(|_| "/usr/bin:/bin".into());
    let all: Vec<String> = folders().iter().map(|f| f.to_string_lossy().into()).chain([usual]).collect();
    HashMap::from([("PATH".into(), all.join(":"))])
}

/// "2.1.330 (Claude Code)" -> "v2.1.330".
#[uniffi::export]
pub fn claude_version(output: String) -> Option<String> {
    let number = regex_lite::Regex::new(r"\d+\.\d+(\.\d+)*").ok()?;
    Some(format!("v{}", number.find(&output)?.as_str()))
}

#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct ClaudeAccount {
    pub signed_in: bool,
    pub summary: String,
}

/// Reads what `claude auth status` says.
#[uniffi::export]
pub fn claude_account(output: String) -> ClaudeAccount {
    let status: Value = serde_json::from_str(&output).unwrap_or_default();
    if status["loggedIn"] != true {
        return ClaudeAccount { signed_in: false, summary: "Not signed in".into() };
    }
    let plan = status["subscriptionType"].as_str().or(status["planTier"].as_str()).filter(|p| !p.is_empty());
    let key = status["authMethod"].as_str().is_some_and(|m| m.to_lowercase().contains("api"));
    let summary = match plan {
        Some(plan) => format!("Signed in · Claude {} subscription", capitalized(plan)),
        None if key => "Signed in · API key".into(),
        None => "Signed in".into(),
    };
    ClaudeAccount { signed_in: true, summary }
}

fn capitalized(text: &str) -> String {
    let mut c = text.chars();
    c.next().map(|f| f.to_uppercase().chain(c.as_str().to_lowercase().chars()).collect()).unwrap_or_default()
}

// Its models

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize, uniffi::Record)]
pub struct ClaudeModel {
    pub id: String,
    pub name: String,
    /// Effort levels it accepts, lowest first. Empty when it has none.
    pub efforts: Vec<String>,
}

/// The saved list, or the one shown until Claude Code has answered for the first time.
#[uniffi::export]
pub fn saved_claude_models(saved: Option<Vec<u8>>) -> Vec<ClaudeModel> {
    saved.and_then(|s| serde_json::from_slice(&s).ok()).unwrap_or_else(|| {
        let model = |id: &str, name: &str| ClaudeModel {
            id: id.into(),
            name: name.into(),
            efforts: ["low", "medium", "high", "xhigh", "max"].map(Into::into).to_vec(),
        };
        vec![
            model("claude-opus-5-6", "Opus 5.6"),
            model("claude-sonnet-5-6", "Sonnet 5.6"),
            model("claude-haiku-5-5", "Haiku 5.5"),
        ]
    })
}

#[uniffi::export]
pub fn encode_claude_models(models: Vec<ClaudeModel>) -> Vec<u8> {
    serde_json::to_vec(&models).unwrap_or_default()
}

/// The listed model for a saved ID. Claude Code may add a date to it ("claude-haiku-4-5-20251001").
#[uniffi::export]
pub fn find_claude_model(models: &[ClaudeModel], id: &str) -> Option<ClaudeModel> {
    let dated = format!("{id}-20");
    models.iter().find(|m| m.id == id).or_else(|| models.iter().find(|m| m.id.starts_with(&dated))).cloned()
}

/// The saved effort, or "" (the model's own default) when this model doesn't have it.
#[uniffi::export]
pub fn claude_effort(models: &[ClaudeModel], id: &str, saved: String) -> String {
    match find_claude_model(models, id) {
        Some(m) if !m.efforts.contains(&saved) => String::new(),
        _ => saved,
    }
}

/// The models in its answer to `initialize`. The same model can be listed twice, once as the default;
/// the first with a name of its own is kept.
fn read_models(line: &str) -> Option<Vec<ClaudeModel>> {
    let answer: Value = serde_json::from_str(line).ok().filter(|a: &Value| a["type"] == "control_response")?;
    let mut found: Vec<ClaudeModel> = vec![];
    for m in answer["response"]["response"]["models"].as_array()? {
        let (Some(value), Some(name)) = (m["value"].as_str(), m["displayName"].as_str()) else { continue };
        let id = m["resolvedModel"].as_str().unwrap_or(value);
        if value != "default" && !found.iter().any(|f| f.id == id) {
            let efforts = m["supportedEffortLevels"].as_array().into_iter().flatten();
            let efforts = efforts.filter_map(|e| e.as_str().map(Into::into)).collect();
            found.push(ClaudeModel { id: id.into(), name: name.into(), efforts });
        }
    }
    Some(found).filter(|f| !f.is_empty())
}

/// Asks Claude Code which models it has. Nothing is sent to a model.
#[uniffi::export]
pub fn fetch_claude_models(cli: String) -> Option<Vec<ClaudeModel>> {
    let ask = json!({"type": "control_request", "request_id": "models", "request": {"subtype": "initialize"}});
    let mut command = Command::new(cli);
    command.args(["-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose"]);
    command.args(["--strict-mcp-config", "--setting-sources", "", "--no-session-persistence"]);
    command.envs(claude_environment()).current_dir(env::temp_dir());
    let input = CommandInput::Text { text: format!("{ask}\n") };
    let answer = ProgramRun::new().execute(&mut command, input, Some(10.0), None, true).ok()?;
    answer.output.lines().find_map(read_models)
}

// Asking

/// How to start it.
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct ClaudeLaunch {
    pub cli: String,
    pub model: String,
    pub effort: String,
    pub prompt: String,
}

impl ClaudeLaunch {
    fn command(&self) -> Command {
        let mut c = Command::new(&self.cli);
        if !self.effort.is_empty() {
            c.args(["--effort", &self.effort]);
        }
        c.args(["-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose"]);
        c.args(["--include-partial-messages", "--model", &self.model]);
        // No tools of any kind: what is on screen must never be able to make something happen.
        c.args(["--tools", "", "--strict-mcp-config", "--disable-slash-commands", "--setting-sources", ""]);
        c.args(["--no-session-persistence", "--system-prompt", &self.prompt]);
        c.envs(claude_environment()).current_dir(env::temp_dir()); // no project files or CLAUDE.md
        c.stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::null());
        c
    }
}

/// One question. The program is started first and asked later: it needs a second or so to get going,
/// which can pass while the person is still talking or typing.
struct Session {
    launch: ClaudeLaunch,
    run: Arc<ProgramRun>,
    ended: Arc<AtomicBool>,
    pipes: Option<(File, ChildStdout)>,
}

impl Session {
    fn start(launch: ClaudeLaunch) -> Option<Self> {
        let run = ProgramRun::new();
        let mut child = run.start(&mut launch.command()).ok()?;
        let pipes = child.stdin.take().map(|s| quiet_pipe(s.into())).zip(child.stdout.take());
        let ended = Arc::new(AtomicBool::new(false));
        let (watched, over) = (run.clone(), ended.clone());
        thread::spawn(move || {
            let _ = watched.finish(&mut child);
            over.store(true, Relaxed);
        });
        Some(Self { launch, run, ended, pipes })
    }

    /// Asks, and returns the final line, which holds the answer and what it cost. Nothing when Claude
    /// Code ended without one.
    fn ask(mut self, content: Value, patience: Duration, cancel: &CancelFlag, listener: &Listener) -> Option<Value> {
        let (mut input, output) = self.pipes.take()?;
        let message = json!({"type": "user", "message": {"role": "user", "content": content}});
        // A screenshot is bigger than the pipe's buffer, so it is written on a thread of its own.
        thread::spawn(move || writeln!(input, "{message}"));
        let (send, lines) = mpsc::channel();
        thread::spawn(move || BufReader::new(output).lines().map_while(Result::ok).try_for_each(|l| send.send(l)));
        let start = Instant::now();
        while !cancel.is_cancelled() && start.elapsed() < patience {
            match lines.recv_timeout(Duration::from_millis(50)) {
                Ok(line) => match read_event(&line) {
                    Some(Event::Delta(text)) => say(listener, text),
                    Some(Event::Result(v)) => return Some(v), // without waiting for it to close down
                    None => {}
                },
                Err(RecvTimeoutError::Timeout) => {}
                Err(RecvTimeoutError::Disconnected) => break,
            }
        }
        None
    }
}

impl Drop for Session {
    fn drop(&mut self) {
        self.run.stop();
    }
}

#[derive(Debug, PartialEq)]
enum Event {
    Delta(String),
    Result(Value),
}

/// Reads one line of `--output-format stream-json`; most are of no interest.
fn read_event(line: &str) -> Option<Event> {
    let line: Value = serde_json::from_str(line).ok()?;
    let delta = &line["event"]["delta"];
    match line["type"].as_str()? {
        "result" => Some(Event::Result(line)),
        "stream_event" if delta["type"] == "text_delta" => Some(Event::Delta(delta["text"].as_str()?.into())),
        _ => None,
    }
}

/// The answer plus token counts and cost.
fn read_result(line: &Value) -> Result<CleanText, FileError> {
    let text = line["result"].as_str().unwrap_or_default();
    if line["is_error"] == true || !line["result"].is_string() {
        return Err(failed(if text.is_empty() { NO_ANSWER } else { text }));
    }
    let n = |key: &str| line["usage"][key].as_i64().unwrap_or(0);
    Ok(CleanText {
        text: text.into(),
        // Everything sent to the model counts as input, cached or not.
        input_tokens: n("input_tokens") + n("cache_creation_input_tokens") + n("cache_read_input_tokens"),
        output_tokens: n("output_tokens"),
        cost: line["total_cost_usd"].as_f64().unwrap_or(0.0),
    })
}

/// Keeps one Claude Code started and waiting while a question is on its way.
#[derive(Default, uniffi::Object)]
pub struct ClaudeStarter {
    waiting: Mutex<Option<Session>>,
}

#[uniffi::export]
impl ClaudeStarter {
    #[uniffi::constructor]
    pub fn new() -> Arc<Self> {
        Arc::default()
    }

    pub fn prepare(&self, launch: ClaudeLaunch) {
        let mut waiting = self.waiting.lock().unwrap();
        if !waiting.as_ref().is_some_and(|w| w.launch == launch && !w.ended.load(Relaxed)) {
            *waiting = None; // stops the other one first
            *waiting = Session::start(launch);
        }
    }

    /// Stops the one that is waiting. One that was asked something goes on.
    pub fn release(&self) {
        *self.waiting.lock().unwrap() = None;
    }

    /// Cleans up a transcript.
    pub fn refine(&self, launch: ClaudeLaunch, transcript: String, cancel: &CancelFlag) -> Result<CleanText, FileError> {
        let content = json!([{"type": "text", "text": format!("<transcript>{transcript}</transcript>")}]);
        let mut answer = self.ask(launch, content, 45, cancel, &None)?;
        answer.text = clean_transcript(answer.text);
        if answer.text.is_empty() { Err(failed(NO_ANSWER)) } else { Ok(answer) }
    }

    /// Writes something; the listener hears it as it comes in.
    pub fn write(
        &self, launch: ClaudeLaunch, request: WritingRequest, cancel: &CancelFlag, listener: Listener,
    ) -> Result<String, FileError> {
        let mut content = vec![json!({"type": "text", "text": writing_message(&request)})];
        if let Some(picture) = request.screenshot {
            let data = BASE64_STANDARD.encode(picture);
            let source = json!({"type": "base64", "media_type": "image/jpeg", "data": data});
            content.insert(0, json!({"type": "image", "source": source}));
        }
        let text = clean_writing(&self.ask(launch, content.into(), 90, cancel, &listener)?.text);
        if text.is_empty() { Err(failed("Empty answer.")) } else { Ok(text) }
    }
}

impl ClaudeStarter {
    fn ask(&self, launch: ClaudeLaunch, content: Value, patience: u64, cancel: &CancelFlag, l: &Listener) -> Result<CleanText, FileError> {
        self.prepare(launch);
        let session = self.waiting.lock().unwrap().take().ok_or_else(|| failed("Couldn't start Claude Code."))?;
        read_result(&session.ask(content, Duration::from_secs(patience), cancel, l).ok_or_else(|| failed(NO_ANSWER))?)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::shell::OutputListener;
    use std::os::unix::fs::PermissionsExt;

    #[test]
    fn reads_status_and_models() {
        assert_eq!(claude_version("2.1.330 (Claude Code)".into()).as_deref(), Some("v2.1.330"));
        assert_eq!(claude_version("no digits".into()), None);
        let pro = claude_account(r#"{"loggedIn":true,"authMethod":"claude.ai","subscriptionType":"pro","planTier":"pro"}"#.into());
        assert_eq!((pro.signed_in, pro.summary.as_str()), (true, "Signed in · Claude Pro subscription"));
        assert_eq!(claude_account(r#"{"loggedIn":true,"authMethod":"api_key"}"#.into()).summary, "Signed in · API key");
        assert!(!claude_account(r#"{"loggedIn":false}"#.into()).signed_in && !claude_account("garbage".into()).signed_in);

        let models = read_models(r#"{"type":"control_response","response":{"subtype":"success","response":{"models":[{"value":"default","resolvedModel":"claude-a-2","displayName":"Default"},{"value":"a","resolvedModel":"claude-a-2","displayName":"A 2","supportedEffortLevels":["low","high"]},{"value":"claude-a-2","displayName":"A 2 again"},{"value":"claude-b-1-20250101","displayName":"B 1"}]}}}"#).unwrap();
        assert_eq!(models.iter().map(|m| &*m.name).collect::<Vec<_>>(), ["A 2", "B 1"]);
        assert_eq!(find_claude_model(&models, "claude-b-1").unwrap().name, "B 1");
        assert_eq!(find_claude_model(&models, "claude-b"), None);
        let effort = |id: &str, e: &str| claude_effort(&models, id, e.into());
        assert_eq!((effort("claude-a-2", "high"), effort("claude-a-2", "max")), ("high".into(), "".into()));
        assert_eq!((effort("claude-b-1", "low"), effort("unknown", "low")), ("".into(), "low".into()));
        assert_eq!(read_models(r#"{"type":"system"}"#), None);
        assert_eq!(saved_claude_models(Some(encode_claude_models(models.clone()))), models);
        assert_eq!((saved_claude_models(None).len(), saved_claude_models(Some(vec![1])).len()), (3, 3));
    }

    #[test]
    fn reads_results() {
        let read = |s: &str| read_result(&serde_json::from_str(s).unwrap());
        let a = read(r#"{"type":"result","is_error":false,"result":"Hi","usage":{"input_tokens":2,"cache_read_input_tokens":3,"output_tokens":4},"total_cost_usd":0.5}"#).unwrap();
        assert_eq!(a, CleanText { text: "Hi".into(), input_tokens: 5, output_tokens: 4, cost: 0.5 });
        assert_eq!(read(r#"{"is_error":true,"result":"Not logged in"}"#).unwrap_err().to_string(), "Not logged in");
        assert_eq!(read(r#"{"is_error":true}"#).unwrap_err().to_string(), NO_ANSWER);
        assert_eq!((read_event(r#"{"type":"system"}"#), read_event("not json")), (None, None));
    }

    #[derive(Default)]
    struct Heard(Mutex<String>);
    impl OutputListener for Heard {
        fn output(&self, text: String) {
            self.0.lock().unwrap().push_str(&text);
        }
    }

    /// A stand-in for `claude` that answers with what it was asked.
    fn fake(dir: &tempfile::TempDir, answer: &str) -> ClaudeLaunch {
        let cli = dir.path().join("claude");
        fs::write(&cli, format!("#!/bin/bash\necho $$ > '{}'\nread -r line\n{answer}\n", dir.path().join("pid").display())).unwrap();
        fs::set_permissions(&cli, fs::Permissions::from_mode(0o755)).unwrap();
        ClaudeLaunch { cli: cli.to_string_lossy().into(), model: "m".into(), effort: "".into(), prompt: "p".into() }
    }

    fn gone(dir: &tempfile::TempDir) {
        let pid: i32 = fs::read_to_string(dir.path().join("pid")).unwrap().trim().parse().unwrap();
        let start = Instant::now();
        while unsafe { libc::kill(pid, 0) } == 0 {
            assert!(start.elapsed() < Duration::from_secs(5), "still running");
            thread::sleep(Duration::from_millis(10));
        }
    }

    #[test]
    fn asks_and_streams() {
        let dir = tempfile::tempdir().unwrap();
        let launch = fake(&dir, r#"
            echo '{"type":"stream_event","event":{"delta":{"type":"text_delta","text":"He"}}}'
            echo '{"type":"stream_event","event":{"delta":{"type":"text_delta","text":"llo"}}}'
            echo '{"type":"result","result":"\"Hello\" '${#line}'"}'
            sleep 60"#);
        let (starter, heard) = (ClaudeStarter::new(), Arc::new(Heard::default()));
        starter.prepare(launch.clone());
        let request = WritingRequest { instruction: "hi".into(), screenshot: Some(vec![7; 300_000]), ..Default::default() };
        let text = starter.write(launch.clone(), request, &CancelFlag::new(), Some(heard.clone())).unwrap();
        assert!(text.starts_with("\"Hello\" 4001"), "{text}"); // the whole picture arrived
        assert_eq!(*heard.0.lock().unwrap(), "Hello");
        gone(&dir); // though it meant to go on
        assert!(starter.refine(launch, "hi".into(), &CancelFlag::new()).unwrap().text.starts_with("\"Hello\""));
    }

    #[test]
    fn ends_early() {
        let dir = tempfile::tempdir().unwrap();
        let starter = ClaudeStarter::new();
        let refine = |l: ClaudeLaunch, c: &CancelFlag| starter.refine(l, "x".into(), c).unwrap_err().to_string();
        assert_eq!(refine(fake(&dir, "exit 1"), &CancelFlag::new()), NO_ANSWER);
        let cancel = CancelFlag::new();
        let later = cancel.clone();
        thread::spawn(move || { thread::sleep(Duration::from_millis(300)); later.cancel() });
        let start = Instant::now();
        assert_eq!(refine(fake(&dir, "sleep 60"), &cancel), NO_ANSWER);
        assert!(start.elapsed() < Duration::from_secs(3));
        gone(&dir);
        starter.prepare(fake(&dir, "sleep 60"));
        thread::sleep(Duration::from_millis(300));
        starter.release();
        gone(&dir);
        let missing = ClaudeLaunch { cli: "/nope".into(), ..fake(&dir, "") };
        assert_eq!(refine(missing, &CancelFlag::new()), "Couldn't start Claude Code.");
    }
}
