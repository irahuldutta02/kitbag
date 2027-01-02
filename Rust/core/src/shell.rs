//! Running other programs.

use std::{
    collections::HashMap,
    env,
    fs::File,
    io::{self, Read, Write},
    os::{
        fd::{AsRawFd, OwnedFd},
        unix::{fs::PermissionsExt, process::CommandExt, process::ExitStatusExt},
    },
    path::{Path, PathBuf},
    process::{Child, Command, ExitStatus, Stdio},
    sync::{Arc, Mutex, mpsc},
    thread,
    time::Duration,
};

use crate::{files::write_whole, processes::descendants};

/// Hears what a program writes, as it writes it.
#[uniffi::export(with_foreign)]
pub trait OutputListener: Send + Sync {
    fn output(&self, text: String);
}

pub type Listener = Option<Arc<dyn OutputListener>>;

pub fn say(listener: &Listener, text: impl Into<String>) {
    if let Some(l) = listener {
        l.output(text.into());
    }
}

#[derive(Clone, Debug, uniffi::Record)]
pub struct CommandResult {
    pub status: i32,
    /// Everything written to the output and the error output, in order.
    pub output: String,
}

impl CommandResult {
    pub fn ok(&self) -> bool {
        self.status == 0
    }
}

#[derive(Clone, Default, uniffi::Enum)]
pub enum CommandInput {
    #[default]
    Nothing,
    Text { text: String },
    /// Answers once the program has written `prompt` (in any case).
    OnPrompt { prompt: String, reply: String },
}

/// One run of a program, which another thread can stop.
#[derive(Default, uniffi::Object)]
pub struct ProgramRun {
    state: Mutex<State>,
}

#[derive(Default)]
struct State {
    /// Only while the program runs, so a reused process ID is never signalled.
    pid: Option<i32>,
    stopped: bool,
}

#[uniffi::export]
impl ProgramRun {
    #[uniffi::constructor]
    pub fn new() -> Arc<Self> {
        Arc::default()
    }

    /// Asks the program to quit. If it hasn't started yet it is asked as soon as it has.
    pub fn stop(&self) {
        self.signal(libc::SIGTERM);
    }

    /// Waits for the program to finish. `None` if it couldn't be started. `env` adds to Kitbag's
    /// own environment; after `timeout` seconds the program is asked to quit.
    pub fn run(
        self: Arc<Self>,
        path: String,
        args: Vec<String>,
        env: HashMap<String, String>,
        input: CommandInput,
        timeout: Option<f64>,
        listener: Listener,
    ) -> Option<CommandResult> {
        self.execute(Command::new(path).args(args).envs(env), input, timeout, listener, true).ok()
    }

    /// Runs what you typed the way your own shell does, in your home folder. Nothing is kept of the
    /// output; `None` if it couldn't be started.
    pub fn run_typed(self: Arc<Self>, command: String, listener: Arc<dyn OutputListener>) -> Option<i32> {
        // Apps start with a bare PATH, so the usual tool folders are added.
        let extra = "/Applications/Docker.app/Contents/Resources/bin:/opt/homebrew/bin:/usr/local/bin";
        let path = env::var("PATH").unwrap_or_else(|_| "/usr/bin:/bin".into());
        let mut shell = Command::new("/bin/zsh");
        shell.args(["-lc", &command]).env("PATH", format!("{extra}:{path}")).current_dir(home());
        self.execute(&mut shell, CommandInput::Nothing, None, Some(listener), false).ok().map(|r| r.status)
    }

    /// Asks it and everything it started to quit, also what has moved to a process group of its own.
    pub fn stop_all(&self) {
        let pid = self.state.lock().unwrap().pid;
        for child in pid.map(|p| descendants(p, 256)).unwrap_or_default().into_iter().rev() {
            // SAFETY: only sends a signal.
            unsafe { libc::kill(child, libc::SIGTERM) };
        }
        self.stop();
    }
}

impl ProgramRun {
    fn signal(&self, signal: i32) {
        let mut state = self.state.lock().unwrap();
        state.stopped = true;
        if let Some(pid) = state.pid {
            // SAFETY: the process hasn't been collected yet, so the ID is still its own.
            unsafe { libc::kill(pid, signal) };
        }
    }

    /// Ends it at once, without letting it finish anything.
    pub fn kill(&self) {
        self.signal(libc::SIGKILL);
    }

    pub fn is_stopped(&self) -> bool {
        self.state.lock().unwrap().stopped
    }

    /// Starts the program, in a process group of its own. Follow with `finish`.
    pub fn start(&self, command: &mut Command) -> io::Result<Child> {
        let child = command.process_group(0).spawn()?;
        let stopped = {
            let mut state = self.state.lock().unwrap();
            state.pid = Some(child.id() as i32);
            state.stopped
        };
        if stopped {
            self.stop();
        }
        Ok(child)
    }

