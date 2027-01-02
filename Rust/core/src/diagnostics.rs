//! The performance recorder. While it is on, a plain-text log says what the app is doing: the CPU and
//! memory of the app and of the programs it started, which threads are busy, what the tools were
//! doing, and stalls of the main thread. A spike also saves a call-stack sample next to the log.

use std::{
    collections::HashMap,
    ffi::CStr,
    fs::{self, File},
    io::Write,
    path::{Path, PathBuf},
    process::{Command, Stdio},
    sync::{
        Arc, Mutex,
        atomic::{AtomicU64, Ordering::Relaxed},
        mpsc::{self, RecvTimeoutError, Sender},
    },
    thread,
    time::{Duration, Instant, SystemTime},
};

use chrono::{DateTime, Local};

use crate::{
    files::failed,
    png_palette::FileError,
    processes::{Usage, descendants, process_name, usage},
    shell::is_program,
};

/// One point on the live graphs. CPU is in percent of one core.
#[derive(Clone, Debug, uniffi::Record)]
pub struct DiagnosticsSample {
    pub time: SystemTime,
    pub app_cpu: f64,
    /// ffmpeg and other programs Kitbag started.
    pub helper_cpu: f64,
    pub app_memory_mb: f64,
    pub helper_memory_mb: f64,
}

#[uniffi::export(with_foreign)]
pub trait DiagnosticsHost: Send + Sync {
    fn sampled(&self, sample: DiagnosticsSample);
    /// Have the main thread call `main_answered` with this number.
    fn ask_main(&self, beat: u64);
}

enum Message {
    Event(DateTime<Local>, String),
    Stop,
}

#[derive(uniffi::Object)]
pub struct DiagnosticsRecorder {
    path: PathBuf,
    messages: Mutex<Sender<Message>>,
    answered: Arc<AtomicU64>,
    worker: Mutex<Option<thread::JoinHandle<()>>>,
}

const SAMPLE_EVERY: u64 = 2; // seconds
const MAX_LOG: usize = 25 << 20;
const MB: f64 = 1_048_576.0;

#[uniffi::export]
impl DiagnosticsRecorder {
    /// Starts a new log in `folder`. Call it on the main thread, which it then knows by name.
    #[uniffi::constructor]
    pub fn start(folder: String, header: Vec<String>, host: Arc<dyn DiagnosticsHost>) -> Result<Arc<Self>, FileError> {
        let folder = Path::new(&folder);
        fs::create_dir_all(folder).map_err(failed)?;
        prune(folder, 14);
        let path = folder.join(format!("diagnostics-{}.log", Local::now().format("%Y%m%d-%H%M%S")));
        let mut log = Log { file: File::create(&path).map_err(failed)?, written: 0 };
        log.plain("=== Kitbag diagnostics ===");
        log.plain(&format!("started: {}", Local::now().format("%F %T %z")));
        header.iter().for_each(|l| log.plain(l));
        log.plain(&format!(
            "legend: cpu% is percent of ONE core (800% = all 8 cores). Lines: [SAMPLE] every {SAMPLE_EVERY}s, \
             [EVENT] app activity, [HANG] main thread stalls, [SPIKE] saved call-stack sample."
        ));
        log.plain("");

        let (messages, inbox) = mpsc::channel();
        let answered = Arc::new(AtomicU64::new(0));
        // SAFETY: these only read the calling thread's identity.
        let main = unsafe { (libc::pthread_main_np() != 0).then(|| libc::pthread_mach_thread_np(libc::pthread_self())) };
        let mut worker = Worker {
            log, folder: folder.into(), host, main, answered: answered.clone(), asked: 0, hang_reported: false,
            before: HashMap::new(), busy: 0, first_memory: 0, last_stacks: None, last_memory: None,
        };
        let worker = thread::Builder::new().name("kitbag.diagnostics".into()).spawn(move || {
            let me = std::process::id() as i32;
            usage(me).map(|u| worker.cpu(me, &u)); // the first sample is measured from here
            let (mut beat, mut next) = (0, Instant::now() + Duration::from_secs(1));
            loop {
                match inbox.recv_timeout(next.saturating_duration_since(Instant::now())) {
                    Ok(Message::Event(at, text)) => worker.log.line_at(at, &format!("[EVENT] {text}")),
                    Ok(Message::Stop) | Err(RecvTimeoutError::Disconnected) => break,
                    Err(RecvTimeoutError::Timeout) => {
                        beat += 1;
                        // After sleep, carry on from now instead of catching up.
                        next = Instant::now() + Duration::from_secs(1);
                        worker.check_main();
                        if beat % SAMPLE_EVERY == 0 {
                            worker.sample();
                        }
                    }
                }
            }
            worker.log.plain("");
            worker.log.plain(&format!("=== recording stopped: {} ===", Local::now().format("%F %T %z")));
        });
        let worker = Mutex::new(Some(worker.map_err(failed)?));
        Ok(Arc::new(Self { path, messages: Mutex::new(messages), answered, worker }))
    }

