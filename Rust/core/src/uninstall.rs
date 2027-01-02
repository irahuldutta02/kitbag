//! Removing an app together with the files it left around the Mac. Nothing is deleted here: what is
//! picked goes to the Trash: through the Finder, or as an administrator for what belongs to the system.
//!
//! Files are matched by the app's bundle id, or by its exact name in folders where apps use names.
//! A file that could belong to another installed app is never listed: missing one is harmless,
//! taking the wrong one is not.

use std::{
    collections::HashSet,
    fs,
    path::{Path, PathBuf},
    process::Command,
};

use plist::{Dictionary, Value};
use walkdir::WalkDir;

use crate::png_palette::FileError;

#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct InstalledApp {
    pub path: String,
    pub name: String,
    pub bundle_id: String,
    pub version: String,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Enum)]
pub enum AppFileKind {
    App,
    Data,
    Settings,
    Cache,
    Logs,
    /// Starts something in the background.
    Startup,
}

#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct AppFile {
    pub path: String,
    pub kind: AppFileKind,
    /// `None` for another app's private container: looking inside makes macOS ask for access.
    pub size: Option<u64>,
    /// Belongs to the system, so moving it takes an administrator's password.
    pub needs_password: bool,
}

/// Apps in the Applications folders that can be removed, by name. Apple's built-in ones can't be.
#[uniffi::export]
pub fn installed_apps(home: String, except: String) -> Vec<InstalledApp> {
    let mut apps = all_apps(&[PathBuf::from("/Applications"), Path::new(&home).join("Applications")]);
    apps.retain(|a| a.bundle_id != except && a.bundle_id != "com.apple.Safari");
    apps.sort_by_key(|a| a.name.to_lowercase());
    apps
}

/// The app itself, then everything found that is surely its own.
#[uniffi::export]
pub fn app_files(app: String, home: String) -> Result<Vec<AppFile>, FileError> {
    let roots = [PathBuf::from("/Applications"), Path::new(&home).join("Applications")];
    find_files(Path::new(&app), Path::new(&home), Path::new("/"), &all_apps(&roots))
}

/// How much room a file or folder takes on the disk.
#[uniffi::export]
pub fn disk_size(path: String) -> u64 {
    size_of(Path::new(&path))
}

/// Moves these to the Trash and returns the ones that are still there. The Finder does it, so that
/// "Put Back" works, except for what belongs to the system: asked by another app, the Finder can
/// leave that where it is and report no error.
#[uniffi::export]
pub fn trash_app_files(files: Vec<String>) -> Result<Vec<String>, FileError> {
    let here = |p: &String| fs::symlink_metadata(p).is_ok();
    let files: Vec<String> = files.into_iter().filter(here).collect();
    for file in files.iter().filter(|f| f.ends_with(".plist") && f.contains("/LaunchAgents/")) {
        // Otherwise it keeps running until you log out. It may not be loaded, which is fine.
        let domain = format!("gui/{}", unsafe { libc::getuid() });
        let _ = Command::new("/bin/launchctl").args(["bootout", &domain, file]).output();
    }
    // The app first: if that is refused, its data stays too.
    let (apps, rest): (Vec<String>, Vec<String>) =
        files.iter().cloned().partition(|f| f.ends_with(".app") && !f.contains("/Library/"));
    // macOS guards these from other apps. Asked for one, the Finder puts up its own "you don't have
    // permission" box, so they go separately and quietly; what is refused is reported as left.
    let (guarded, rest): (Vec<String>, Vec<String>) = rest.into_iter().partition(|f| is_container(f));
    let locked = |f: &String| needs_password(Path::new(f));
    let (mut system, own_apps): (Vec<String>, Vec<String>) = apps.into_iter().partition(locked);
    let app_is_locked = !system.is_empty();
    let (locked_rest, own_rest): (Vec<String>, Vec<String>) = rest.into_iter().partition(locked);
    system.extend(locked_rest); // all at once, so the password is asked for once
    let mut steps = vec![(FINDER, own_apps), (FINDER, own_rest)];
    steps.insert(if app_is_locked { 0 } else { 1 }, (ADMIN, system));
    let mut moved = false;
    for (script, group) in steps {
        if group.is_empty() {
            continue;
        }
        let mut command = Command::new("/usr/bin/osascript");
        command.args(["-e", script]);
        if script == ADMIN {
            let trash = format!("{}/.Trash", std::env::var("HOME").unwrap_or_default());
            command.args([MOVE, &trash, &unsafe { libc::getuid() }.to_string()]);
        }
        let out = command.args(&group).output().map_err(|e| FileError::Failed { message: e.to_string() })?;
        let none_moved = group.iter().all(here);
        if !out.status.success() && none_moved {
            if moved {
                break; // the app is gone already, so show what is left
            }
            return Err(FileError::Failed { message: reason(&String::from_utf8_lossy(&out.stderr)) });
        }
        if group.iter().any(|f| f.ends_with(".app") && here(f)) {
            break;
        }
        moved |= !none_moved;
    }
    let app_stayed = files.iter().any(|f| f.ends_with(".app") && !f.contains("/Library/") && here(f));
    if !app_stayed && !guarded.is_empty() {
        // Comes with macOS 15. Without it they are left, and reported.
        let _ = Command::new("/usr/bin/trash").args(&guarded).output();
    }
    Ok(files.into_iter().filter(here).collect())
}

