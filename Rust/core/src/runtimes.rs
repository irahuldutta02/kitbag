//! Versions of Node.js (with nvm) and Python (with pyenv).

use std::{collections::BTreeMap, collections::HashMap, fs, io::Write, path::PathBuf, sync::LazyLock};

use regex_lite::Regex;

use crate::{
    files::{failed, write_whole},
    png_palette::FileError,
    shell::{CommandInput, CommandResult, Listener, brew_path, first_program, home, say, stream},
};

#[derive(Clone, Copy, Debug, PartialEq, uniffi::Enum)]
pub enum Runtime {
    Node,
    Python,
}

#[derive(Debug, Default, uniffi::Record)]
pub struct RuntimeState {
    /// Whether nvm or pyenv is here.
    pub installed: bool,
    /// Oldest first. `None` if the manager couldn't say.
    pub versions: Option<Vec<String>>,
    pub default_version: Option<String>,
    /// False if the manager couldn't say what the default is.
    pub default_known: bool,
}

#[derive(Clone, uniffi::Enum)]
pub enum RuntimeAction {
    InstallManager,
    /// With every version it installed.
    RemoveManager,
    Install { version: String },
    Remove { version: String },
    MakeDefault { version: String },
}

fn nvm_folder() -> PathBuf {
    home().join(".nvm")
}

fn pyenv_folder() -> PathBuf {
    home().join(".pyenv")
}

fn nvm_script() -> Option<String> {
    let places =
        [nvm_folder().join("nvm.sh"), "/opt/homebrew/opt/nvm/nvm.sh".into(), "/usr/local/opt/nvm/nvm.sh".into()];
    places.iter().find(|p| p.exists()).map(|p| p.to_string_lossy().into())
}

fn pyenv_program() -> Option<String> {
    first_program(["/opt/homebrew/bin/pyenv".into(), "/usr/local/bin/pyenv".into(), pyenv_folder().join("bin/pyenv")])
}

/// Runs a script in bash. Values go in as arguments ($1, $2…), never pasted into the script.
fn bash(script: &str, args: &[&str], listener: &Listener) -> Option<CommandResult> {
    let env = HashMap::from([
        ("PATH".into(), "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin".into()),
        ("NVM_DIR".into(), nvm_folder().to_string_lossy().into()),
        ("PYENV_ROOT".into(), pyenv_folder().to_string_lossy().into()),
        ("NONINTERACTIVE".into(), "1".into()),
    ]);
    stream("/bin/bash", &[&["-c", script, "bash"], args].concat(), &env, CommandInput::Nothing, None, listener)
}

fn nvm(args: &[&str], listener: &Listener) -> Option<CommandResult> {
    let script = nvm_script()?;
    say(listener, format!("$ nvm {}\n", args.join(" ")));
    let run = r#"mkdir -p "$NVM_DIR"; nvm_sh="$1"; shift; args=("$@"); set --; . "$nvm_sh" >/dev/null 2>&1; nvm "${args[@]}""#;
    bash(run, &[&[script.as_str()], args].concat(), listener)
}

