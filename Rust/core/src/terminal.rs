//! Programs behind a pseudo-terminal: they believe they are talking to a real one, so prompts,
//! colours and line editing work. Swift draws what `Terminal` holds and sends it keys.

use std::{
    env,
    ffi::CString,
    io,
    os::fd::{AsRawFd, FromRawFd, OwnedFd},
    path::Path,
    sync::{
        Arc, Mutex, Weak,
        atomic::{AtomicBool, Ordering::Relaxed},
        mpsc::{self, Receiver, Sender},
    },
    thread,
    time::{Duration, Instant},
};

use crate::{
    shell::is_program,
    terminal_screen::{Cell, Screen, is_wrapped, join, width},
};

// Starting a script

/// How a script is started: the same way you would type it in Terminal, through your login shell, so
/// nvm, pyenv and Homebrew are found exactly as they are there.
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct ScriptPlan {
    pub shell: String,
    pub arguments: Vec<String>,
    pub folder: String,
    /// The command as you would type it.
    pub display: String,
}

/// `interpreter` is used unless the script's "#!" line names another. `arguments` is typed text that
/// the shell splits, so quotes work as they do in Terminal.
#[uniffi::export]
pub fn plan_script(script: String, interpreter: String, source: String, arguments: String) -> ScriptPlan {
    plan(&script, interpreter, &source, arguments.trim(), env::var("SHELL").ok())
}

fn plan(script: &str, interpreter: String, source: &str, arguments: &str, shell: Option<String>) -> ScriptPlan {
    let name = |path: &str| path.rsplit('/').next().unwrap_or(path).to_string();
    let interpreter = shebang(source).unwrap_or_else(|| vec![interpreter]);
    let words: Vec<String> = interpreter.iter().map(String::as_str).chain([script]).map(quote).collect();
    let extra = if arguments.is_empty() { String::new() } else { format!(" {arguments}") };
    // Other shells don't understand the same command line.
    let fits = |s: &String| ["zsh", "bash"].contains(&name(s).as_str()) && is_program(s);
    ScriptPlan {
        shell: shell.filter(fits).unwrap_or_else(|| "/bin/zsh".into()),
        arguments: vec!["-l".into(), "-i".into(), "-c".into(), format!("exec {}{extra}", words.join(" "))],
        folder: Path::new(script).parent().unwrap_or(Path::new("/")).to_string_lossy().into(),
        display: format!("{} {}{extra}", name(interpreter.last().map_or("", |i| i)), name(script)),
    }
}

/// The program named on a "#!" line, such as `/usr/bin/env python3`.
fn shebang(source: &str) -> Option<Vec<String>> {
    let words: Vec<String> = source.strip_prefix("#!")?.lines().next()?.split_whitespace().map(Into::into).collect();
    (!words.is_empty()).then_some(words)
}

fn quote(word: &str) -> String {
    format!("'{}'", word.replace('\'', r"'\''"))
}

/// A dropped file's path, escaped the way Terminal does it.
fn typed_path(path: &str) -> String {
    if !path.chars().any(|c| c.is_ascii_control()) {
        let special = |c: char| " \t\\\"'`$&|;<>()[]{}*?!#~^".contains(c);
        return path.chars().flat_map(|c| special(c).then_some('\\').into_iter().chain([c])).collect();
    }
    // A backslash can't escape a newline (the line would run), so these use the shell's $'…' form.
    let inside = path.chars().map(|c| match c {
        '\\' | '\'' => format!("\\{c}"),
        c if c.is_ascii_control() => format!("\\x{:02x}", c as u32),
        c => c.to_string(),
    });
    format!("$'{}'", inside.collect::<String>())
}

/// Apps have no terminal settings of their own, so they are filled in here.
fn environment(shell: &str) -> Vec<String> {
    let set = [("TERM", "xterm-256color"), ("COLORTERM", "truecolor"), ("TERM_PROGRAM", "Kitbag"), ("SHELL", shell)];
    let mut all: Vec<String> = env::vars()
        .filter(|(k, _)| !set.iter().any(|(s, _)| s == k))
        .chain(set.map(|(k, v)| (k.to_string(), v.to_string())))
        .map(|(k, v)| format!("{k}={v}"))
        .collect();
    if !all.iter().any(|v| v.starts_with("LANG=")) {
        all.push("LANG=en_US.UTF-8".into());
    }
    all
}