    /// Waits for it to end.
    pub fn finish(&self, child: &mut Child) -> io::Result<ExitStatus> {
        wait_without_collecting(child.id() as i32);
        self.state.lock().unwrap().pid = None;
        child.wait()
    }

    pub fn execute(
        self: Arc<Self>,
        command: &mut Command,
        input: CommandInput,
        timeout: Option<f64>,
        listener: Listener,
        keep: bool,
    ) -> io::Result<CommandResult> {
        let (reader, writer) = io::pipe()?;
        let errors = writer.try_clone()?;
        let stdin = if matches!(input, CommandInput::Nothing) { Stdio::null() } else { Stdio::piped() };
        let child = self.start(command.stdin(stdin).stdout(writer).stderr(errors));
        // The command holds its own copies of the pipe, which must be closed to see its end.
        command.stdout(Stdio::null()).stderr(Stdio::null());
        let mut child = child?;

        let mut stdin = child.stdin.take().map(|s| quiet_pipe(s.into()));
        let prompt = match input {
            CommandInput::Nothing => None,
            CommandInput::Text { text } => {
                let stdin = stdin.take();
                // On its own thread: a long text would wait for the program to read it.
                thread::spawn(move || stdin.map(|mut s| s.write_all(text.as_bytes())));
                None
            }
            CommandInput::OnPrompt { prompt, reply } => Some((prompt.to_lowercase(), reply)),
        };

        let output = Arc::new(Mutex::new(Vec::new()));
        let (done, drained) = mpsc::channel::<()>();
        let collected = output.clone();
        thread::spawn(move || {
            collect(reader, &collected, stdin.zip(prompt), &listener, keep);
            drop(done);
        });
        let (finished, running) = mpsc::channel::<()>();
        if let Some(seconds) = timeout.and_then(|t| Duration::try_from_secs_f64(t).ok()) {
            let run = self.clone();
            thread::spawn(move || {
                if running.recv_timeout(seconds) == Err(mpsc::RecvTimeoutError::Timeout) {
                    run.stop();
                }
            });
        }

        let status = self.finish(&mut child)?;
        drop(finished);
        // The rest of the output. A program it left running may hold the pipe open: don't hang on that.
        let _ = drained.recv_timeout(Duration::from_secs(2));
        let output = String::from_utf8_lossy(&output.lock().unwrap()).into_owned();
        Ok(CommandResult { status: status.code().or(status.signal()).unwrap_or(-1), output })
    }
}

/// Waits until the process has ended, leaving its ID taken.
fn wait_without_collecting(pid: i32) {
    loop {
        // SAFETY: a zeroed siginfo_t is a valid place for the answer.
        let mut info: libc::siginfo_t = unsafe { std::mem::zeroed() };
        let r = unsafe { libc::waitid(libc::P_PID, pid as libc::id_t, &mut info, libc::WEXITED | libc::WNOWAIT) };
        if r == 0 || io::Error::last_os_error().kind() != io::ErrorKind::Interrupted {
            return;
        }
    }
}

/// Writing to a program that has already quit must be an error, not the end of Kitbag.
pub fn quiet_pipe(fd: OwnedFd) -> File {
    // SAFETY: the descriptor is open and ours.
    unsafe { libc::fcntl(fd.as_raw_fd(), libc::F_SETNOSIGPIPE, 1) };
    fd.into()
}

fn collect(mut from: impl Read, all: &Mutex<Vec<u8>>, mut ask: Option<(File, (String, String))>, listener: &Listener, keep: bool) {
    let mut buffer = [0; 16 * 1024];
    let mut text = Utf8Stream::default();
    loop {
        let n = match from.read(&mut buffer) {
            Ok(0) => return,
            Ok(n) => n,
            Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
            Err(_) => return,
        };
        if keep {
            let mut all = all.lock().unwrap();
            all.extend(&buffer[..n]);
            if ask.as_ref().is_some_and(|(_, (p, _))| String::from_utf8_lossy(&all).to_lowercase().contains(p))
                && let Some((mut stdin, (_, reply))) = ask.take()
            {
                let _ = stdin.write_all(reply.as_bytes());
            }
        }
        if listener.is_some() {
            let new = text.push(&buffer[..n]);
            if !new.is_empty() {
                say(listener, new);
            }
        }
    }
}

/// Turns pieces of output into text without breaking a character that is split between two.
#[derive(Default)]
pub struct Utf8Stream {
    rest: Vec<u8>,
}

