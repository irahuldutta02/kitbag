//! Which programs listen on which ports, what to call them, and stopping them.

use std::{
    collections::{HashMap, HashSet},
    process::Command,
};

use crate::processes::start_time;

#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct OpenPort {
    pub port: u32,
    pub pid: i32,
    pub command: String,
    pub address: String,
}

#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct PortLabel {
    pub title: String,
    pub detail: String,
}

fn run(program: &str, args: &[&str]) -> Option<String> {
    let out = Command::new(program).args(args).output().ok()?;
    Some(String::from_utf8_lossy(&out.stdout).into_owned())
}

/// `None` if the list couldn't be read. Slow, like `port_labels`: call it away from the main thread.
#[uniffi::export]
pub fn open_ports() -> Option<Vec<OpenPort>> {
    // lsof fails when nothing is listening; that is not an error.
    run("/usr/sbin/lsof", &["-nP", "-iTCP", "-sTCP:LISTEN", "-F", "pcn"]).map(parse_ports)
}

/// Reads `lsof -F pcn` output. A process listening on IPv4 and IPv6 shows up once per port.
#[uniffi::export]
pub fn parse_ports(text: String) -> Vec<OpenPort> {
    let mut out: Vec<OpenPort> = Vec::new();
    let mut seen = HashSet::new();
    let (mut pid, mut command) = (0, "");
    for line in text.lines() {
        let Some(tag) = line.chars().next() else { continue };
        let value = &line[tag.len_utf8()..];
        match tag {
            'p' => pid = value.parse().unwrap_or(0),
            'c' => command = value,
            'n' if pid > 0 => {
                let Some((address, port)) = value.rsplit_once(':') else { continue };
                let Ok(port) = port.parse() else { continue };
                if seen.insert((port, pid)) {
                    out.push(OpenPort { port, pid, command: command.into(), address: address.into() });
                }
            }
            _ => {}
        }
    }
    out.sort_by_key(|p| (p.port, p.pid));
    out
}

/// Reads each process's command line and working folder, so a row can say "kitbag-web" and
/// "node vite dev" instead of just "node". `names` is what to fall back on.
#[uniffi::export]
pub fn port_labels(names: HashMap<i32, String>) -> HashMap<i32, PortLabel> {
    if names.is_empty() {
        return HashMap::new();
    }
    let list = names.keys().map(i32::to_string).collect::<Vec<_>>().join(",");
    let args = run("/bin/ps", &["-o", "pid=,args=", "-p", &list]).unwrap_or_default();
    let args: HashMap<i32, &str> = args
        .lines()
        .filter_map(|l| l.trim().split_once(' '))
        .filter_map(|(pid, rest)| Some((pid.parse().ok()?, rest.trim())))
        .collect();
    let folders = run("/usr/sbin/lsof", &["-a", "-d", "cwd", "-Fpn", "-p", &list]).unwrap_or_default();
    let mut cwd: HashMap<i32, &str> = HashMap::new();
    let mut pid = 0;
    for line in folders.lines() {
        if let Some(v) = line.strip_prefix('p') {
            pid = v.parse().unwrap_or(0);
        } else if let Some(v) = line.strip_prefix('n') {
            cwd.insert(pid, v);
        }
    }
    names
        .into_iter()
        .map(|(pid, name)| {
            let folder = cwd.get(&pid).map(|c| c.to_string());
            (pid, describe_process(args.get(&pid).unwrap_or(&"").to_string(), folder, name))
        })
        .collect()
}

const RUNTIMES: &[&str] = &[
    "node", "nodejs", "python", "ruby", "java", "deno", "bun", "php", "perl", "npm", "npx", "pnpm", "yarn", "uvicorn",
    "gunicorn", "next", "vite", "tsx", "ts-node", "nodemon", "go", "dotnet",
];

fn file_name(path: &str) -> &str {
    path.trim_end_matches('/').rsplit('/').next().unwrap_or(path)
}