// The terminal

#[derive(Clone, Copy, Debug, PartialEq, uniffi::Enum)]
pub enum ScriptOutcome {
    Exited { code: i32 },
    Signalled { signal: i32 },
}

#[uniffi::export(with_foreign)]
pub trait TerminalHost: Send + Sync {
    /// There is something new to draw. Not said again until `frame` was asked for.
    fn changed(&self);
    /// The program has ended and all of its output is in.
    fn ended(&self, outcome: ScriptOutcome);
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, uniffi::Record)]
pub struct TerminalPlace {
    /// Counted from the first line that is kept.
    pub line: u32,
    pub col: u32,
}

/// Everything from one place to another, both included, in any order.
#[derive(Clone, Copy, Debug, PartialEq, uniffi::Record)]
pub struct TerminalSelection {
    pub anchor: TerminalPlace,
    pub head: TerminalPlace,
}

impl TerminalSelection {
    fn range(self) -> std::ops::RangeInclusive<TerminalPlace> {
        self.anchor.min(self.head)..=self.anchor.max(self.head)
    }
}

/// Neighbouring cells that look the same. Each character takes one cell, or two if the run is `wide`.
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct TerminalRun {
    pub row: u32,
    pub col: u32,
    pub text: String,
    pub wide: bool,
    /// 0xRRGGBB, or nothing for the terminal's own colour.
    pub foreground: Option<u32>,
    pub background: Option<u32>,
    /// Bold 1, dim 2, italic 4, underline 8, inverse 16, strike 32, hidden 64.
    pub style: u8,
    pub selected: bool,
}

#[derive(Clone, Debug, uniffi::Record)]
pub struct TerminalInfo {
    pub cols: u32,
    pub rows: u32,
    /// Lines that have scrolled off the top.
    pub above: u32,
    /// How many lines the view is scrolled back.
    pub back: u32,
    /// A full-screen program such as vim is showing.
    pub alternate: bool,
    /// The program wants the other kind of arrow keys.
    pub application_keys: bool,
}

#[derive(Clone, Debug, uniffi::Record)]
pub struct TerminalFrame {
    pub info: TerminalInfo,
    pub runs: Vec<TerminalRun>,
    /// Column, row and the character under it. Nothing when it is hidden or scrolled away.
    pub cursor: Option<TerminalCursor>,
}

#[derive(Clone, Debug, uniffi::Record)]
pub struct TerminalCursor {
    pub col: u32,
    pub row: u32,
    pub text: String,
}

#[derive(uniffi::Object)]
pub struct Terminal {
    shared: Arc<Shared>,
}

struct Shared {
    view: Mutex<View>,
    program: Mutex<Program>,
    /// The host has been told of a change and hasn't looked yet.
    dirty: AtomicBool,
    /// Nobody holds the terminal any more.
    abandoned: AtomicBool,
    host: Arc<dyn TerminalHost>,
}

struct View {
    screen: Screen,
    back: usize,
}

#[derive(Default)]
struct Program {
    /// Only until it has been collected, so a reused process ID is never signalled. It leads its own
    /// session, so this is also its process group, and signals reach everything it started.
    pid: Option<i32>,
    input: Option<Sender<Vec<u8>>>,
    tty: Option<Arc<OwnedFd>>,
    ending: bool,
}

#[uniffi::export]
impl Terminal {
    #[uniffi::constructor]
    pub fn new(cols: u32, rows: u32, host: Arc<dyn TerminalHost>) -> Arc<Self> {
        let view = View { screen: Screen::new(cols as usize, rows as usize), back: 0 };
        Arc::new(Self {
            shared: Arc::new(Shared {
                view: Mutex::new(view),
                program: Mutex::default(),
                dirty: AtomicBool::new(false),
                abandoned: AtomicBool::new(false),
                host,
            }),
        })
    }

    /// False if it couldn't be started.
    pub fn start(&self, plan: ScriptPlan) -> bool {
        self.spawn(&plan).is_ok()
    }

    pub fn is_running(&self) -> bool {
        self.shared.program.lock().unwrap().pid.is_some()
    }

    /// Like pressing Control-C, then more firmly if it is ignored.
    pub fn interrupt(&self) {
        self.shared.end(&[libc::SIGINT, libc::SIGTERM, libc::SIGKILL]);
    }