impl Utf8Stream {
    pub fn push(&mut self, bytes: &[u8]) -> String {
        self.rest.extend(bytes);
        let whole = match std::str::from_utf8(&self.rest) {
            Err(e) if e.error_len().is_none() => {
                // Only the last character may still be on its way.
                e.valid_up_to()
            }
            _ => {
                // Look past damaged bytes for an unfinished end.
                let tail = self.rest.len().saturating_sub(3)..self.rest.len();
                let unfinished = tail.rev().find(|&i| self.rest[i] >= 0xC0).filter(|&i| {
                    std::str::from_utf8(&self.rest[i..]).is_err_and(|e| e.error_len().is_none())
                });
                unfinished.unwrap_or(self.rest.len())
            }
        };
        let tail = self.rest.split_off(whole);
        String::from_utf8_lossy(&std::mem::replace(&mut self.rest, tail)).into_owned()
    }
}

/// Runs a program from Rust, without extras.
pub fn run(path: &str, args: &[&str], env: &HashMap<String, String>, timeout: f64) -> Option<CommandResult> {
    stream(path, args, env, CommandInput::Nothing, Some(timeout), &None)
}

/// Runs a program from Rust, passing on what it writes.
pub fn stream(
    path: &str,
    args: &[&str],
    env: &HashMap<String, String>,
    input: CommandInput,
    timeout: Option<f64>,
    listener: &Listener,
) -> Option<CommandResult> {
    ProgramRun::new().execute(Command::new(path).args(args).envs(env), input, timeout, listener.clone(), true).ok()
}

pub fn home() -> PathBuf {
    env::home_dir().unwrap_or_else(|| "/".into())
}

pub fn is_program(path: impl AsRef<Path>) -> bool {
    path.as_ref().metadata().is_ok_and(|m| m.is_file() && m.permissions().mode() & 0o111 != 0)
}

/// The first of these that is a program.
pub fn first_program<P: AsRef<Path>>(paths: impl IntoIterator<Item = P>) -> Option<String> {
    paths.into_iter().find(|p| is_program(p)).map(|p| p.as_ref().to_string_lossy().into())
}

/// The last line that says what went wrong.
#[uniffi::export]
pub fn error_line(output: String) -> Option<String> {
    let lines: Vec<&str> = output.lines().map(str::trim).filter(|l| !l.is_empty()).collect();
    let says = |l: &&&str| ["error", "failed"].iter().any(|w| l.to_lowercase().contains(w));
    lines.iter().find(says).or(lines.last()).map(|l| l.to_string())
}

// Homebrew

#[uniffi::export]
pub fn brew_path() -> Option<String> {
    first_program(["/opt/homebrew/bin/brew", "/usr/local/bin/brew"])
}

#[derive(Debug, PartialEq, uniffi::Enum)]
pub enum BrewOutcome {
    Done,
    NoBrew,
    /// macOS blocks changes inside an installed app unless the calling app has "App Management".
    Blocked,
    Failed { message: String },
}

/// `brew install --cask` or `brew uninstall --cask`.
#[uniffi::export]
pub fn brew_cask(install: bool, cask: String, listener: Listener) -> BrewOutcome {
    let Some(brew) = brew_path() else { return BrewOutcome::NoBrew };
    let action = if install { "install" } else { "uninstall" };
    let mut env = HashMap::from([("NONINTERACTIVE".to_string(), "1".to_string())]);
    // `sudo -A` runs this to ask for the password in a normal macOS dialog.
    let ask = env::temp_dir().join("kitbag-askpass.sh");
    if write_whole(&ask, ASK_PASSWORD.as_bytes(), Some(0o700)).is_ok() {
        env.insert("SUDO_ASKPASS".into(), ask.to_string_lossy().into());
    }
    say(&listener, format!("$ brew {action} --cask {cask}\n"));
    match stream(&brew, &[action, "--cask", &cask], &env, CommandInput::Nothing, None, &listener) {
        Some(r) if r.ok() => BrewOutcome::Done,
        Some(r) => brew_failure(&r.output),
        None => BrewOutcome::Failed { message: "Couldn't run brew.".into() },
    }
}

fn brew_failure(output: &str) -> BrewOutcome {
    if output.contains("Operation not permitted") {
        return BrewOutcome::Blocked;
    }
    let mut lines = output.lines().filter(|l| !l.is_empty());
    // brew ends with cleanup lines ("==> Purging…"); the real reason is the Error: line.
    let reason = lines.clone().find(|l| l.starts_with("Error:")).or_else(|| lines.rfind(|l| !l.starts_with("==>")));
    BrewOutcome::Failed { message: reason.unwrap_or("brew failed").into() }
}