    pub fn path(&self) -> String {
        self.path.to_string_lossy().into()
    }

    /// Records one line, from any thread.
    pub fn event(&self, category: String, message: String) {
        let _ = self.messages.lock().unwrap().send(Message::Event(Local::now(), format!("{category}: {message}")));
    }

    pub fn main_answered(&self, beat: u64) {
        self.answered.fetch_max(beat, Relaxed);
    }

    /// Returns once the log is complete.
    pub fn stop(&self) {
        let _ = self.messages.lock().unwrap().send(Message::Stop);
        if let Some(worker) = self.worker.lock().unwrap().take() {
            let _ = worker.join();
        }
    }
}

/// How many bytes the files in the log folder take.
#[uniffi::export]
pub fn diagnostics_size(folder: String) -> i64 {
    files(Path::new(&folder)).iter().map(|(_, _, size)| *size as i64).sum()
}

/// Deletes the files in the log folder, except `keep`.
#[uniffi::export]
pub fn clear_diagnostics(folder: String, keep: Option<String>) {
    for (path, ..) in files(Path::new(&folder)) {
        if keep.as_ref().is_none_or(|k| path != Path::new(k)) {
            let _ = fs::remove_file(path);
        }
    }
}

/// The log's text for the clipboard. A very long one keeps its header and the latest part.
#[uniffi::export]
pub fn diagnostics_text(path: String) -> Option<String> {
    const LIMIT: usize = 900_000;
    let data = fs::read(&path).ok()?;
    let text = String::from_utf8_lossy(&data);
    if text.len() <= LIMIT {
        return Some(text.into());
    }
    let head: Vec<&str> = text.lines().take(14).collect();
    let start = text.ceil_char_boundary(text.len() - (LIMIT - 4_000));
    let start = text[start..].find('\n').map_or(start, |i| start + i + 1);
    let folder = Path::new(&path).parent().unwrap_or(Path::new("")).display();
    let gap = format!("... (middle of the log left out to fit the clipboard; the full file is in {folder}) ...");
    Some(format!("{}\n{gap}\n{}", head.join("\n"), &text[start..]))
}

/// The plain files in a folder, newest first, with their sizes.
fn files(folder: &Path) -> Vec<(PathBuf, SystemTime, u64)> {
    let entry = |e: fs::DirEntry| {
        let m = e.metadata().ok().filter(|m| m.is_file())?;
        Some((e.path(), m.modified().unwrap_or(SystemTime::UNIX_EPOCH), m.len()))
    };
    let mut all: Vec<_> = fs::read_dir(folder).into_iter().flatten().flatten().filter_map(entry).collect();
    all.sort_by_key(|f| std::cmp::Reverse(f.1));
    all
}

fn prune(folder: &Path, keep: usize) {
    for (path, ..) in files(folder).into_iter().skip(keep) {
        let _ = fs::remove_file(path);
    }
}

struct Log {
    file: File,
    written: usize,
}

impl Log {
    fn plain(&mut self, line: &str) {
        if self.written >= MAX_LOG {
            return;
        }
        self.written += line.len() + 1;
        let _ = writeln!(self.file, "{line}");
        if self.written >= MAX_LOG {
            let _ = writeln!(self.file, "log size limit reached; recording continues without writing");
        }
    }

    fn line_at(&mut self, at: DateTime<Local>, line: &str) {
        self.plain(&format!("{} {line}", at.format("%FT%T%.3f")));
    }

    fn line(&mut self, line: &str) {
        self.line_at(Local::now(), line);
    }
}

struct Worker {
    log: Log,
    folder: PathBuf,
    host: Arc<dyn DiagnosticsHost>,
    /// The main thread's kernel name.
    main: Option<u32>,
    answered: Arc<AtomicU64>,
    asked: u64,
    hang_reported: bool,
    /// CPU time of each process at the last sample.
    before: HashMap<i32, (Instant, u64)>,
    /// Busy samples in a row.
    busy: u32,
    first_memory: u64,
    last_stacks: Option<Instant>,
    last_memory: Option<Instant>,
}