    /// As when a terminal window is closed.
    pub fn close(&self) {
        self.shared.program.lock().unwrap().ending = false; // firmer than an interrupt under way
        self.shared.signal(libc::SIGHUP);
        self.shared.end(&[libc::SIGTERM, libc::SIGKILL]);
    }

    /// Shows text that didn't come from the program.
    pub fn show(&self, text: String) {
        self.shared.output(text.as_bytes());
    }

    /// Types something.
    pub fn send(&self, text: String) {
        self.shared.send(text.into_bytes());
    }

    pub fn paste(&self, text: String) {
        let text = text.replace("\r\n", "\r").replace('\n', "\r");
        let bracketed = self.shared.view.lock().unwrap().screen.bracketed_paste;
        // The text must not be able to end the paste itself and have the rest run as typed.
        self.send(if bracketed { format!("\x1b[200~{}\x1b[201~", text.replace("\x1b[201~", "")) } else { text });
    }

    /// Types the paths of dropped files.
    pub fn paste_files(&self, paths: Vec<String>) {
        let all: Vec<String> = paths.iter().map(|p| typed_path(p)).collect();
        self.paste(all.join(" "));
    }

    /// True if that changed anything.
    pub fn resize(&self, cols: u32, rows: u32) -> bool {
        let (cols, rows) = {
            let mut view = self.shared.view.lock().unwrap();
            let screen = &mut view.screen;
            let before = (screen.cols, screen.rows);
            screen.resize(cols as usize, rows as usize);
            screen.pushed = 0; // these lines aren't new output
            let now = (screen.cols, screen.rows);
            if now == before {
                return false;
            }
            view.back = view.back.min(view.screen.history.len());
            now
        };
        if let Some(tty) = &self.shared.program.lock().unwrap().tty {
            // SAFETY: the descriptor is open, and the call reads one winsize.
            unsafe { libc::ioctl(tty.as_raw_fd(), libc::TIOCSWINSZ, &window(cols, rows)) };
        }
        true
    }

    // What to draw

    pub fn info(&self) -> TerminalInfo {
        self.shared.view.lock().unwrap().info()
    }

    pub fn frame(&self, selection: Option<TerminalSelection>) -> TerminalFrame {
        self.shared.dirty.store(false, Relaxed);
        let view = self.shared.view.lock().unwrap();
        let (screen, first) = (&view.screen, view.screen.history.len() - view.back);
        let selected = selection.map(TerminalSelection::range);
        let mut runs = Vec::new();
        for row in 0..screen.rows {
            let Some(line) = screen.line(first + row) else { continue };
            add_runs(&mut runs, row, &line[..line.len().min(screen.cols)], |col| {
                let place = TerminalPlace { line: (first + row) as u32, col: col as u32 };
                selected.as_ref().is_some_and(|s| s.contains(&place))
            });
        }
        let cursor = (screen.cursor_visible && view.back == 0).then(|| {
            let cell = screen.lines[screen.y][screen.x];
            let text = if cell.spacer { String::new() } else { cell.char.to_string() };
            TerminalCursor { col: screen.x as u32, row: screen.y as u32, text }
        });
        TerminalFrame { info: view.info(), runs, cursor }
    }

    /// Everything printed so far.
    pub fn text(&self) -> String {
        self.shared.view.lock().unwrap().screen.text()
    }

    /// Scrolls back by so many lines, or towards the bottom when negative.
    pub fn scroll_by(&self, lines: i32) {
        let mut view = self.shared.view.lock().unwrap();
        view.back = view.back.saturating_add_signed(lines as isize).min(view.screen.history.len());
    }

    /// The word around a place, for a double click.
    pub fn select_word(&self, at: TerminalPlace) -> TerminalSelection {
        let view = self.shared.view.lock().unwrap();
        let empty = Vec::new();
        let line = view.screen.line(at.line as usize).unwrap_or(&empty);
        let (mut a, mut b) = (at.col as usize, at.col as usize);
        let in_word = |i: usize| line.get(i).is_some_and(|c| c.char != ' ' || c.spacer);
        if in_word(a) {
            while a > 0 && in_word(a - 1) { a -= 1 }
            while in_word(b + 1) { b += 1 }
        }
        let place = |col: usize| TerminalPlace { col: col as u32, ..at };
        TerminalSelection { anchor: place(a), head: place(b) }
    }