/// Another app's private folder.
fn is_container(path: &str) -> bool {
    path.contains("/Library/Containers/") || path.contains("/Library/Group Containers/")
}

/// Moving needs write access to the folder it is in, and to the thing itself if that is a folder.
fn needs_password(path: &Path) -> bool {
    let writable = |p: &Path| {
        std::ffi::CString::new(p.as_os_str().as_encoded_bytes())
            .is_ok_and(|p| unsafe { libc::access(p.as_ptr(), libc::W_OK) == 0 })
    };
    let is_folder = fs::symlink_metadata(path).is_ok_and(|m| m.is_dir());
    !path.parent().is_some_and(writable) || (is_folder && !writable(path))
}

/// The paths are passed as arguments, never put into the script, so no file name can change it.
const FINDER: &str = "on run paths
set found to {}
repeat with p in paths
set end of found to (POSIX file (p as text)) as alias
end repeat
with timeout of 600 seconds
tell application \"Finder\" to delete found
end timeout
end run";

/// Arguments: the shell script, then what it is given. Each is quoted for the shell.
const ADMIN: &str = "on run args
set command to \"/bin/sh -c \" & quoted form of (item 1 of args) & \" kitbag\"
repeat with a in rest of args
set command to command & \" \" & quoted form of (a as text)
end repeat
do shell script command with prompt \"Kitbag needs your permission to move this app to the Trash.\" with administrator privileges
end run";

