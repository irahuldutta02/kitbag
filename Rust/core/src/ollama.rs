//! Ollama, which runs language models on this Mac.

use std::{
    collections::{HashMap, HashSet},
    process::{Command, Stdio},
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, Ordering::Relaxed},
    },
    thread,
    time::Duration,
};

use base64::{Engine, prelude::BASE64_STANDARD};
use serde_json::{Value, json};

use crate::{
    dictation::{CleanText, WritingRequest, clean_transcript, clean_writing, writing_instructions, writing_message},
    files::failed,
    http::{self, Call, CancelFlag, HttpError},
    png_palette::FileError,
    shell::{self, Listener, OutputListener, ProgramRun, first_program, home, say},
};

const HOME: &str = "http://127.0.0.1:11434";

#[uniffi::export]
pub fn ollama_path() -> Option<String> {
    first_program([
        "/opt/homebrew/bin/ollama",
        "/usr/local/bin/ollama",
        "/Applications/Ollama.app/Contents/Resources/ollama",
    ])
}

/// Whether a model has been downloaded. Ollama keeps a small file for every one it has.
#[uniffi::export]
pub fn ollama_has_model(tag: String) -> bool {
    let (name, version) = tag.split_once(':').unwrap_or((&tag, "latest"));
    let folder = home().join(".ollama/models/manifests/registry.ollama.ai");
    let folder = if name.contains('/') { folder } else { folder.join("library") };
    !name.is_empty() && folder.join(name).join(version).exists()
}

/// The server, which Kitbag starts when it isn't running yet.
#[derive(Default, uniffi::Object)]
pub struct OllamaServer {
    /// The one Kitbag started, and whether it has ended.
    own: Mutex<Option<(Arc<ProgramRun>, Arc<AtomicBool>)>>,
    /// Models Kitbag has had it load.
    loaded: Mutex<HashSet<String>>,
}

#[uniffi::export]
impl OllamaServer {
    #[uniffi::constructor]
    pub fn new() -> Arc<Self> {
        Arc::default()
    }

    /// Makes sure it is answering. Takes up to ten seconds when it has to be started.
    pub fn ensure(&self) -> bool {
        if is_up(HOME) {
            return true;
        }
        let Some(path) = ollama_path() else { return false };
        {
            let mut own = self.own.lock().unwrap();
            if !own.as_ref().is_some_and(|(_, ended)| !ended.load(Relaxed)) {
                let (run, ended) = (ProgramRun::new(), Arc::new(AtomicBool::new(false)));
                let mut command = Command::new(path);
                command.arg("serve").stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::null());
                let Ok(mut child) = run.start(&mut command) else { return false };
                let (watched, over) = (run.clone(), ended.clone());
                thread::spawn(move || {
                    let _ = watched.finish(&mut child);
                    over.store(true, Relaxed);
                });
                *own = Some((run, ended));
            }
        }
        (0..40).any(|_| {
            thread::sleep(Duration::from_millis(250));
            is_up(HOME)
        })
    }

    /// Frees the models. A server Kitbag started is shut down; one that was already running stays up,
    /// but what Kitbag loaded leaves its memory.
    pub fn stop(&self) {
        let loaded = std::mem::take(&mut *self.loaded.lock().unwrap());
        match self.own.lock().unwrap().take() {
            Some((run, ended)) if !ended.load(Relaxed) => run.stop(),
            _ if loaded.is_empty() => {}
            _ => drop(thread::spawn(move || loaded.iter().for_each(|tag| unload(HOME, tag)))),
        }
    }

    /// Cleans up a transcript.
    pub fn refine(&self, model: String, prompt: String, transcript: String, cancel: &CancelFlag) -> Result<CleanText, FileError> {
        self.loaded.lock().unwrap().insert(model.clone());
        refine(HOME, &model, &prompt, &transcript, cancel)
    }

    /// Writes something; the listener hears it as it comes in.
    pub fn write(&self, model: String, request: WritingRequest, cancel: &CancelFlag, listener: Listener) -> Result<String, FileError> {
        self.loaded.lock().unwrap().insert(model.clone());
        write(HOME, &model, request, cancel, &listener)
    }

    /// Downloads a model. The listener hears the latest line about how far it is.
    pub fn download(&self, model: String, listener: Arc<dyn OutputListener>) -> Result<(), FileError> {
        let path = self.ensure().then(ollama_path).flatten().ok_or_else(|| failed("Couldn't start Ollama."))?;
        let latest: Listener = Some(Arc::new(LatestLine(listener)));
        finished(shell::stream(&path, &["pull", &model], &HashMap::new(), Default::default(), None, &latest))
    }

    pub fn remove(&self, model: String) -> Result<(), FileError> {
        let path = self.ensure().then(ollama_path).flatten().ok_or_else(|| failed("Couldn't start Ollama."))?;
        finished(shell::stream(&path, &["rm", &model], &HashMap::new(), Default::default(), None, &None))
    }
}