    /// The whole line, with all the rows it was wrapped into.
    pub fn select_line(&self, line: u32) -> TerminalSelection {
        let view = self.shared.view.lock().unwrap();
        let goes_on = |i: u32| view.screen.line(i as usize).is_some_and(|l| is_wrapped(l));
        let (mut first, mut last) = (line, line);
        while first > 0 && goes_on(first - 1) { first -= 1 }
        while goes_on(last) && (last as usize) < view.screen.total() - 1 { last += 1 }
        let end = TerminalPlace { line: last, col: view.screen.cols as u32 - 1 };
        TerminalSelection { anchor: TerminalPlace { line: first, col: 0 }, head: end }
    }

    pub fn select_all(&self) -> TerminalSelection {
        let view = self.shared.view.lock().unwrap();
        let end = TerminalPlace { line: view.screen.total() as u32 - 1, col: view.screen.cols as u32 - 1 };
        TerminalSelection { anchor: TerminalPlace { line: 0, col: 0 }, head: end }
    }

    pub fn selected_text(&self, selection: TerminalSelection) -> String {
        let view = self.shared.view.lock().unwrap();
        let (a, b) = selection.range().into_inner();
        if a == b {
            return String::new();
        }
        // What it points at may have been erased since.
        let last = (b.line as usize).min(view.screen.total() - 1);
        let rows: Vec<&[Cell]> = (a.line as usize..=last)
            .filter_map(|i| {
                let line = view.screen.line(i)?;
                let end = line.len().min(view.screen.cols);
                let to = if i == b.line as usize { end.min(b.col as usize + 1) } else { end };
                let from = if i == a.line as usize { a.col as usize } else { 0 };
                Some(line.get(from..to).unwrap_or_default())
            })
            .collect();
        join(&rows)
    }
}

impl View {
    fn info(&self) -> TerminalInfo {
        let s = &self.screen;
        TerminalInfo {
            cols: s.cols as u32,
            rows: s.rows as u32,
            above: s.history.len() as u32,
            back: self.back as u32,
            alternate: s.alternate,
            application_keys: s.application_keys,
        }
    }
}

fn add_runs(runs: &mut Vec<TerminalRun>, row: usize, line: &[Cell], selected: impl Fn(usize) -> bool) {
    let mut next = None; // the column where the last run could go on
    for (col, cell) in line.iter().enumerate() {
        if cell.spacer {
            continue;
        }
        let wide = width(cell.char) == 2;
        let run = TerminalRun {
            row: row as u32,
            col: col as u32,
            text: cell.char.into(),
            wide,
            foreground: cell.fg.map(|c| c.number()),
            background: cell.bg.map(|c| c.number()),
            style: cell.flags & 127,
            selected: selected(col),
        };
        let plain = cell.char == ' ' && run.background.is_none() && run.style == 0 && !run.selected;
        match runs.last_mut().filter(|_| next == Some(col)) {
            Some(last) if same_look(last, &run) => last.text.push(cell.char),
            _ if plain => { next = None; continue } // nothing to draw
            _ => runs.push(run),
        }
        next = Some(col + if wide { 2 } else { 1 });
    }
}

fn same_look(a: &TerminalRun, b: &TerminalRun) -> bool {
    (a.wide, a.foreground, a.background, a.style, a.selected) == (b.wide, b.foreground, b.background, b.style, b.selected)
}

impl Drop for Terminal {
    fn drop(&mut self) {
        self.shared.abandoned.store(true, Relaxed);
    }
}

fn window(cols: usize, rows: usize) -> libc::winsize {
    libc::winsize { ws_row: rows as u16, ws_col: cols as u16, ws_xpixel: 0, ws_ypixel: 0 }
}

impl Shared {
    fn output(&self, bytes: &[u8]) {
        let replies = {
            let mut view = self.view.lock().unwrap();
            view.screen.feed(bytes);
            let pushed = std::mem::take(&mut view.screen.pushed);
            if view.back > 0 {
                view.back = (view.back + pushed).min(view.screen.history.len()); // stay with the same text
            }
            std::mem::take(&mut view.screen.replies)
        };
        if !replies.is_empty() {
            self.send(replies);
        }
        if !self.dirty.swap(true, Relaxed) {
            self.host.changed();
        }
    }

