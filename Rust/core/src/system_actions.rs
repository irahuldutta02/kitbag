//! System commands for the launcher, run through macOS's own tools.

use std::{path::Path, process::Command};

use crate::png_palette::FileError;

#[derive(Clone, Copy, Debug, uniffi::Enum)]
pub enum SystemAction {
    Sleep,
    SleepDisplays,
    ScreenSaver,
    ToggleDarkMode,
    ToggleMute,
    EmptyTrash,
    LogOut,
    Restart,
    ShutDown,
}

fn command(action: SystemAction) -> (&'static str, &'static [&'static str]) {
    use SystemAction::*;
    const SCRIPT: &str = "/usr/bin/osascript";
    match action {
        Sleep => ("/usr/bin/pmset", &["sleepnow"]),
        SleepDisplays => ("/usr/bin/pmset", &["displaysleepnow"]),
        ScreenSaver => ("/usr/bin/open", &["-a", "ScreenSaverEngine"]),
        ToggleDarkMode => (
            SCRIPT,
            &["-e", "tell application \"System Events\" to tell appearance preferences to set dark mode to not dark mode"],
        ),
        ToggleMute => (SCRIPT, &["-e", "set volume output muted (not (output muted of (get volume settings)))"]),
        EmptyTrash => (SCRIPT, &["-e", "tell application \"Finder\" to empty trash"]),
        // These three make macOS ask first, with its own dialog.
        LogOut => (SCRIPT, &["-e", "tell application \"loginwindow\" to «event aevtlogo»"]),
        Restart => (SCRIPT, &["-e", "tell application \"loginwindow\" to «event aevtrrst»"]),
        ShutDown => (SCRIPT, &["-e", "tell application \"loginwindow\" to «event aevtrsdn»"]),
    }
}

/// Waits for the command to finish, so call it away from the main thread.
#[uniffi::export]
pub fn run_system_action(action: SystemAction) -> Result<(), FileError> {
    let (program, args) = command(action);
    let failed = |message: String| FileError::Failed { message };
    let out = Command::new(program).args(args).output().map_err(|e| failed(e.to_string()))?;
    if out.status.success() {
        return Ok(());
    }
    Err(failed(String::from_utf8_lossy(&out.stderr).trim().to_string()))
}

/// The folder open in the Finder's front window. `None` if there is no window, it shows the desktop or
/// no real folder, such as Recents, or Kitbag may not ask the Finder.
#[uniffi::export]
pub fn finder_folder() -> Option<String> {
    const ASK: &str = "with timeout of 3 seconds
tell application \"Finder\"
if exists Finder window 1 then return POSIX path of (target of Finder window 1 as alias)
end tell
end timeout";
    let out = Command::new("/usr/bin/osascript").args(["-e", ASK]).output().ok()?;
    let desktop = std::env::var("HOME").map(|home| format!("{home}/Desktop")).ok();
    folder(&String::from_utf8_lossy(&out.stdout)).filter(|f| Some(f) != desktop.as_ref())
}

/// The files and folders selected in the Finder, on the desktop too. Empty if nothing is, or Kitbag
/// may not ask the Finder.
#[uniffi::export]
pub fn finder_selection() -> Vec<String> {
    // Separated by NUL, the one character a file name can't hold.
    const ASK: &str = "with timeout of 3 seconds
set out to \"\"
tell application \"Finder\" to set chosen to selection as alias list
repeat with f in chosen
set out to out & POSIX path of f & character id 0
end repeat
return out
end timeout";
    let Ok(out) = Command::new("/usr/bin/osascript").args(["-e", ASK]).output() else {
        return Vec::new();
    };
    String::from_utf8_lossy(&out.stdout).split('\0').filter(|p| p.starts_with('/')).map(Into::into).collect()
}

/// The answer without the line break and the closing slash, if it is a folder.
fn folder(answer: &str) -> Option<String> {
    let path = answer.strip_suffix('\n').unwrap_or(answer);
    let path = if path.len() > 1 { path.strip_suffix('/').unwrap_or(path) } else { path };
    (path.starts_with('/') && Path::new(path).is_dir()).then(|| path.into())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reads_the_finders_answer() {
        let dir = tempfile::tempdir().unwrap();
        let odd = dir.path().join("a b\u{e9} ");
        std::fs::create_dir(&odd).unwrap();
        let odd = odd.to_string_lossy().to_string();
        assert_eq!(folder(&format!("{odd}/\n")), Some(odd));
        assert_eq!(folder("/\n").as_deref(), Some("/"));
        assert_eq!((folder(""), folder("\n"), folder("/no/such/folder/\n")), (None, None, None));
    }
}