const ASK_PASSWORD: &str = r#"#!/bin/sh
/usr/bin/osascript -e 'display dialog "Kitbag needs your password to finish installing." default answer "" with hidden answer with title "Kitbag" buttons {"Cancel", "OK"} default button "OK"' -e 'text returned of result'
"#;

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::Instant;

    #[derive(Default)]
    struct Heard(Mutex<Vec<String>>);
    impl OutputListener for Heard {
        fn output(&self, text: String) {
            self.0.lock().unwrap().push(text);
        }
    }

    fn sh(script: &str, input: CommandInput, timeout: Option<f64>, listener: &Listener) -> CommandResult {
        let env = HashMap::from([("EXTRA".into(), "yes".into())]);
        stream("/bin/sh", &["-c", script], &env, input, timeout, listener).unwrap()
    }

    #[test]
    fn collects_output_status_and_environment() {
        let heard = Arc::new(Heard::default());
        let listener: Listener = Some(heard.clone());
        let r = sh("echo out; echo $EXTRA >&2; printf '\\303'; sleep 0.1; printf '\\251'; exit 3", CommandInput::Nothing, None, &listener);
        assert_eq!((r.status, r.output.as_str()), (3, "out\nyes\né"));
        assert_eq!(heard.0.lock().unwrap().concat(), r.output);
        assert!(ProgramRun::new().run("/nope".into(), vec![], HashMap::new(), CommandInput::Nothing, None, None).is_none());
        // More than a pipe holds.
        assert_eq!(sh("yes | head -c 300000", CommandInput::Nothing, None, &None).output.len(), 300_000);
    }

    #[test]
    fn gives_input() {
        let text = "x".repeat(200_000);
        assert_eq!(sh("cat", CommandInput::Text { text: text.clone() }, None, &None).output, text);
        // One that quits without reading it.
        assert_eq!(sh("exit 0", CommandInput::Text { text }, None, &None).status, 0);
        let input = CommandInput::OnPrompt { prompt: "press enter".into(), reply: "ok\n".into() };
        assert_eq!(sh("echo Press Enter; read a; echo got $a", input, Some(5.0), &None).output, "Press Enter\ngot ok\n");
    }

    #[test]
    fn stops_programs() {
        let start = Instant::now();
        assert_ne!(sh("sleep 20", CommandInput::Nothing, Some(0.2), &None).status, 0);
        let run = ProgramRun::new();
        run.stop(); // before it starts
        let r = run.run("/bin/sleep".into(), vec!["20".into()], HashMap::new(), CommandInput::Nothing, None, None);
        assert_ne!(r.unwrap().status, 0);
        // One that leaves another program holding its output.
        assert_eq!(sh("sleep 20 & echo hi", CommandInput::Nothing, None, &None).output, "hi\n");
        assert!(start.elapsed() < Duration::from_secs(8));
    }

    #[test]
    fn runs_and_stops_typed_commands() {
        let heard = Arc::new(Heard::default());
        assert_eq!(ProgramRun::new().run_typed("pwd; exit 4".into(), heard.clone()), Some(4));
        assert!(heard.0.lock().unwrap().concat().contains(&*home().to_string_lossy()));
        let run = ProgramRun::new();
        let other = run.clone();
        let pids = Arc::new(Heard::default());
        let hear = pids.clone();
        let ended = thread::spawn(move || other.run_typed("perl -e 'setpgrp; print \"$$\\n\"; $|=1; print q(); sleep 30' ; true".into(), hear));
        let start = Instant::now();
        while pids.0.lock().unwrap().is_empty() && start.elapsed() < Duration::from_secs(5) {
            thread::sleep(Duration::from_millis(20));
        }
        let pid: i32 = pids.0.lock().unwrap().concat().trim().parse().unwrap();
        run.stop_all();
        ended.join().unwrap();
        // macOS takes a moment to clear away a program that has ended.
        let alive = || unsafe { libc::kill(pid, 0) } == 0;
        let start = Instant::now();
        while alive() && start.elapsed() < Duration::from_secs(5) {
            thread::sleep(Duration::from_millis(20));
        }
        assert!(!alive());
    }

    #[test]
    fn keeps_characters_whole() {
        let mut s = Utf8Stream::default();
        let all: String = "a👩é".as_bytes().iter().map(|b| s.push(&[*b])).collect();
        assert_eq!(all, "a👩é");
        assert_eq!(s.push(b"\xff\xfe ok \xe2\x82"), "\u{fffd}\u{fffd} ok ");
        assert_eq!(s.push(b"\xac"), "€");
    }

    #[test]
    fn explains_brew_failures() {
        let failed = |m: &str| BrewOutcome::Failed { message: m.into() };
        assert_eq!(brew_failure("x\nError: No cask\n==> Purging"), failed("Error: No cask"));
        assert_eq!(brew_failure("reason\n==> Purging"), failed("reason"));
        assert_eq!(brew_failure("rm: Operation not permitted"), BrewOutcome::Blocked);
        assert_eq!(error_line("a\nlogin Failed: x\nb".into()), Some("login Failed: x".into()));
    }
}