    fn send(&self, bytes: Vec<u8>) {
        if let Some(input) = &self.program.lock().unwrap().input {
            let _ = input.send(bytes);
        }
    }

    fn signal(&self, signal: i32) {
        if let Some(pid) = self.program.lock().unwrap().pid {
            // SAFETY: the program hasn't been collected, so the group is still its own.
            unsafe { libc::killpg(pid, signal) };
        }
    }

    /// Sends the signals two seconds apart, for as long as the program runs.
    fn end(self: &Arc<Self>, signals: &'static [i32]) {
        {
            let mut program = self.program.lock().unwrap();
            if program.pid.is_none() || std::mem::replace(&mut program.ending, true) {
                return;
            }
        }
        self.signal(signals[0]);
        let shared = self.clone();
        thread::spawn(move || {
            for signal in &signals[1..] {
                let start = Instant::now();
                while start.elapsed() < Duration::from_secs(2) {
                    if shared.program.lock().unwrap().pid.is_none() {
                        return;
                    }
                    thread::sleep(Duration::from_millis(50));
                }
                shared.signal(*signal);
            }
        });
    }

    /// Collects the program if it has ended.
    fn collect(&self) -> Option<ScriptOutcome> {
        let mut program = self.program.lock().unwrap();
        let mut status = 0;
        // SAFETY: only waits for our own child; the lock keeps signals away meanwhile.
        if unsafe { libc::waitpid(program.pid?, &mut status, libc::WNOHANG) } == 0 {
            return None;
        }
        program.pid = None;
        Some(if libc::WIFSIGNALED(status) {
            ScriptOutcome::Signalled { signal: libc::WTERMSIG(status) }
        } else {
            ScriptOutcome::Exited { code: libc::WEXITSTATUS(status) }
        })
    }
}

impl Terminal {
    fn spawn(&self, plan: &ScriptPlan) -> io::Result<()> {
        let size = self.info();
        let (pid, tty) = spawn(plan, window(size.cols as usize, size.rows as usize))?;
        let tty = Arc::new(tty);
        let (input, typed) = mpsc::channel();
        *self.shared.program.lock().unwrap() =
            Program { pid: Some(pid), input: Some(input), tty: Some(tty.clone()), ending: false };
        let writer = Arc::downgrade(&tty);
        // Writing has a thread of its own: a long paste into a program that echoes it back needs its
        // output read meanwhile, or neither side could ever go on.
        thread::spawn(move || write_input(&writer, &typed));
        let shared = self.shared.clone();
        thread::spawn(move || read_output(&shared, tty));
        Ok(())
    }
}

fn wait_for(fd: &OwnedFd, events: i16, ms: i32) -> bool {
    let mut p = libc::pollfd { fd: fd.as_raw_fd(), events, revents: 0 };
    // SAFETY: one pollfd, as said.
    unsafe { libc::poll(&mut p, 1, ms) > 0 }
}

fn read_output(shared: &Shared, tty: Arc<OwnedFd>) {
    let mut buffer = vec![0u8; 64 * 1024];
    // What a read gave: bytes, nothing yet, or the end.
    let mut read = || {
        // SAFETY: reads at most the buffer's length; the descriptor is open.
        let n = unsafe { libc::read(tty.as_raw_fd(), buffer.as_mut_ptr().cast(), buffer.len()) };
        match n {
            1.. => { shared.output(&buffer[..n as usize]); true }
            0 => false,
            _ => matches!(io::Error::last_os_error().kind(), io::ErrorKind::WouldBlock | io::ErrorKind::Interrupted),
        }
    };
    let mut open = true;
    let outcome = loop {
        if shared.abandoned.load(Relaxed) {
            break None;
        }
        if let Some(outcome) = shared.collect() {
            break Some(outcome);
        }
        if open {
            if wait_for(&tty, libc::POLLIN, 50) {
                open = read();
            }
        } else {
            thread::sleep(Duration::from_millis(20));
        }
    };
    // It has ended, but its last output may still be on the way: a quick script's is never cut off.
    while outcome.is_some() && open && wait_for(&tty, libc::POLLIN, 0) {
        open = read();
    }
    {
        let mut program = shared.program.lock().unwrap();
        (program.tty, program.input) = (None, None);
    }
    drop(tty); // tells whatever is still running that its terminal is gone
    match outcome {
        Some(outcome) => shared.host.ended(outcome),
        // It must still be collected, or it stays behind until Kitbag quits.
        None => while shared.program.lock().unwrap().pid.is_some() && shared.collect().is_none() {
            thread::sleep(Duration::from_millis(200));
        },
    }
}