impl Worker {
    /// If the last question is still unanswered, the main thread has been busy for at least a second.
    fn check_main(&mut self) {
        if self.answered.load(Relaxed) < self.asked {
            if !self.hang_reported {
                self.hang_reported = true;
                self.log.line("[HANG] main thread has not responded for >1s (UI is frozen or busy)");
                self.save_stacks("main thread hang", 2);
            }
            return;
        }
        self.hang_reported = false;
        self.asked += 1;
        self.host.ask_main(self.asked);
    }

    fn cpu(&mut self, pid: i32, usage: &Usage) -> f64 {
        let now = Instant::now();
        let Some((then, before)) = self.before.insert(pid, (now, usage.cpu_nanos)) else { return 0.0 };
        // A reused process ID can report less than the one it replaced.
        let spent = usage.cpu_nanos.saturating_sub(before) as f64;
        spent / now.duration_since(then).as_nanos().max(1) as f64 * 100.0
    }

    fn sample(&mut self) {
        let me = std::process::id() as i32;
        let Some(app) = usage(me) else { return };
        let cpu = self.cpu(me, &app);
        if self.first_memory == 0 {
            self.first_memory = app.footprint;
        }
        let mb = |bytes: u64| format!("{:.0}MB", bytes as f64 / MB);
        let (threads, hot) = busy_threads(self.main);
        let (memory, resident) = (mb(app.footprint), mb(app.resident));
        let mut line = format!("[SAMPLE] app cpu={cpu:.0}% mem={memory} rss={resident} threads={threads}");
        if !hot.is_empty() {
            line += &format!(" | busy threads: {}", hot.join(", "));
        }

        let (mut helpers, mut helper_cpu, mut helper_memory) = (Vec::new(), 0.0, 0);
        let children = descendants(me, 256);
        for &pid in &children {
            let Some(u) = usage(pid) else { continue };
            let c = self.cpu(pid, &u);
            helper_cpu += c;
            helper_memory += u.footprint;
            if c >= 1.0 || u.footprint as f64 > 50.0 * MB {
                helpers.push(format!("{}(pid {pid}) cpu={c:.0}% mem={}", process_name(pid), mb(u.footprint)));
            }
        }
        self.before.retain(|pid, _| *pid == me || children.contains(pid));
        if !helpers.is_empty() {
            line += &format!(" | child processes: {}", helpers.join("; "));
        }
        self.log.line(&line);
        self.host.sampled(DiagnosticsSample {
            time: SystemTime::now(),
            app_cpu: cpu,
            helper_cpu,
            app_memory_mb: app.footprint as f64 / MB,
            helper_memory_mb: helper_memory as f64 / MB,
        });

        // Three busy samples in a row (about 6 seconds) save a call-stack sample.
        self.busy = if cpu >= 60.0 { self.busy + 1 } else { 0 };
        if self.busy == 3 {
            self.log.line(&format!("[SPIKE] app CPU stayed at {cpu:.0}% for ~6s"));
            self.save_stacks("high CPU", 3);
        }
        // So does memory 250 MB above where it started, or past 1 GB.
        let high = app.footprint > self.first_memory + (250 << 20) || app.footprint > 1 << 30;
        if high && self.last_memory.is_none_or(|t| t.elapsed() > Duration::from_secs(300)) {
            self.last_memory = Some(Instant::now());
            self.log.line(&format!("[SPIKE] memory is {} (started at {})", mb(app.footprint), mb(self.first_memory)));
            let out = self.beside("memory");
            self.log.line(&format!("[SPIKE] saving memory breakdown -> {}", out.1));
            self.run("/usr/bin/footprint", &[me.to_string()], File::create(out.0).ok());
        }
    }

    /// A path and name for a file next to the log.
    fn beside(&self, kind: &str) -> (PathBuf, String) {
        let name = format!("spike-{kind}-{}.txt", Local::now().format("%H%M%S"));
        (self.folder.join(&name), name)
    }

    fn save_stacks(&mut self, reason: &str, seconds: u32) {
        if self.last_stacks.is_some_and(|t| t.elapsed() < Duration::from_secs(60)) {
            return;
        }
        self.last_stacks = Some(Instant::now());
        let (path, name) = self.beside("sample");
        self.log.line(&format!("[SPIKE] saving call-stack sample ({reason}) -> {name}"));
        let args = [std::process::id().to_string(), seconds.to_string(), "-file".into(), path.to_string_lossy().into()];
        self.run("/usr/bin/sample", &args, None);
    }

    fn run(&mut self, program: &str, args: &[String], output: Option<File>) {
        if !is_program(program) {
            return self.log.line(&format!("[EVENT] diagnostics: {program} is not available on this Mac"));
        }
        let mut command = Command::new(program);
        command.args(args).stdin(Stdio::null()).stderr(Stdio::null());
        command.stdout(output.map_or_else(Stdio::null, Stdio::from));
        thread::spawn(move || command.status());
    }
}