/// Turns a command line into a readable name. Apps use their bundle name; scripts and servers use
/// the project folder they run in; anything else uses the program name.
#[uniffi::export]
pub fn describe_process(args: String, cwd: Option<String>, fallback: String) -> PortLabel {
    if args.is_empty() {
        return PortLabel { title: fallback.clone(), detail: fallback };
    }
    // The path can contain spaces inside an .app bundle ("Docker Desktop.app/...").
    if let Some((app, rest)) = args.split_once(".app/") {
        let program = rest.split(' ').next().unwrap_or("");
        return PortLabel { title: file_name(app).into(), detail: file_name(program).into() };
    }
    let words: Vec<&str> = args.split_whitespace().map(|w| if w.contains('/') { file_name(w) } else { w }).collect();
    let program = words.first().copied().unwrap_or(&fallback).to_string();
    let mut detail = words.join(" ");
    if detail.chars().count() > 56 {
        detail = detail.chars().take(55).collect::<String>() + "…";
    }
    let lower = program.to_lowercase();
    let is_runtime = RUNTIMES.iter().any(|r| {
        lower.strip_prefix(r).is_some_and(|rest| rest.is_empty() || rest.starts_with('3') || rest.starts_with('-'))
    });
    let home = std::env::var("HOME").unwrap_or_default();
    let system = ["/usr", "/System", "/Library", "/private", "/opt/homebrew/Cellar"];
    let project = cwd.filter(|c| is_runtime && c != "/" && *c != home && !system.iter().any(|s| c.starts_with(s)));
    PortLabel { title: project.map_or(program, |c| file_name(&c).into()), detail }
}

#[derive(Clone, Copy, uniffi::Record)]
pub struct StoppedProcess {
    pub pid: i32,
    /// True if macOS didn't allow it.
    pub denied: bool,
    /// When it started, to tell it from a later process with the same number.
    pub started: Option<u64>,
}

/// Asks processes to quit. Leaves out any that were already gone, this one, and the system's first.
#[uniffi::export]
pub fn ask_to_quit(pids: Vec<i32>) -> Vec<StoppedProcess> {
    let unique: HashSet<i32> = pids.into_iter().collect();
    unique
        .into_iter()
        .filter(|p| *p > 1 && *p != std::process::id() as i32)
        .filter_map(|pid| {
            let started = start_time(pid);
            // SAFETY: plain system call with a positive process number.
            let denied = unsafe { libc::kill(pid, libc::SIGTERM) } != 0;
            let gone = denied && std::io::Error::last_os_error().raw_os_error() == Some(libc::ESRCH);
            (!gone).then_some(StoppedProcess { pid, denied, started })
        })
        .collect()
}

/// Stops the ones that didn't quit. A number reused by another process in the meantime is left alone.
#[uniffi::export]
pub fn force_quit(processes: Vec<StoppedProcess>) {
    for p in processes.iter().filter(|p| !p.denied && p.pid > 1) {
        if p.started.is_some() && start_time(p.pid) == p.started {
            // SAFETY: as above.
            unsafe { libc::kill(p.pid, libc::SIGKILL) };
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn finds_a_port_this_process_opened() {
        let server = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let port = u32::from(server.local_addr().unwrap().port());
        let all = open_ports().unwrap();
        let mine = all.iter().find(|p| p.port == port).expect("the open port");
        assert_eq!((mine.pid, mine.address.as_str()), (std::process::id() as i32, "127.0.0.1"));
        let labels = port_labels(HashMap::from([(mine.pid, "x".into())]));
        assert!(labels[&mine.pid].title.starts_with("kitbag_core"));
    }

    #[test]
    fn stops_only_the_same_process() {
        let mut child = Command::new("/bin/sleep").arg("60").spawn().unwrap();
        let pid = child.id() as i32;
        let real = StoppedProcess { pid, denied: false, started: start_time(pid) };
        force_quit(vec![StoppedProcess { started: Some(1), ..real }]);
        assert!(child.try_wait().unwrap().is_none(), "a different process must be left alone");
        assert_eq!(ask_to_quit(vec![pid, pid, 0, 1, -1, std::process::id() as i32]).len(), 1);
        assert!(!child.wait().unwrap().success());
        assert!(ask_to_quit(vec![pid]).is_empty());
    }
}