fn pyenv(args: &[&str], listener: &Listener) -> Option<CommandResult> {
    let program = pyenv_program()?;
    say(listener, format!("$ pyenv {}\n", args.join(" ")));
    bash(r#""$@""#, &[&[program.as_str()], args].concat(), listener)
}

#[uniffi::export]
pub fn runtime_state(runtime: Runtime) -> RuntimeState {
    match runtime {
        Runtime::Node if nvm_script().is_some() => {
            let folder = fs::read_dir(nvm_folder().join("versions/node"));
            let names = folder.into_iter().flatten().flatten().filter_map(|e| e.file_name().into_string().ok());
            let default = nvm(&["version", "default"], &None).filter(CommandResult::ok);
            RuntimeState {
                installed: true,
                versions: Some(sorted(names.filter(|n| is_version(n)).collect())),
                default_version: default.and_then(|r| node_default(&r.output)),
                default_known: true,
            }
        }
        Runtime::Python if pyenv_program().is_some() => {
            let versions = pyenv(&["versions", "--bare"], &None).filter(CommandResult::ok);
            let default = pyenv(&["global"], &None).filter(CommandResult::ok);
            let listed = |r: CommandResult| {
                sorted(r.output.lines().map(str::trim).filter(|l| is_version(l)).map(Into::into).collect())
            };
            RuntimeState {
                installed: true,
                versions: versions.map(listed),
                default_known: default.is_some(),
                default_version: default
                    .and_then(|r| r.output.lines().next().map(|l| l.trim().to_string()))
                    .filter(|v| !v.is_empty() && v != "system"),
            }
        }
        _ => RuntimeState::default(),
    }
}

/// Versions worth offering (a network request). `None` if they couldn't be fetched.
#[uniffi::export]
pub fn available_runtimes(runtime: Runtime) -> Option<Vec<String>> {
    match runtime {
        Runtime::Node => {
            nvm(&["ls-remote", "--lts", "--no-colors"], &None).filter(CommandResult::ok).map(|r| node_available(&r.output))
        }
        Runtime::Python => pyenv(&["install", "--list"], &None).filter(CommandResult::ok).map(|r| python_available(&r.output)),
    }
}

/// Does it, showing the output. The result is the manager's own; `None` if it couldn't be run.
#[uniffi::export]
pub fn run_runtime_action(runtime: Runtime, action: RuntimeAction, listener: Listener) -> Option<CommandResult> {
    use Runtime::{Node, Python};
    use RuntimeAction::{Install, InstallManager, MakeDefault, Remove, RemoveManager};
    match (runtime, &action) {
        (Node, InstallManager) => {
            say(&listener, "$ install nvm\n");
            // PROFILE=/dev/null: don't edit the shell startup files.
            let url = "https://raw.githubusercontent.com/nvm-sh/nvm/v0.40.3/install.sh";
            let r = bash("set -o pipefail; curl -fsSL \"$1\" | PROFILE=/dev/null bash", &[url], &listener)?;
            set_up_shell_after(r, runtime, &listener)
        }
        (Python, InstallManager) => {
            let r = if let Some(brew) = brew_path() {
                say(&listener, "$ brew install pyenv\n");
                bash(r#""$1" install pyenv"#, &[&brew], &listener)?
            } else {
                say(&listener, "$ install pyenv\n");
                bash("set -o pipefail; curl -fsSL https://pyenv.run | bash", &[], &listener)?
            };
            set_up_shell_after(r, runtime, &listener)
        }
        (_, RemoveManager) => Some(remove_manager(runtime, &listener)),
        (Node, Install { version }) if is_version(version) || version == "node" => nvm(&["install", version], &listener),
        (Python, Install { version }) if is_version(version) => pyenv(&["install", "-s", version], &listener),
        (Node, Remove { version }) if is_version(version) => nvm(&["uninstall", version], &listener),
        (Python, Remove { version }) if is_version(version) => pyenv(&["uninstall", "-f", version], &listener),
        (_, MakeDefault { version }) if is_version(version) || version == "node" => {
            let r = match runtime {
                Node => nvm(&["alias", "default", version], &listener)?,
                Python => pyenv(&["global", version], &listener)?,
            };
            // Also covers managers that weren't installed by Kitbag.
            set_up_shell_after(r, runtime, &listener)
        }
        _ => None,
    }
}

fn remove_manager(runtime: Runtime, listener: &Listener) -> CommandResult {
    let brewed = match runtime {
        Runtime::Node => ["/opt/homebrew/opt/nvm", "/usr/local/opt/nvm"].iter().any(|p| fs::exists(p).unwrap_or(false)),
        Runtime::Python => pyenv_program().is_some_and(|p| !p.contains("/.pyenv/")),
    };
    let (folder, name) = match runtime {
        Runtime::Node => (nvm_folder(), "nvm"),
        Runtime::Python => (pyenv_folder(), "pyenv"),
    };
    let mut problems = Vec::new();
    say(listener, format!("$ remove {}\n", folder.display()));
    if let Err(e) = fs::remove_dir_all(&folder).or_else(missing_is_fine) {
        problems.push(e.to_string());
    }
    if let Some(brew) = brew_path().filter(|_| brewed)
        && !bash(r#""$1" uninstall "$2""#, &[&brew, name], listener).is_some_and(|r| r.ok())
    {
        problems.push(format!("Homebrew couldn't uninstall {name}."));
    }
    if let Err(e) = remove_shell_setup(&home().join(".zshrc"), name) {
        problems.push(e.to_string());
    }
    let output = problems.join("\n");
    if !output.is_empty() {
        say(listener, format!("{output}\n"));
    }
    CommandResult { status: i32::from(!output.is_empty()), output }
}

fn missing_is_fine(e: std::io::Error) -> std::io::Result<()> {
    if e.kind() == std::io::ErrorKind::NotFound { Ok(()) } else { Err(e) }
}

// Shell setup

fn set_up_shell_after(result: CommandResult, runtime: Runtime, listener: &Listener) -> Option<CommandResult> {
    if result.ok() {
        let (name, existing, lines) = match runtime {
            Runtime::Node => ("nvm", "NVM_DIR", NVM_SETUP),
            Runtime::Python => ("pyenv", "pyenv init", PYENV_SETUP),
        };
        let note = match add_shell_setup(&home().join(".zshrc"), name, existing, lines) {
            Ok(true) => format!("Added {name} setup to ~/.zshrc\n"),
            Ok(false) => format!("~/.zshrc already set up for {name}\n"),
            Err(e) => format!("Couldn't change ~/.zshrc: {e}\n"),
        };
        say(listener, note);
    }
    Some(result)
}

const NVM_SETUP: &str = r#"export NVM_DIR="$HOME/.nvm"
[ -s "$NVM_DIR/nvm.sh" ] && \. "$NVM_DIR/nvm.sh"
[ -s "$NVM_DIR/bash_completion" ] && \. "$NVM_DIR/bash_completion""#;
const PYENV_SETUP: &str = r#"export PYENV_ROOT="$HOME/.pyenv"
[ -d "$PYENV_ROOT/bin" ] && export PATH="$PYENV_ROOT/bin:$PATH"
command -v pyenv >/dev/null 2>&1 && eval "$(pyenv init - zsh)""#;

/// Adds the manager's startup lines, once, between markers. Left alone when the file already sets
/// it up by hand. True if they were added.
fn add_shell_setup(file: &PathBuf, name: &str, existing: &str, lines: &str) -> std::io::Result<bool> {
    let now = fs::read(file).or_else(|e| missing_is_fine(e).map(|()| Vec::new()))?;
    let now = String::from_utf8_lossy(&now);
    if now.contains(&format!("Kitbag {name}")) || now.contains(existing) {
        return Ok(false);
    }
    let mut out = fs::OpenOptions::new().append(true).create(true).open(file)?;
    write!(out, "\n# >>> Kitbag {name} >>>\n{lines}\n# <<< Kitbag {name} <<<\n")?;
    Ok(true)
}

fn remove_shell_setup(file: &PathBuf, name: &str) -> Result<(), FileError> {
    let Ok(now) = fs::read(file) else { return Ok(()) };
    let (start, end) = (format!("# >>> Kitbag {name} >>>"), format!("# <<< Kitbag {name} <<<"));
    let has = |line: &[u8], marker: &str| line.windows(marker.len()).any(|w| w == marker.as_bytes());
    // Without its end marker there is no telling how much is ours.
    if !now.split(|b| *b == b'\n').any(|l| has(l, &end)) {
        return Ok(());
    }
    let mut inside = false;
    let kept: Vec<u8> = now
        .split_inclusive(|b| *b == b'\n')
        .filter(|line| {
            inside |= has(line, &start);
            let drop = inside;
            inside &= !has(line, &end);
            !drop
        })
        .flatten()
        .copied()
        .collect();
    if kept == now { Ok(()) } else { write_whole(file, &kept, None).map_err(failed) }
}

// Version numbers

/// A number like 20.11 or v20.11.0.
#[uniffi::export]
pub fn is_runtime_version(text: String) -> bool {
    is_version(&text)
}

fn is_version(text: &str) -> bool {
    static VERSION: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"^v?\d+(\.\d+){1,3}$").unwrap());
    VERSION.is_match(text)
}

fn key(version: &str) -> Vec<u64> {
    version.trim_start_matches('v').split('.').map(|p| p.parse().unwrap_or(0)).collect()
}

/// For comparing, 3.12 is 3.12.0.
fn order(version: &str) -> Vec<u64> {
    let mut k = key(version);
    k.resize(4, 0);
    k
}

fn sorted(mut versions: Vec<String>) -> Vec<String> {
    versions.sort_by_cached_key(|v| order(v));
    versions
}

/// The installed version a typed one stands for: "3.12" is the newest 3.12.x and "node" the newest
/// of all. Managers want the full number for a default.
#[uniffi::export]
pub fn matching_runtime(installed: Vec<String>, typed: String) -> Option<String> {
    if typed == "node" {
        return installed.last().cloned();
    }
    let want = key(&typed);
    let same = installed.iter().find(|v| key(v) == want);
    same.or_else(|| installed.iter().rfind(|v| key(v).starts_with(&want))).cloned()
}

/// Whether exactly this full version number is there.
#[uniffi::export]
pub fn has_runtime(installed: Vec<String>, version: String) -> bool {
    let want = key(&version);
    want.len() == 3 && installed.iter().any(|v| key(v) == want)
}

/// Whether the manager said that there is no such version.
#[uniffi::export]
pub fn is_unknown_runtime(output: String) -> bool {
    let text = output.to_lowercase();
    text.contains("not found") || text.contains("n/a")
}

/// `nvm version default` prints "v20.11.0", or "N/A" when there is none.
fn node_default(output: &str) -> Option<String> {
    output.lines().map(str::trim).rfind(|l| is_version(l)).map(Into::into)
}

/// The newest of each line, newest line first.
fn newest_of_each<'a>(versions: impl Iterator<Item = &'a str>, line: usize, limit: usize) -> Vec<String> {
    let mut latest: BTreeMap<Vec<u64>, &str> = BTreeMap::new();
    for v in versions {
        let best = latest.entry(key(v)[..line].to_vec()).or_insert(v);
        if order(v) > order(best) {
            *best = v;
        }
    }
    latest.into_values().rev().take(limit).map(Into::into).collect()
}