/// How many threads this process has, and the five busiest with their share of one core.
fn busy_threads(main: Option<u32>) -> (usize, Vec<String>) {
    // SAFETY: the kernel hands over an array of `count` thread names and a right to each; all of
    // them are given back below.
    unsafe {
        #[allow(deprecated)]
        let task = libc::mach_task_self();
        let (mut list, mut count) = (std::ptr::null_mut(), 0);
        if libc::task_threads(task, &mut list, &mut count) != 0 || list.is_null() {
            return (0, Vec::new());
        }
        let mut busy = Vec::new();
        for &thread in std::slice::from_raw_parts(list, count as usize) {
            let mut info: libc::thread_basic_info = std::mem::zeroed();
            let mut size = (size_of::<libc::thread_basic_info>() / 4) as u32;
            let ok = libc::thread_info(thread, libc::THREAD_BASIC_INFO as u32, (&raw mut info).cast(), &mut size) == 0;
            let share = f64::from(info.cpu_usage) / 10.0; // 1000 is a whole core
            if ok && share >= 2.0 {
                let mut name = [0; 64];
                let known = libc::pthread_from_mach_thread_np(thread);
                if known != 0 {
                    libc::pthread_getname_np(known, name.as_mut_ptr(), name.len());
                }
                let name = CStr::from_ptr(name.as_ptr()).to_string_lossy();
                let label = match &*name {
                    _ if Some(thread) == main => "main".into(),
                    "" => format!("thread{thread}"),
                    name => name.to_string(),
                };
                busy.push((share, label));
            }
            mach_port_deallocate(task, thread);
        }
        libc::vm_deallocate(task, list as usize, count as usize * size_of::<u32>());
        busy.sort_by(|a, b| b.0.total_cmp(&a.0));
        (count as usize, busy.into_iter().take(5).map(|(s, l)| format!("{l} {s:.0}%")).collect())
    }
}

unsafe extern "C" {
    fn mach_port_deallocate(task: u32, name: u32) -> i32;
}

#[cfg(test)]
mod tests {
    use super::*;

    #[derive(Default)]
    struct Host {
        samples: Mutex<Vec<DiagnosticsSample>>,
        asked: AtomicU64,
    }
    impl DiagnosticsHost for Host {
        fn sampled(&self, sample: DiagnosticsSample) {
            self.samples.lock().unwrap().push(sample);
        }
        fn ask_main(&self, beat: u64) {
            self.asked.store(beat, Relaxed);
        }
    }

    #[test]
    fn records() {
        let dir = tempfile::tempdir().unwrap();
        let folder = || dir.path().to_string_lossy().to_string();
        for i in 0..20 {
            fs::write(dir.path().join(format!("old-{i}.log")), "old").unwrap();
        }
        let host = Arc::new(Host::default());
        let recorder = DiagnosticsRecorder::start(folder(), vec!["app: test".into()], host.clone()).unwrap();
        assert_eq!(files(dir.path()).len(), 15); // the newest old ones and this one
        recorder.event("tool.visible".into(), "ports".into());
        let busy = Instant::now();
        while busy.elapsed() < Duration::from_millis(2400) {
            recorder.main_answered(host.asked.load(Relaxed)); // keeps this thread busy, too
        }
        recorder.stop();
        recorder.event("late".into(), "ignored".into());
        recorder.stop();
        let log = fs::read_to_string(recorder.path()).unwrap();
        assert!(log.contains("app: test\n") && log.contains("[EVENT] tool.visible: ports") && !log.contains("late"), "{log}");
        assert!(log.contains("[SAMPLE] app cpu=") && log.contains("busy threads:") && !log.contains("[HANG] main thread has"), "{log}");
        assert!(log.trim_end().ends_with("==="));
        let first = host.samples.lock().unwrap()[0].clone();
        assert!(first.app_memory_mb > 1.0 && first.app_cpu > 20.0, "{first:?}");

        assert!(diagnostics_size(folder()) > 42);
        clear_diagnostics(folder(), Some(recorder.path()));
        assert_eq!(files(dir.path()).len(), 1);
        assert_eq!(diagnostics_text(recorder.path()), Some(log));
        fs::write(recorder.path(), format!("first\n{}last\n", "é line\n".repeat(150_000))).unwrap();
        let short = diagnostics_text(recorder.path()).unwrap();
        assert!(short.len() < 900_000 && short.starts_with("first\n") && short.ends_with("last\n") && short.contains("left out"));
    }
}