/// A failed program's last line says why.
pub fn finished(result: Option<shell::CommandResult>) -> Result<(), FileError> {
    match result {
        Some(r) if r.ok() => Ok(()),
        r => {
            let output = r.map(|r| plain(&r.output)).unwrap_or_default();
            let last = output.split(['\r', '\n']).map(str::trim).rfind(|l| !l.is_empty());
            Err(failed(last.unwrap_or("It couldn't be run.")))
        }
    }
}

fn plain(text: &str) -> String {
    regex_lite::Regex::new("\u{1B}\\[[0-9;?]*[A-Za-z]").map_or(text.into(), |r| r.replace_all(text, "").into_owned())
}

struct LatestLine(Arc<dyn OutputListener>);

impl OutputListener for LatestLine {
    fn output(&self, text: String) {
        if let Some(line) = plain(&text).split(['\r', '\n']).map(str::trim).rfind(|l| !l.is_empty()) {
            self.0.output(line.into());
        }
    }
}

// Its web interface

fn is_up(server: &str) -> bool {
    let call = Call::get(format!("{server}/api/tags")).patience(1.5);
    http::read(call, &CancelFlag::default(), 50_000_000).is_ok_and(|(status, _)| status == 200)
}

/// Has it drop a model from memory right now.
fn unload(server: &str, model: &str) {
    let call = Call::post_json(format!("{server}/api/generate"), &json!({"model": model, "keep_alive": 0}));
    let _ = http::read(call.patience(5.0), &CancelFlag::default(), 1_000_000);
}

fn refine(server: &str, model: &str, prompt: &str, transcript: &str, cancel: &CancelFlag) -> Result<CleanText, FileError> {
    let body = json!({
        // Reasoning models would otherwise think at length before tidying a sentence.
        "model": model, "stream": false, "keep_alive": "30m", "think": false,
        "options": {"temperature": 0.2, "num_ctx": 4096},
        "messages": [
            {"role": "system", "content": prompt},
            {"role": "user", "content": format!("<transcript>{transcript}</transcript>")},
        ],
    });
    let call = Call::post_json(format!("{server}/api/chat"), &body).patience(90.0);
    let (status, answer) = http::read(call, cancel, 10_000_000)?;
    let answer: Value = serde_json::from_slice(&answer).unwrap_or_default();
    let Some(text) = answer["message"]["content"].as_str().filter(|_| status == 200) else {
        return Err(failed("Ollama didn't answer."));
    };
    let text = clean_transcript(text.into());
    if text.is_empty() {
        return Err(failed("Empty answer."));
    }
    let n = |key: &str| answer[key].as_i64().unwrap_or(0);
    Ok(CleanText { text, input_tokens: n("prompt_eval_count"), output_tokens: n("eval_count"), cost: 0.0 })
}

enum ChatError {
    /// Anything but "OK".
    Status,
    Http(HttpError),
}

impl From<HttpError> for ChatError {
    fn from(e: HttpError) -> Self {
        Self::Http(e)
    }
}