/// The terminal driver holds at most 1024 bytes of an unfinished line while a program reads in line
/// mode (`input()`, `fgets`), and silently drops the rest. So a long line is sent with line mode off:
/// the program gets the bytes as they arrive and collects the line itself. Line mode comes back once
/// the line is ended. Programs that read key by key never need this.
fn write_input(tty: &Weak<OwnedFd>, typed: &Receiver<Vec<u8>>) {
    const LIMIT: usize = 800;
    let (mut line, mut mode_off) = (0usize, false);
    for bytes in typed {
        let Some(tty) = tty.upgrade() else { return };
        let (mut longest, mut ended) = (line, false);
        for b in &bytes {
            match b {
                b'\n' | b'\r' | 0x15 | 0x03 => { ended |= *b != 0x15; line = 0 }
                0x7F | 0x08 => line = line.saturating_sub(1),
                _ => line += 1,
            }
            longest = longest.max(line);
        }
        if !mode_off && longest > LIMIT && set_line_mode(&tty, false) {
            mode_off = true;
        }
        write_all(&tty, &bytes);
        if mode_off && ended {
            thread::sleep(Duration::from_millis(100)); // let the program take what it has
            set_line_mode(&tty, true);
            mode_off = false;
        }
    }
}

/// Gives up on a program that hasn't read anything for half a minute.
fn write_all(tty: &OwnedFd, mut bytes: &[u8]) {
    let mut stalled = 0;
    while !bytes.is_empty() && stalled < 300 {
        // SAFETY: writes at most the slice's length; the descriptor is open.
        let n = unsafe { libc::write(tty.as_raw_fd(), bytes.as_ptr().cast(), bytes.len()) };
        if n > 0 {
            bytes = &bytes[n as usize..];
            stalled = 0;
        } else if matches!(io::Error::last_os_error().kind(), io::ErrorKind::WouldBlock | io::ErrorKind::Interrupted) {
            if !wait_for(tty, libc::POLLOUT, 100) {
                stalled += 1;
            }
        } else {
            return;
        }
    }
}

/// True if that changed it.
fn set_line_mode(tty: &OwnedFd, on: bool) -> bool {
    // SAFETY: `t` is filled in by the first call before it is used.
    unsafe {
        let mut t: libc::termios = std::mem::zeroed();
        if libc::tcgetattr(tty.as_raw_fd(), &mut t) != 0 || (t.c_lflag & libc::ICANON != 0) == on {
            return false;
        }
        t.c_lflag ^= libc::ICANON;
        libc::tcsetattr(tty.as_raw_fd(), libc::TCSANOW, &t) == 0
    }
}