/// "node" (the latest release), then the newest of each long-term line.
fn node_available(output: &str) -> Vec<String> {
    static VERSION: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"v\d+\.\d+\.\d+").unwrap());
    let found = output.lines().filter_map(|l| VERSION.find(l)).map(|m| m.as_str());
    [vec!["node".into()], newest_of_each(found, 1, 6)].concat()
}

/// The newest of each 3.x line, final releases only.
fn python_available(output: &str) -> Vec<String> {
    static VERSION: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"^3\.\d+\.\d+$").unwrap());
    newest_of_each(output.lines().map(str::trim).filter(|l| VERSION.is_match(l)), 2, 8)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn list(v: &[&str]) -> Vec<String> {
        v.iter().map(|&s| s.into()).collect()
    }

    #[test]
    fn orders_and_matches_versions() {
        assert_eq!(sorted(list(&["v20.9.0", "v18.20.1", "v20.11.0"])), ["v18.20.1", "v20.9.0", "v20.11.0"]);
        assert!(!is_version("20; rm -rf /") && !is_version("20") && is_version("v20.1.0"));
        let have = list(&["3.11.2", "3.12.1", "3.12.4"]);
        assert_eq!(matching_runtime(have.clone(), "3.12".into()).as_deref(), Some("3.12.4"));
        assert_eq!(matching_runtime(have.clone(), "v3.12.1".into()).as_deref(), Some("3.12.1"));
        assert_eq!(matching_runtime(have.clone(), "node".into()).as_deref(), Some("3.12.4"));
        assert_eq!(matching_runtime(have.clone(), "3.9".into()), None);
        assert!(has_runtime(have.clone(), "3.12.1".into()) && !has_runtime(have, "3.12".into()));
    }

    #[test]
    fn reads_the_managers_lists() {
        assert_eq!(node_default("v20.11.0\n").as_deref(), Some("v20.11.0"));
        assert_eq!(node_default("N/A\n"), None);
        let node = "       v18.19.0   (LTS: Hydrogen)\n       v18.20.1   (Latest LTS: Hydrogen)\n->     v20.11.0   (Latest LTS: Iron)\n";
        assert_eq!(node_available(node), ["node", "v20.11.0", "v18.20.1"]);
        let python = "Available versions:\n  2.7.18\n  3.11.8\n  3.12.1\n  3.12.2\n  3.13-dev\n  pypy3.10-7.3.15\n";
        assert_eq!(python_available(python), ["3.12.2", "3.11.8"]);
        assert!(is_unknown_runtime("pyenv: definition not found: 3.99.9".into()));
        assert!(is_unknown_runtime("Version '99.1.1' not found - try `nvm ls-remote`".into()));
    }

    #[test]
    fn shell_setup_is_added_once_and_removed_cleanly() {
        let dir = tempfile::tempdir().unwrap();
        let file = dir.path().join(".zshrc");
        let mine = b"export A=1 # \xff\n";
        fs::write(&file, mine).unwrap();
        assert!(add_shell_setup(&file, "nvm", "NVM_DIR", NVM_SETUP).unwrap());
        assert!(!add_shell_setup(&file, "nvm", "NVM_DIR", NVM_SETUP).unwrap());
        assert!(add_shell_setup(&file, "pyenv", "pyenv init", PYENV_SETUP).unwrap());
        remove_shell_setup(&file, "nvm").unwrap();
        remove_shell_setup(&file, "pyenv").unwrap();
        assert_eq!(fs::read(&file).unwrap(), [&mine[..], b"\n\n"].concat());
        let broken = "# >>> Kitbag nvm >>>\nmine\n";
        fs::write(&file, broken).unwrap();
        remove_shell_setup(&file, "nvm").unwrap();
        assert_eq!(fs::read_to_string(&file).unwrap(), broken);
    }

    #[test]
    fn scripts_get_arguments_whole() {
        let r = bash(r#"set -- "$1"; args=("$@"); printf '%s|' "${args[@]}""#, &["a b; echo no"], &None).unwrap();
        assert_eq!(r.output, "a b; echo no|");
    }
}