fn write(server: &str, model: &str, mut request: WritingRequest, cancel: &CancelFlag, listener: &Listener) -> Result<String, FileError> {
    let picture = request.screenshot.take().map(|p| BASE64_STANDARD.encode(p));
    let message = writing_message(&request);
    let chat = |picture: &Option<String>| -> Result<String, ChatError> {
        let mut user = json!({"role": "user", "content": message});
        if let Some(p) = picture {
            user["images"] = json!([p]);
        }
        let body = json!({
            "model": model, "stream": true, "keep_alive": "30m", "think": false,
            "options": {"temperature": 0.5, "num_ctx": 8192},
            "messages": [{"role": "system", "content": writing_instructions()}, user],
        });
        let (mut text, mut line) = (String::new(), Vec::new());
        let mut read = |line: &[u8]| {
            let piece: Value = serde_json::from_slice(line).unwrap_or_default();
            if let Some(piece) = piece["message"]["content"].as_str().filter(|p| !p.is_empty()) {
                text += piece;
                say(listener, piece);
            }
        };
        let call = Call::post_json(format!("{server}/api/chat"), &body).patience(120.0);
        http::fetch(call, cancel, None, |status, _| if status == 200 { Ok(()) } else { Err(ChatError::Status) }, |data| {
            for b in data {
                if *b == b'\n' { read(&line); line.clear() } else { line.push(*b) }
            }
            Ok(())
        })?;
        read(&line);
        Ok(text)
    };
    let answer = match chat(&picture) {
        // A model that only knows text: write without the picture.
        Err(ChatError::Status) if picture.is_some() => chat(&None),
        r => r,
    };
    match answer {
        Ok(text) if clean_writing(&text).is_empty() => Err(failed("Empty answer.")),
        Ok(text) => Ok(clean_writing(&text)),
        Err(ChatError::Status) => Err(failed("Ollama didn't answer.")),
        Err(ChatError::Http(e)) => Err(e.into()),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::http::tests::{reply, serve};

    #[derive(Default)]
    struct Heard(Mutex<Vec<String>>);
    impl OutputListener for Heard {
        fn output(&self, text: String) {
            self.0.lock().unwrap().push(text);
        }
    }

    #[test]
    fn refines_and_writes() {
        let server = serve(|head, body, s| {
            let ask: Value = serde_json::from_slice(body).unwrap_or_default();
            let user = &ask["messages"][1];
            match head.split(' ').nth(1).unwrap() {
                "/api/tags" => reply(s, "200 OK", "", b"{}"),
                _ if user["images"].is_array() && ask["model"] == "text-only" => reply(s, "400 Bad Request", "", b"no pictures"),
                _ if ask["model"] == "missing" => reply(s, "404 Not Found", "", b"{}"),
                _ if ask["stream"] == true => {
                    let seen = if user["images"].is_array() { "seen" } else { "unseen" };
                    let lines = format!("{{\"message\":{{\"content\":\"Grü\"}}}}\n{{\"message\":{{\"content\":\"ße {seen}\"}}}}\n{{\"done\":true}}");
                    reply(s, "200 OK", "", lines.as_bytes());
                }
                _ => {
                    let text = format!("\"{}\"", user["content"].as_str().unwrap().to_uppercase().replace("TRANSCRIPT", "transcript"));
                    let answer = json!({"message": {"content": text}, "prompt_eval_count": 7, "eval_count": 3});
                    reply(s, "200 OK", "", answer.to_string().as_bytes());
                }
            }
        });
        let cancel = CancelFlag::default();
        assert!(is_up(&server) && !is_up("http://127.0.0.1:9"));
        unload(&server, "m");
        let r = refine(&server, "m", "p", "hi there", &cancel).unwrap();
        assert_eq!(r, CleanText { text: "HI THERE".into(), input_tokens: 7, output_tokens: 3, cost: 0.0 });
        assert_eq!(refine(&server, "missing", "p", "hi", &cancel).unwrap_err().to_string(), "Ollama didn't answer.");

        let heard = Arc::new(Heard::default());
        let request = WritingRequest { instruction: "hi".into(), screenshot: Some(vec![1, 2, 3]), ..Default::default() };
        let listener: Listener = Some(heard.clone());
        assert_eq!(write(&server, "m", request.clone(), &cancel, &listener).unwrap(), "Grüße seen");
        assert_eq!(*heard.0.lock().unwrap(), ["Grü", "ße seen"]);
        assert_eq!(write(&server, "text-only", request.clone(), &cancel, &None).unwrap(), "Grüße unseen");
        assert_eq!(write(&server, "missing", request.clone(), &cancel, &None).unwrap_err().to_string(), "Ollama didn't answer.");
        cancel.cancel();
        assert!(write(&server, "m", request, &cancel, &None).is_err());
    }

    #[test]
    fn progress_lines_and_errors() {
        let heard = Arc::new(Heard::default());
        LatestLine(heard.clone()).output("\u{1B}[?25lpulling manifest\r\n\u{1B}[1Gpulling 12%  \r\n\u{1B}[K".into());
        LatestLine(heard.clone()).output("\u{1B}[K\n".into());
        assert_eq!(*heard.0.lock().unwrap(), ["pulling 12%"]);
        let r = |status, output: &str| finished(Some(shell::CommandResult { status, output: output.into() }));
        assert!(r(0, "").is_ok());
        assert_eq!(r(1, "a\nError: no such model\n\n").unwrap_err().to_string(), "Error: no such model");
        assert!(!ollama_has_model("".into()) && !ollama_has_model("no-such-model:x".into()));
    }
}