/// Starts a program as the leader of a new session with a new terminal.
fn spawn(plan: &ScriptPlan, mut size: libc::winsize) -> io::Result<(i32, OwnedFd)> {
    let text = |s: &str| CString::new(s).map_err(io::Error::other);
    let (program, folder) = (text(&plan.shell)?, text(&plan.folder)?);
    let args = [&plan.shell].into_iter().chain(&plan.arguments).map(|a| text(a)).collect::<io::Result<Vec<_>>>()?;
    let vars = environment(&plan.shell).iter().map(|v| text(v)).collect::<io::Result<Vec<_>>>()?;
    let pointers = |all: &[CString]| {
        all.iter().map(|s| s.as_ptr().cast_mut()).chain([std::ptr::null_mut()]).collect::<Vec<_>>()
    };
    let check = |r: i32| if r == 0 { Ok(()) } else { Err(io::Error::from_raw_os_error(r)) };
    // SAFETY: every pointer stays valid until after the call it is passed to, and both descriptors
    // become owned as soon as they exist.
    unsafe {
        let (mut master, mut slave) = (-1, -1);
        let none = std::ptr::null_mut();
        if libc::openpty(&mut master, &mut slave, none, none.cast(), &mut size) != 0 {
            return Err(io::Error::last_os_error());
        }
        let (master, _slave) = (OwnedFd::from_raw_fd(master), OwnedFd::from_raw_fd(slave));
        let fd = master.as_raw_fd();
        libc::fcntl(fd, libc::F_SETFD, libc::FD_CLOEXEC);
        libc::fcntl(fd, libc::F_SETFL, libc::fcntl(fd, libc::F_GETFL) | libc::O_NONBLOCK);
        let mut name = [0; 128];
        check(ptsname_r(fd, name.as_mut_ptr(), name.len()))?;

        let mut actions = std::mem::zeroed();
        check(libc::posix_spawn_file_actions_init(&mut actions))?;
        // Opening it from the new session makes it the program's controlling terminal.
        libc::posix_spawn_file_actions_addopen(&mut actions, 0, name.as_ptr(), libc::O_RDWR, 0);
        libc::posix_spawn_file_actions_adddup2(&mut actions, 0, 1);
        libc::posix_spawn_file_actions_adddup2(&mut actions, 0, 2);
        posix_spawn_file_actions_addchdir_np(&mut actions, folder.as_ptr());
        let mut attributes = std::mem::zeroed();
        libc::posix_spawnattr_init(&mut attributes);
        // None of Kitbag's own open files are passed on.
        let flags = SETSID | (libc::POSIX_SPAWN_CLOEXEC_DEFAULT | libc::POSIX_SPAWN_SETSIGDEF) as i16;
        libc::posix_spawnattr_setflags(&mut attributes, flags);
        // ⌃C works even if Kitbag was itself started with it ignored, which programs inherit.
        let mut signals = std::mem::zeroed();
        libc::sigemptyset(&mut signals);
        for signal in [libc::SIGINT, libc::SIGQUIT, libc::SIGTERM, libc::SIGHUP, libc::SIGPIPE] {
            libc::sigaddset(&mut signals, signal);
        }
        libc::posix_spawnattr_setsigdefault(&mut attributes, &signals);
        let mut pid = 0;
        let (args, vars) = (pointers(&args), pointers(&vars));
        let r = libc::posix_spawn(&mut pid, program.as_ptr(), &actions, &attributes, args.as_ptr(), vars.as_ptr());
        libc::posix_spawnattr_destroy(&mut attributes);
        libc::posix_spawn_file_actions_destroy(&mut actions);
        check(r)?;
        Ok((pid, master))
    }
}

/// From <spawn.h>.
const SETSID: i16 = 0x0400;

unsafe extern "C" {
    fn ptsname_r(fd: i32, buffer: *mut libc::c_char, size: usize) -> i32;
    fn posix_spawn_file_actions_addchdir_np(actions: *mut libc::posix_spawn_file_actions_t, path: *const libc::c_char) -> i32;
}

#[cfg(test)]
mod tests {
    use super::*;

    #[derive(Default)]
    struct Host(Mutex<Option<ScriptOutcome>>);
    impl TerminalHost for Host {
        fn changed(&self) {}
        fn ended(&self, outcome: ScriptOutcome) {
            *self.0.lock().unwrap() = Some(outcome);
        }
    }

    fn sh(script: &str) -> (Arc<Terminal>, Arc<Host>) {
        let host = Arc::new(Host::default());
        let terminal = Terminal::new(80, 24, host.clone());
        let arguments = vec!["-c".into(), script.into()];
        assert!(terminal.start(ScriptPlan { shell: "/bin/sh".into(), arguments, folder: "/usr".into(), display: "".into() }));
        (terminal, host)
    }

    fn wait(what: impl Fn() -> bool) {
        let start = Instant::now();
        while !what() {
            assert!(start.elapsed() < Duration::from_secs(10), "took too long");
            thread::sleep(Duration::from_millis(10));
        }
    }

    fn outcome(host: &Host) -> ScriptOutcome {
        wait(|| host.0.lock().unwrap().is_some());
        host.0.lock().unwrap().unwrap()
    }

    #[test]
    fn plans_scripts() {
        let plan = |source: &str, shell: &str| plan("/tmp/my scripts/it's.py", "python3".into(), source, "--fast", Some(shell.into()));
        let p = plan("print(1)", "/bin/bash");
        assert_eq!(p.arguments, ["-l", "-i", "-c", r"exec 'python3' '/tmp/my scripts/it'\''s.py' --fast"]);
        assert_eq!((&*p.shell, &*p.folder, &*p.display), ("/bin/bash", "/tmp/my scripts", "python3 it's.py --fast"));
        assert_eq!(plan("", "/opt/homebrew/bin/fish").shell, "/bin/zsh");
        assert_eq!(shebang("#!/usr/bin/env python3\r\nx"), Some(vec!["/usr/bin/env".into(), "python3".into()]));
        assert_eq!((shebang("print()"), shebang("#!\n"), shebang("#!")), (None, None, None));
        assert_eq!(typed_path("/a b/(c).mp4"), r"/a\ b/\(c\).mp4");
        assert_eq!(typed_path("/a\nb'"), r"$'/a\x0ab\''");
    }