/// Given the Trash, whose it is, and the files. Never replaces something that is in the Trash, and
/// hands over what it moved so that emptying the Trash doesn't ask for the password again.
const MOVE: &str = r#"trash=$1 owner=$2
shift 2
for file; do
  case $file in /Library/LaunchDaemons/*.plist) /bin/launchctl bootout system "$file" >/dev/null 2>&1 ;; esac
  name=${file##*/} end=
  case $name in ?*.*) end=.${name##*.} name=${name%.*} ;; esac
  to=$trash/$name$end n=2
  while [ -e "$to" ] || [ -L "$to" ]; do to="$trash/$name $n$end" n=$((n + 1)); done
  /bin/mv -n "$file" "$to" || exit 1
  /usr/sbin/chown -RhP "$owner" "$to" 2>/dev/null
done
exit 0"#;

fn reason(stderr: &str) -> String {
    if stderr.contains("-1743") {
        "Kitbag isn't allowed to use the Finder. Turn it on in System Settings ▸ Privacy & Security ▸ Automation.".into()
    } else if stderr.contains("-128") {
        "Cancelled. Nothing was removed.".into()
    } else if stderr.contains("Operation not permitted") {
        "macOS blocked this. Turn on Kitbag in System Settings ▸ Privacy & Security ▸ App Management, then try again.".into()
    } else {
        // "12:34: execution error: Finder got an error: …"
        let text = stderr.trim().rsplit("error: ").next().unwrap_or_default();
        if text.is_empty() { "The Finder couldn't move it to the Trash.".into() } else { text.into() }
    }
}

fn info(app: &Path) -> Option<Dictionary> {
    Value::from_file(app.join("Contents/Info.plist")).ok()?.into_dictionary()
}

fn text(d: &Dictionary, key: &str) -> String {
    d.get(key).and_then(Value::as_string).unwrap_or_default().trim().to_string()
}

fn stem(path: &Path) -> String {
    path.file_stem().unwrap_or_default().to_string_lossy().into()
}

fn all_apps(roots: &[PathBuf]) -> Vec<InstalledApp> {
    let mut out = Vec::new();
    for root in roots {
        let mut walk = WalkDir::new(root).min_depth(1).max_depth(3).into_iter();
        while let Some(entry) = walk.next() {
            let Ok(entry) = entry else { continue };
            let is_app = entry.path().extension().is_some_and(|e| e == "app");
            if entry.file_type().is_dir() && (is_app || entry.file_name().to_string_lossy().starts_with('.')) {
                walk.skip_current_dir();
            }
            // A link to an app elsewhere, like Safari's, isn't the app.
            if let Some(info) = (is_app && entry.file_type().is_dir()).then(|| info(entry.path())).flatten() {
                out.push(InstalledApp {
                    path: entry.path().to_string_lossy().into(),
                    name: stem(entry.path()),
                    bundle_id: text(&info, "CFBundleIdentifier"),
                    version: text(&info, "CFBundleShortVersionString"),
                });
            }
        }
    }
    out
}

fn size_of(path: &Path) -> u64 {
    use std::os::unix::fs::MetadataExt;
    WalkDir::new(path).into_iter().flatten().filter_map(|e| e.metadata().ok()).map(|m| m.blocks() * 512).sum()
}

/// What to look for, and what belongs to someone else.
struct Owner {
    id: String,
    names: HashSet<String>,
    /// Lowercase ids of the other installed apps.
    others: Vec<String>,
}

impl Owner {
    /// "com.maker.App", or something that starts with it such as "com.maker.App.helper".
    fn has_id(&self, text: &str) -> bool {
        let text = text.to_lowercase();
        let within = |id: &str| text == id || text.strip_prefix(id).is_some_and(|rest| rest.starts_with('.'));
        // "com.maker" alone is too wide to be the beginning of anything.
        let mine = text == self.id || (self.id.split('.').count() >= 3 && within(&self.id));
        // Another app's id may begin with this one: com.maker.App and com.maker.App.beta.
        mine && !self.others.iter().any(|o| o.len() > self.id.len() && within(o))
    }

    fn has_name(&self, text: &str) -> bool {
        self.names.contains(&text.to_lowercase())
    }
}

/// `root` is "/", except in tests.
fn find_files(app: &Path, home: &Path, root: &Path, installed: &[InstalledApp]) -> Result<Vec<AppFile>, FileError> {
    let bad = || FileError::Failed { message: format!("“{}” isn't an app that can be removed.", stem(app)) };
    let info = info(app).filter(|_| app.extension().is_some_and(|e| e == "app")).ok_or_else(bad)?;
    if app.starts_with(root.join("System")) {
        return Err(bad());
    }
    let path = app.to_string_lossy().to_string();
    let mut out = vec![AppFile {
        size: Some(size_of(app)),
        kind: AppFileKind::App,
        needs_password: needs_password(app),
        path: path.clone(),
    }];
    let id = text(&info, "CFBundleIdentifier").to_lowercase();
    // Compared without links: /tmp/A.app and /private/tmp/A.app are one app, not two copies.
    let real = |p: &Path| fs::canonicalize(p).unwrap_or_else(|_| p.to_path_buf());
    let this = real(app);
    let others: Vec<&InstalledApp> = installed.iter().filter(|a| real(Path::new(&a.path)) != this).collect();
    // With a second copy of the app around, the files are still in use.
    if id.is_empty() || others.iter().any(|o| o.bundle_id.to_lowercase() == id) {
        return Ok(out);
    }
    let taken: HashSet<String> = others.iter().map(|o| o.name.to_lowercase()).collect();
    let names = [stem(app), text(&info, "CFBundleName"), text(&info, "CFBundleDisplayName")];
    let owner = Owner {
        names: names
            .iter()
            .map(|n| n.to_lowercase())
            .filter(|n| n.chars().count() > 2 && !taken.contains(n) && !COMMON.contains(&n.as_str()))
            .collect(),
        others: others.iter().map(|o| o.bundle_id.to_lowercase()).filter(|o| !o.is_empty()).collect(),
        id,
    };
    for base in [home.join("Library"), root.join("Library")] {
        for &(folder, kind, by_name) in PLACES {
            for entry in fs::read_dir(base.join(folder)).into_iter().flatten().flatten() {
                let name = entry.file_name().to_string_lossy().to_string();
                if !matches(&owner, folder, &name, by_name) && !(kind == AppFileKind::Startup && starts(&entry.path(), app)) {
                    continue;
                }
                let private = folder.ends_with("Containers");
                out.push(AppFile {
                    size: (!private).then(|| size_of(&entry.path())),
                    path: entry.path().to_string_lossy().into(),
                    kind,
                    needs_password: needs_password(&entry.path()),
                });
            }
        }
    }
    out[1..].sort_by(|a, b| b.size.unwrap_or(u64::MAX).cmp(&a.size.unwrap_or(u64::MAX)).then_with(|| a.path.cmp(&b.path)));
    Ok(out)
}

/// Names that say nothing about whose folder it is.
const COMMON: &[&str] = &[
    "app", "apple", "applications", "backup", "cache", "caches", "crashreporter", "data", "default", "electron",
    "google", "helper", "install", "installer", "launcher", "library", "logs", "microsoft", "shared", "support",
    "sync", "system", "temp", "update", "updater", "user",
];

/// Folders inside Library, and whether apps use their name there as well as their id.
const PLACES: &[(&str, AppFileKind, bool)] = &[
    ("Application Support", AppFileKind::Data, true),
    ("Application Scripts", AppFileKind::Data, false),
    ("Containers", AppFileKind::Data, false),
    ("Group Containers", AppFileKind::Data, false),
    ("WebKit", AppFileKind::Data, false),
    ("HTTPStorages", AppFileKind::Data, false),
    ("Cookies", AppFileKind::Data, false),
    ("Saved Application State", AppFileKind::Settings, false),
    ("Preferences", AppFileKind::Settings, false),
    ("Preferences/ByHost", AppFileKind::Settings, false),
    ("Caches", AppFileKind::Cache, true),
    ("Logs", AppFileKind::Logs, true),
    ("LaunchAgents", AppFileKind::Startup, false),
    ("LaunchDaemons", AppFileKind::Startup, false),
    ("PrivilegedHelperTools", AppFileKind::Startup, false),
];

fn matches(owner: &Owner, folder: &str, file: &str, by_name: bool) -> bool {
    let bare = [".plist", ".savedState", ".binarycookies"].iter().find_map(|e| file.strip_suffix(e)).unwrap_or(file);
    if folder == "Group Containers" {
        // "group.com.maker.App", or the maker's ten-letter team code and then the id.
        let team = bare.split_once('.').filter(|(t, _)| t.len() == 10 && t.chars().all(|c| c.is_ascii_uppercase() || c.is_ascii_digit()));
        let rest = team.map(|(_, rest)| rest).unwrap_or(bare);
        return owner.has_id(rest.strip_prefix("group.").unwrap_or(rest));
    }
    owner.has_id(bare) || (by_name && owner.has_name(bare))
}

/// Whether a background item runs something inside the app.
fn starts(item: &Path, app: &Path) -> bool {
    let Some(d) = Value::from_file(item).ok().and_then(Value::into_dictionary) else { return false };
    let first = d.get("ProgramArguments").and_then(Value::as_array).and_then(|a| a.first()).and_then(Value::as_string);
    [d.get("Program").and_then(Value::as_string), first].iter().flatten().any(|p| Path::new(p).starts_with(app))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn write(path: &Path, text: &str) {
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        fs::write(path, text).unwrap();
    }

    fn make_app(root: &Path, name: &str, id: &str) -> PathBuf {
        let app = root.join(format!("Applications/{name}.app"));
        let plist = format!(
            "<?xml version=\"1.0\"?><plist version=\"1.0\"><dict><key>CFBundleIdentifier</key><string>{id}</string>\
             <key>CFBundleName</key><string>{name}</string><key>CFBundleShortVersionString</key><string>1.2</string></dict></plist>"
        );
        write(&app.join("Contents/Info.plist"), &plist);
        app
    }

    fn found(root: &Path, app: &Path) -> Vec<String> {
        let home = root.join("home");
        let files = find_files(app, &home, root, &all_apps(&[root.join("Applications")])).unwrap();
        let mut out: Vec<String> =
            files[1..].iter().map(|f| Path::new(&f.path).strip_prefix(root).unwrap().to_string_lossy().into()).collect();
        out.sort();
        out
    }

    #[test]
    fn finds_what_an_app_left_and_nothing_else() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        let app = make_app(root, "Notely", "com.maker.Notely");
        make_app(root, "Notely Beta", "com.maker.Notely.beta");
        make_app(root, "Other", "com.maker.Other");
        let mine = [
            "Library/Application Support/Notely/db",
            "Library/LaunchDaemons/com.maker.notely.helper.plist",
            "home/Library/Application Support/com.maker.Notely/x",
            "home/Library/Caches/Notely/x",
            "home/Library/Containers/com.maker.Notely.Widget/x",
            "home/Library/Group Containers/ABCDE12345.com.maker.Notely/x",
            "home/Library/Group Containers/group.com.maker.Notely/x",
            "home/Library/Preferences/com.maker.Notely.plist",
            "home/Library/Saved Application State/com.maker.Notely.savedState/x",
        ];
        for path in mine {
            write(&root.join(path), "x");
        }
        for path in [
            "home/Library/Application Support/Notely Beta/db",
            "home/Library/Application Support/Notely Pro/db",
            "home/Library/Caches/com.maker.Notely.beta/x",
            "home/Library/Caches/com.maker.NotelyX/x",
            "home/Library/Containers/Notely/x", // only ids are used there
            "home/Library/Preferences/com.maker.Other.plist",
            "home/Library/Preferences/com.maker.plist",
            "home/Documents/Notely/mine.txt",
        ] {
            write(&root.join(path), "x");
        }
        // Named after nothing in particular, but it starts the app.
        let agent = format!("<plist version=\"1.0\"><dict><key>Program</key><string>{}/Contents/MacOS/x</string></dict></plist>", app.display());
        write(&root.join("home/Library/LaunchAgents/autostart.plist"), &agent);
        let files = found(root, &app);
        assert_eq!(files.len(), mine.len() + 1, "{files:#?}");
        assert!(files.contains(&"home/Library/LaunchAgents/autostart.plist".to_string()));
        for path in mine {
            assert!(files.iter().any(|f| path.starts_with(f.as_str())), "{path}");
        }
    }

    #[test]
    fn leaves_shared_and_vague_things_alone() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        let app = make_app(root, "Google", "com.google");
        for path in ["Application Support/Google/x", "Caches/com.google.Chrome/x", "Preferences/com.google.plist"] {
            write(&root.join("home/Library").join(path), "x");
        }
        assert_eq!(found(root, &app), ["home/Library/Preferences/com.google.plist"]);
        // A second copy still needs the files.
        make_app(&root.join("Applications/Old"), "Google", "com.google");
        fs::rename(root.join("Applications/Old/Applications/Google.app"), root.join("Applications/Old/Google.app")).unwrap();
        assert!(found(root, &app).is_empty());
    }

    #[test]
    fn a_path_through_a_link_is_the_same_app() {
        let dir = tempfile::tempdir().unwrap();
        make_app(dir.path(), "Notely", "com.maker.Notely");
        write(&dir.path().join("home/Library/Caches/com.maker.Notely/x"), "x");
        let link = dir.path().join("link");
        std::os::unix::fs::symlink(dir.path(), &link).unwrap();
        assert_eq!(found(dir.path(), &link.join("Applications/Notely.app")), ["home/Library/Caches/com.maker.Notely"]);
    }

    #[test]
    fn refuses_what_is_not_a_removable_app() {
        let dir = tempfile::tempdir().unwrap();
        assert!(find_files(dir.path(), dir.path(), Path::new("/"), &[]).is_err());
        let built_in = Path::new("/System/Applications/Calculator.app");
        assert!(find_files(built_in, dir.path(), Path::new("/"), &[]).is_err());
    }

    #[test]
    fn explains_errors() {
        assert!(reason("1:2: execution error: Not authorized to send Apple events to Finder. (-1743)").contains("Automation"));
        assert_eq!(reason("1:2: execution error: Finder got an error: It is locked. (-45)"), "It is locked. (-45)");
    }

    #[test]
    fn knows_what_needs_a_password() {
        use std::os::unix::fs::PermissionsExt;
        let dir = tempfile::tempdir().unwrap();
        let (folder, file) = (dir.path().join("a"), dir.path().join("a/b"));
        write(&file, "x");
        assert!(!needs_password(&folder) && !needs_password(&file));
        fs::set_permissions(&folder, fs::Permissions::from_mode(0o555)).unwrap();
        assert!(needs_password(&folder) && needs_password(&file));
        fs::set_permissions(&folder, fs::Permissions::from_mode(0o755)).unwrap();
    }

    /// The part that runs as an administrator, here on its own and as you.
    #[test]
    fn moves_without_replacing() {
        let dir = tempfile::tempdir().unwrap();
        let trash = dir.path().join("Trash");
        write(&trash.join("It's \"$HOME\".app/old"), "old");
        let app = dir.path().join("It's \"$HOME\".app");
        write(&app.join("new"), "new");
        write(&dir.path().join("plain"), "x");
        // Through the same quoting, without asking for a password.
        let out = Command::new("/usr/bin/osascript")
            .args(["-e", &ADMIN.replace(" with administrator privileges", ""), MOVE])
            .arg(&trash)
            .arg(unsafe { libc::getuid() }.to_string())
            .args([&app, &dir.path().join("plain")])
            .output()
            .unwrap();
        assert!(out.status.success(), "{}", String::from_utf8_lossy(&out.stderr));
        assert!(!app.exists() && trash.join("plain").exists());
        assert!(trash.join("It's \"$HOME\".app/old").exists());
        assert!(trash.join("It's \"$HOME\" 2.app/new").exists());
    }

    #[test]
    #[ignore = "uses the Finder and leaves a small made-up app in the Trash"]
    fn moves_to_the_trash() {
        let dir = tempfile::tempdir().unwrap();
        let app = make_app(dir.path(), "Kitbag test \"quoted\" app", "test.kitbag.trash");
        let data = dir.path().join("Library/Caches/test.kitbag.trash");
        write(&data.join("x"), "x");
        let paths = [&app, &data].map(|p| p.to_string_lossy().to_string()).to_vec();
        assert_eq!(trash_app_files(paths).unwrap(), Vec::<String>::new());
        assert!(!app.exists() && !data.exists());
    }

    #[test]
    #[ignore = "lists what this Mac's own apps left"]
    fn on_this_mac() {
        let home = std::env::var("HOME").unwrap();
        for app in installed_apps(home.clone(), String::new()) {
            println!("== {} {} {}", app.name, app.version, app.bundle_id);
            for f in app_files(app.path, home.clone()).unwrap() {
                println!("   {:?} {:?} {}", f.kind, f.size.map(|s| s / 1_000_000), f.path);
            }
        }
    }
}