    #[test]
    fn talks_to_a_program() {
        let (t, host) = sh("tty -s && pwd; stty size; printf 'Name? '; read n; echo \"hello $n $TERM\"; exit 7");
        wait(|| t.text().contains("Name?"));
        t.send("kit\r".into());
        assert_eq!(outcome(&host), ScriptOutcome::Exited { code: 7 });
        assert!(t.text().starts_with("/usr\n24 80\n") && t.text().contains("hello kit xterm-256color"), "{}", t.text());
        assert!(!t.is_running());
    }

    #[test]
    fn keeps_all_output_and_long_lines() {
        let (t, host) = sh("i=0; while [ $i -lt 3000 ]; do echo line $i; i=$((i+1)); done; echo the end");
        outcome(&host);
        assert!(t.text().starts_with("line 0\n") && t.text().ends_with("line 2999\nthe end"));
        let (t, host) = sh("echo ready; read l; echo \"got ${#l}\"");
        wait(|| t.text().contains("ready"));
        t.paste(format!("{}\n", "x".repeat(5000)));
        outcome(&host);
        assert!(t.text().contains("got 5000"), "{}", t.text());
    }

    #[test]
    fn stops_programs() {
        let (t, host) = sh("trap 'echo cancelled; exit 130' INT; echo ready; while :; do sleep 0.1; done");
        wait(|| t.text().contains("ready"));
        t.interrupt();
        assert_eq!(outcome(&host), ScriptOutcome::Exited { code: 130 });
        assert!(t.text().contains("cancelled"));
        let (t, host) = sh("trap '' INT TERM HUP; echo ready; while :; do sleep 0.1; done");
        wait(|| t.text().contains("ready"));
        t.close();
        assert_eq!(outcome(&host), ScriptOutcome::Signalled { signal: libc::SIGKILL });
        // One whose terminal is simply dropped ends, too.
        let (t, _) = sh("echo $$; sleep 60");
        wait(|| t.text().contains('\n') || !t.text().is_empty());
        let pid: i32 = t.text().trim().parse().unwrap();
        drop(t);
        wait(|| unsafe { libc::kill(pid, 0) } != 0);
        let missing = ScriptPlan { shell: "/nope".into(), arguments: vec![], folder: "/".into(), display: "".into() };
        assert!(!Terminal::new(80, 24, Arc::new(Host::default())).start(missing));
    }

    #[test]
    fn frames_scrolling_and_selecting() {
        let t = Terminal::new(10, 2, Arc::new(Host::default()));
        t.show("first\r\n\x1b[31mred\x1b[0m  語x\r\nlong line goes on".into());
        let place = |line, col| TerminalPlace { line, col };
        t.scroll_by(99);
        let f = t.frame(Some(TerminalSelection { anchor: place(1, 1), head: place(1, 0) }));
        assert_eq!((f.info.above, f.info.back, f.cursor.is_none()), (2, 2, true));
        let seen: Vec<_> = f.runs.iter().map(|r| (r.row, r.col, &*r.text, r.wide, r.selected)).collect();
        assert_eq!(seen, [(0, 0, "first", false, false), (1, 0, "re", false, true), (1, 2, "d", false, false), (1, 5, "語", true, false), (1, 7, "x", false, false)]);
        t.show("\r\nmore".into());
        assert_eq!(t.info().back, 3); // stays with the same text
        t.scroll_by(-99);
        assert_eq!(t.frame(None).cursor.unwrap().col, 4);
        assert_eq!(t.selected_text(t.select_word(place(0, 2))), "first");
        assert_eq!(t.selected_text(t.select_line(3)), "long line goes on");
        assert_eq!(t.selected_text(t.select_all()), "first\nred  語x\nlong line goes on\nmore");
        assert_eq!(t.selected_text(TerminalSelection { anchor: place(90, 0), head: place(99, 1) }), "");
    }
}
