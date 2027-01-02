//! New Kitbag versions: finding, downloading and checking them, and swapping the app.
//! Whether an app is signed by the right person is checked in Swift, with macOS's Security framework.

use std::{
    cmp::Ordering,
    fs,
    path::{Path, PathBuf},
    process::{Command, Stdio},
    sync::Arc,
    time::SystemTime,
};

use serde::Deserialize;

use crate::{
    files::{failed, private_folder, write_whole},
    http::{self, Call, CancelFlag, HttpError, ProgressListener, sha256_of},
    png_palette::FileError,
    shell::{self, is_program},
};

/// Such as "1.10.2" or "v1.2.0-beta".
#[derive(Debug)]
struct Version {
    parts: Vec<u64>,
    suffix: String,
}

impl Version {
    fn read(text: &str) -> Option<Self> {
        let text = text.trim();
        let text = text.strip_prefix(['v', 'V']).unwrap_or(text);
        let text = text.split('+').next()?; // build details don't count
        let (main, suffix) = text.split_once('-').unwrap_or((text, ""));
        let number = |p: &str| p.bytes().all(|b| b.is_ascii_digit()).then(|| p.parse().ok()).flatten();
        Some(Self { parts: main.split('.').map(number).collect::<Option<_>>()?, suffix: suffix.into() })
    }

    /// Numbers compare as numbers (1.10 is newer than 1.9), missing parts are zero, and a beta comes
    /// before its release.
    fn order(&self, other: &Self) -> Ordering {
        let n = self.parts.len().max(other.parts.len());
        let padded = |v: &Self| (0..n).map(|i| v.parts.get(i).copied().unwrap_or(0)).collect::<Vec<_>>();
        padded(self)
            .cmp(&padded(other))
            .then(self.suffix.is_empty().cmp(&other.suffix.is_empty()))
            .then_with(|| self.suffix.cmp(&other.suffix))
    }

    fn text(&self) -> String {
        let numbers: Vec<_> = self.parts.iter().map(u64::to_string).collect();
        let dash = if self.suffix.is_empty() { "" } else { "-" };
        format!("{}{dash}{}", numbers.join("."), self.suffix)
    }
}

/// False when either isn't a version.
#[uniffi::export]
pub fn is_newer_version(version: String, than: String) -> bool {
    Version::read(&version).zip(Version::read(&than)).is_some_and(|(a, b)| a.order(&b).is_gt())
}

/// What is needed to know about a published release.
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct UpdateRelease {
    pub version: String,
    pub name: String,
    /// As written on GitHub (Markdown).
    pub notes: String,
    pub page_url: String,
    pub dmg_url: String,
    pub dmg_name: String,
    pub size: Option<i64>,
    /// A small file next to the download holding its SHA-256.
    pub checksum_url: Option<String>,
    /// The SHA-256 GitHub itself computed, if it says.
    pub digest: Option<String>,
    pub published: Option<SystemTime>,
}

/// Only GitHub's own servers, over https, are ever contacted.
#[uniffi::export]
pub fn is_trusted_update_url(url: String) -> bool {
    trusted(&url)
}

fn trusted(url: &str) -> bool {
    let Ok(url) = url.parse::<ureq::http::Uri>() else { return false };
    let host = url.host().unwrap_or_default().to_lowercase();
    // `user@host` addresses and other ports have no place here.
    let plain = url.authority().is_some_and(|a| a.as_str().eq_ignore_ascii_case(&host));
    url.scheme_str() == Some("https")
        && plain
        && (host == "github.com" || host == "api.github.com" || host.ends_with(".githubusercontent.com"))
}

fn call(url: impl Into<String>) -> Call {
    // A generic name; nothing about you.
    let headers = vec![("User-Agent", "Kitbag-Updater".into()), ("Accept", "*/*".into())];
    Call { headers, trusted: Some(trusted), ..Call::get(url) }
}

fn offline(e: HttpError) -> FileError {
    match e {
        HttpError::Failed(m) => failed(format!("Couldn't reach GitHub. {m}")),
        HttpError::Untrusted(h) => failed(format!("The update points to a place Kitbag doesn't trust ({h}).")),
        e => e.into(),
    }
}

/// `owner/name`, nothing else: it becomes part of an address.
fn is_repo(repo: &str) -> bool {
    let word = |w: &str| !w.is_empty() && w.chars().all(|c| c.is_ascii_alphanumeric() || "._-".contains(c));
    repo.split_once('/').is_some_and(|(owner, name)| word(owner) && word(name))
}

/// The address asked about new versions, or nothing if `repo` isn't one.
#[uniffi::export]
pub fn update_check_url(repo: String) -> Option<String> {
    is_repo(&repo).then(|| format!("https://api.github.com/repos/{repo}/releases/latest"))
}

/// Asks GitHub for the latest release.
#[uniffi::export]
pub fn latest_release(repo: String) -> Result<UpdateRelease, FileError> {
    let url = update_check_url(repo).ok_or_else(|| failed("Updates aren't set up for this copy of Kitbag."))?;
    let mut call = call(url).patience(20.0);
    call.headers[1].1 = "application/vnd.github+json".into();
    let (status, answer) = http::read(call, &CancelFlag::default(), 8 << 20).map_err(offline)?;
    read_release(status, answer)
}

/// Reads GitHub's answer.
#[uniffi::export]
pub fn read_release(status: u16, answer: Vec<u8>) -> Result<UpdateRelease, FileError> {
    match status {
        200 => {}
        404 => return Err(failed("No release has been published yet.")),
        403 | 429 => return Err(failed("GitHub is limiting requests right now. Try again in a little while.")),
        s => return Err(failed(format!("Couldn't reach GitHub. GitHub answered {s}."))),
    }
    #[derive(Deserialize)]
    struct Asset {
        name: String,
        browser_download_url: String,
        size: Option<i64>,
        digest: Option<String>,
    }
    #[derive(Deserialize)]
    struct Raw {
        tag_name: String,
        name: Option<String>,
        body: Option<String>,
        html_url: String,
        published_at: Option<String>,
        assets: Vec<Asset>,
    }
    let bad = |m: &str| failed(format!("The latest release can't be used: {m}"));
    let raw: Raw = serde_json::from_slice(&answer).map_err(|_| bad("it isn't in the expected format."))?;
    let version = Version::read(&raw.tag_name).ok_or_else(|| bad(&format!("“{}” isn't a version number.", raw.tag_name)))?;
    let dmg = raw.assets.iter().find(|a| a.name.to_lowercase().ends_with(".dmg"));
    let dmg = dmg.ok_or_else(|| bad("it has no downloadable disk image."))?;
    let sums = [".sha256", ".sha256sum"].map(|end| dmg.name.to_lowercase() + end);
    Ok(UpdateRelease {
        version: version.text(),
        name: raw.name.unwrap_or(raw.tag_name),
        notes: raw.body.unwrap_or_default(),
        page_url: raw.html_url,
        dmg_url: dmg.browser_download_url.clone(),
        dmg_name: dmg.name.clone(),
        size: dmg.size,
        checksum_url: raw.assets.iter().find(|a| sums.contains(&a.name.to_lowercase())).map(|a| a.browser_download_url.clone()),
        digest: dmg.digest.as_deref().and_then(|d| find_sha256(d.to_lowercase().strip_prefix("sha256:")?)),
        published: raw.published_at.and_then(|d| chrono::DateTime::parse_from_rfc3339(&d).ok()).map(Into::into),
    })
}

/// The hash in a `.sha256` file: "<64 hex digits>  <file name>", or just the hash.
fn find_sha256(text: &str) -> Option<String> {
    let is_hash = |w: &&str| w.len() == 64 && w.bytes().all(|b| b.is_ascii_hexdigit());
    text.split_whitespace().find(is_hash).map(str::to_lowercase)
}

/// Made safe for use as a file name.
fn safe_name(text: &str) -> String {
    text.chars().map(|c| if c.is_alphanumeric() || c == '.' || c == '-' { c } else { '_' }).collect()
}

// Downloading and getting ready

/// Downloads a release into a folder of its own inside `root` and returns the disk image's path.
#[uniffi::export]
pub fn download_update(
    release: UpdateRelease,
    root: String,
    cancel: Arc<CancelFlag>,
    listener: Arc<dyn ProgressListener>,
) -> Result<String, FileError> {
    let folder = Path::new(&root).join(format!("v{}", safe_name(&release.version)));
    let _ = fs::remove_dir_all(&folder);
    private_folder(&folder).map_err(failed)?;
    let dmg = folder.join(format!("download-{}", safe_name(&release.dmg_name)));
    http::download(call(&release.dmg_url), &dmg, 600 << 20, &cancel, Some(&*listener)).map_err(offline)?;
    Ok(dmg.to_string_lossy().into())
}

/// Checks the download against its SHA-256, takes the app out of it and checks that it is a newer
/// version of this app. Returns the app's path. Nothing that is running is touched.
#[uniffi::export]
pub fn prepare_update(release: UpdateRelease, dmg: String, bundle_id: String, current: String) -> Result<String, FileError> {
    let dmg = Path::new(&dmg);
    let expected = match (&release.digest, &release.checksum_url) {
        (Some(digest), _) => Some(digest.clone()),
        (None, Some(url)) => {
            let (status, text) = http::read(call(url).patience(20.0), &CancelFlag::default(), 1 << 20).map_err(offline)?;
            if status != 200 {
                return Err(failed(format!("Couldn't reach GitHub. GitHub answered {status}.")));
            }
            find_sha256(&String::from_utf8_lossy(&text))
        }
        (None, None) => None,
    };
    let expected = expected
        .ok_or_else(|| failed("The release has no checksum to check the download against, so it was not installed."))?;
    if sha256_of(dmg).map_err(failed)? != expected {
        return Err(failed("The download is damaged or has been tampered with, so it was not installed."));
    }
    let app = unpack(dmg, dmg.parent().unwrap_or(Path::new("/")))?;
    let _ = fs::remove_file(dmg); // the app is out of it
    let path: String = app.to_string_lossy().into();
    // Never leave an app we don't trust lying around.
    check_update_app(path.clone(), bundle_id, current).inspect_err(|_| drop(fs::remove_dir_all(&app)))?;
    Ok(path)
}

/// Opens the disk image, copies the app out and closes it again.
fn unpack(dmg: &Path, folder: &Path) -> Result<PathBuf, FileError> {
    let (mount, staged) = (folder.join("mount"), folder.join("Kitbag.app"));
    let _ = fs::remove_dir_all(&staged);
    fs::create_dir_all(&mount).map_err(failed)?;
    attach(dmg, &mount)?;
    let copy = || {
        let mut apps: Vec<PathBuf> = fs::read_dir(&mount).into_iter().flatten().flatten().map(|e| e.path()).collect();
        apps.retain(|p| p.extension().is_some_and(|e| e == "app"));
        apps.sort_by_key(|p| p.file_name().is_none_or(|n| n != "Kitbag.app"));
        let app = apps.first().ok_or_else(|| failed("The download isn't the Kitbag app. There is no app inside the disk image."))?;
        let done = run("/usr/bin/ditto", &[&text(app), &text(&staged)]);
        if done.is_ok() { Ok(()) } else { Err(failed("Couldn't open the downloaded disk image. The app couldn't be copied out of it.")) }
    };
    let result = copy();
    detach(&mount); // always, whatever happened
    result.map(|()| staged)
}

fn text(path: &Path) -> String {
    path.to_string_lossy().into()
}

/// Runs a program to its end; what it wrote when it failed.
fn run(path: &str, args: &[&str]) -> Result<(), String> {
    match shell::run(path, args, &Default::default(), 300.0) {
        Some(r) if r.ok() => Ok(()),
        r => Err(r.map(|r| r.output).unwrap_or_default()),
    }
}

/// Read-only and out of sight. `hdiutil attach` is what every macOS has; newer ones call it
/// deprecated in favour of `diskutil image attach`, so that is the second choice.
fn attach(dmg: &Path, mount: &Path) -> Result<(), FileError> {
    let (dmg, mount) = (text(dmg), text(mount));
    run("/usr/bin/hdiutil", &["attach", "-nobrowse", "-readonly", "-noverify", "-noautoopen", "-mountpoint", &mount, &dmg])
        .or_else(|first| {
            run("/usr/sbin/diskutil", &["image", "attach", "--readOnly", "--nobrowse", "--mountPoint", &mount, &dmg])
                .map_err(|second| if second.is_empty() { first } else { second })
        })
        .map_err(|e| {
            let useful = |l: &&str| !l.to_lowercase().contains("deprecated") && !l.contains("WARNING");
            let reason: Vec<&str> = e.lines().filter(useful).collect();
            failed(format!("Couldn't open the downloaded disk image. {}", reason.join(" ").trim()))
        })
}

fn detach(mount: &Path) {
    let path = text(mount);
    let _ = run("/usr/bin/hdiutil", &["detach", &path, "-quiet"])
        .or_else(|_| run("/usr/bin/hdiutil", &["detach", &path, "-force", "-quiet"]))
        .or_else(|_| run("/usr/sbin/diskutil", &["unmount", "force", &path]));
    let _ = fs::remove_dir(mount); // only ever an empty folder
}

/// What an app must be before it may replace the running one. Its signature is checked separately.
#[uniffi::export]
pub fn check_update_app(app: String, bundle_id: String, current: String) -> Result<(), FileError> {
    let contents = Path::new(&app).join("Contents");
    let info = plist::Value::from_file(contents.join("Info.plist")).ok();
    let get = |key: &str| info.as_ref()?.as_dictionary()?.get(key)?.as_string().filter(|v| !v.is_empty());
    let wrong = |m: &str| Err(failed(format!("The download isn't the Kitbag app. {m}")));
    if bundle_id.is_empty() || get("CFBundleIdentifier") != Some(&bundle_id) {
        return wrong("It has a different identifier.");
    }
    if !get("CFBundleExecutable").is_some_and(|name| is_program(contents.join("MacOS").join(name))) {
        return wrong("It has no program inside.");
    }
    if !get("CFBundleShortVersionString").is_some_and(|v| is_newer_version(v.into(), current)) {
        return Err(failed("The download isn't newer than the version you have."));
    }
    Ok(())
}

// Swapping the app after Kitbag has quit

/// A running app can't replace itself, so a small script waits for Kitbag to quit, swaps the
/// folders, starts the new copy, and puts the old one back if the new one doesn't stay running.
/// Paths are passed as arguments, never pasted into the script. The environment variables
/// (`KITBAG_OPEN`, `KITBAG_RUNNING_CHECK`, `KITBAG_WAIT`) exist so it can be tested.
const HELPER: &str = r#"#!/bin/bash
# Kitbag updater helper. Usage: update.sh <pid> <app> <new app> <backup> <log>
PID="$1"; APP="$2"; NEW="$3"; BACKUP="$4"; LOG="$5"
OPEN="${KITBAG_OPEN:-/usr/bin/open}"
log() { echo "$(date '+%F %T') $*" >> "$LOG"; }
running() {
  if [ -n "$KITBAG_RUNNING_CHECK" ]; then "$KITBAG_RUNNING_CHECK"; else /usr/bin/pgrep -f "$(printf '%s' "$APP/Contents/MacOS/" | /usr/bin/sed 's/[][\.*^$+?(){}|]/\\&/g')" >/dev/null; fi
}
rollback() {
  log "rolling back"
  rm -rf "$APP"
  [ -e "$BACKUP" ] && mv "$BACKUP" "$APP"
  "$OPEN" "$APP"
}

log "waiting for Kitbag ($PID) to quit"
for _ in $(seq 1 150); do kill -0 "$PID" 2>/dev/null || break; sleep 0.2; done
if kill -0 "$PID" 2>/dev/null; then log "Kitbag did not quit; leaving everything as it is"; exit 1; fi

STAGING="$APP.update"
rm -rf "$STAGING" "$BACKUP"
if ! /usr/bin/ditto "$NEW" "$STAGING"; then log "copy failed"; rm -rf "$STAGING"; "$OPEN" "$APP"; exit 1; fi
if ! mv "$APP" "$BACKUP"; then log "could not move the old app aside"; rm -rf "$STAGING"; "$OPEN" "$APP"; exit 1; fi
if ! mv "$STAGING" "$APP"; then log "could not put the new app in place"; rm -rf "$STAGING"; rollback; exit 1; fi
/usr/bin/xattr -dr com.apple.quarantine "$APP" 2>/dev/null

log "starting the new version"
"$OPEN" "$APP"
sleep "${KITBAG_WAIT:-6}"
if running; then
  log "update finished"
  rm -rf "$BACKUP"
  rm -rf "$(dirname "$NEW")"
  exit 0
fi
log "the new version did not stay running"
rollback
exit 1
"#;

/// Starts the script that swaps `app` for the one that is ready. It outlives Kitbag.
#[uniffi::export]
pub fn install_update(ready: String, app: String, pid: i32) -> Result<(), FileError> {
    let folder = Path::new(&ready).parent().unwrap_or(Path::new("/"));
    let (script, log) = (folder.join("update.sh"), folder.parent().unwrap_or(folder).join("update.log"));
    write_whole(&script, HELPER.as_bytes(), Some(0o700)).map_err(|e| failed(format!("Couldn't prepare the update. {e}")))?;
    Command::new("/bin/sh")
        .args(["-c", "nohup /bin/bash \"$@\" >/dev/null 2>&1 &", "sh"])
        .args([&script, Path::new(&pid.to_string()), Path::new(&app), Path::new(&ready), Path::new(&format!("{app}.old")), &log])
        .stdin(Stdio::null())
        .status()
        .map(drop)
        .map_err(|e| failed(format!("Couldn't start the update. {e}")))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::PermissionsExt;

    fn newer(a: &str, b: &str) -> bool {
        is_newer_version(a.into(), b.into())
    }

    #[test]
    fn versions_compare_like_numbers() {
        assert!(newer("1.10.0", "1.9.9") && newer("1.2.0", "1.2.0-beta") && newer("1.2.0-beta", "1.1.9"));
        for (a, b) in [("v2.0", "2.0.0"), ("1.0.0+45", "1.0.0"), ("1.2.0-beta", "v1.2.0-beta")] {
            assert!(!newer(a, b) && !newer(b, a), "{a} {b}");
        }
        for bad in ["", "latest", "1..2", "-1", "1.+2"] {
            assert!(Version::read(bad).is_none(), "{bad}");
        }
        assert_eq!(Version::read(" v1.2.3-rc.1 ").unwrap().text(), "1.2.3-rc.1");
    }

    fn sample() -> String {
        let base = "https://github.com/o/r/releases/download/v1.2.0/Kitbag-1.2.0.dmg";
        format!(
            r#"{{"tag_name": "v1.2.0", "name": "Kitbag 1.2.0", "body": "- Faster\n- Fixes",
            "html_url": "https://github.com/o/r/releases/tag/v1.2.0", "published_at": "2026-11-16T10:00:00Z",
            "assets": [{{"name": "Kitbag-1.2.0.dmg", "browser_download_url": "{base}", "size": 5000000, "digest": "sha256:{}"}},
            {{"name": "Kitbag-1.2.0.dmg.sha256", "browser_download_url": "{base}.sha256", "size": 90}}]}}"#,
            "ab".repeat(32)
        )
    }

    #[test]
    fn reads_releases() {
        let r = read_release(200, sample().into()).unwrap();
        assert_eq!((&*r.version, &*r.dmg_name, r.size), ("1.2.0", "Kitbag-1.2.0.dmg", Some(5_000_000)));
        assert_eq!(r.digest, Some("ab".repeat(32)));
        assert!(r.checksum_url.unwrap().ends_with(".dmg.sha256") && r.notes.contains("Faster") && r.published.is_some());
        for bad in ["{}".into(), sample().replace(".dmg\"", ".zip\""), sample().replace("\"v1.2.0\"", "\"nightly\"")] {
            assert!(read_release(200, bad.into()).is_err());
        }
        assert!(read_release(404, vec![]).unwrap_err().to_string().contains("No release"));
        assert!(read_release(403, vec![]).unwrap_err().to_string().contains("limiting"));
    }

    #[test]
    fn only_github_is_trusted() {
        for good in ["https://github.com/o/r/x.dmg", "https://objects.githubusercontent.com/a"] {
            assert!(trusted(good), "{good}");
        }
        for bad in [
            "http://github.com/x", "https://github.com.evil.com/x", "https://evilgithubusercontent.com/x",
            "https://github.com@evil.com/x", "https://evil.com#github.com", "file:///x", "",
        ] {
            assert!(!trusted(bad), "{bad}");
        }
        assert!(is_repo("irahuldutta02/kitbag") && !is_repo("a/b/../c") && !is_repo("a b/c") && !is_repo("a"));
        assert_eq!(safe_name("1.2.0-beta/../x"), "1.2.0-beta_.._x");
        let hash = "0a".repeat(32);
        assert_eq!(find_sha256(&format!("{}  Kitbag.dmg\n", hash.to_uppercase())), Some(hash));
        assert_eq!(find_sha256("abc123 not a hash"), None);
    }

    /// Needs the internet: `cargo test -- --ignored`.
    #[test]
    #[ignore]
    fn asks_github_for_real() {
        let r = latest_release("irahuldutta02/kitbag".into()).unwrap();
        assert!(trusted(&r.dmg_url) && Version::read(&r.version).is_some(), "{r:?}");
        let url = r.checksum_url.unwrap();
        let (status, text) = http::read(call(url), &CancelFlag::default(), 4096).unwrap(); // redirects
        assert_eq!((status, find_sha256(&String::from_utf8_lossy(&text))), (200, r.digest));
    }

    fn make_app(at: &Path, version: &str) {
        fs::create_dir_all(at.join("Contents/MacOS")).unwrap();
        let program = at.join("Contents/MacOS/Kitbag");
        fs::write(&program, "#!/bin/sh\n").unwrap();
        fs::set_permissions(program, fs::Permissions::from_mode(0o755)).unwrap();
        let info = [("CFBundleIdentifier", "com.test.kitbag"), ("CFBundleExecutable", "Kitbag"), ("CFBundleShortVersionString", version)];
        let info: plist::Dictionary = info.into_iter().map(|(k, v)| (k.to_string(), plist::Value::from(v))).collect();
        plist::Value::from(info).to_file_xml(at.join("Contents/Info.plist")).unwrap();
    }

    /// A real disk image, all the way to an app that is ready.
    #[test]
    fn gets_the_app_out_of_a_disk_image() {
        let dir = tempfile::tempdir().unwrap();
        let (source, folder) = (dir.path().join("source"), dir.path().join("v1.1"));
        make_app(&source.join("Kitbag.app"), "1.1.0");
        fs::create_dir(&folder).unwrap();
        let dmg = folder.join("download-Kitbag.dmg");
        let image = ["create", "-quiet", "-fs", "HFS+", "-volname", "KitbagTest", "-srcfolder", &text(&source), &text(&dmg)];
        run("/usr/bin/hdiutil", &image).unwrap();
        let mut release = read_release(200, sample().into()).unwrap();
        let prepare = |r: &UpdateRelease, now: &str| prepare_update(r.clone(), text(&dmg), "com.test.kitbag".into(), now.into());
        assert!(prepare(&release, "1.0").unwrap_err().to_string().contains("tampered"));
        (release.digest, release.checksum_url) = (None, None);
        assert!(prepare(&release, "1.0").unwrap_err().to_string().contains("no checksum"));
        release.digest = Some(sha256_of(&dmg).unwrap());
        let app = prepare(&release, "1.0").unwrap();
        assert!(is_program(Path::new(&app).join("Contents/MacOS/Kitbag")));
        let left: Vec<_> = fs::read_dir(&folder).unwrap().map(|e| e.unwrap().file_name()).collect();
        assert_eq!(left, ["Kitbag.app"]); // closed and tidied up

        let check = |id: &str, now: &str| check_update_app(app.clone(), id.into(), now.into()).map_err(|e| e.to_string());
        assert!(check("com.other", "1.0").unwrap_err().contains("identifier"));
        assert!(check("com.test.kitbag", "1.1").unwrap_err().contains("newer"));
        fs::remove_file(Path::new(&app).join("Contents/MacOS/Kitbag")).unwrap();
        assert!(check("com.test.kitbag", "1.0").unwrap_err().contains("no program"));
    }

    fn swap(running: &str) -> (String, bool, String) {
        let dir = tempfile::tempdir().unwrap();
        let (app, new) = (dir.path().join("Kitbag.app"), dir.path().join("staging/Kitbag.app"));
        for (at, version) in [(&app, "old"), (&new, "new")] {
            fs::create_dir_all(at.join("Contents")).unwrap();
            fs::write(at.join("Contents/version.txt"), version).unwrap();
        }
        let (script, log) = (dir.path().join("update.sh"), dir.path().join("update.log"));
        fs::write(&script, HELPER).unwrap();
        let backup = dir.path().join("Kitbag.app.old");
        // No process has this ID, so Kitbag "has already quit".
        let status = Command::new("/bin/bash")
            .args([&script, Path::new("999999"), &app, &new, &backup, &log])
            .envs([("KITBAG_OPEN", "/usr/bin/true"), ("KITBAG_RUNNING_CHECK", running), ("KITBAG_WAIT", "0")])
            .status();
        status.unwrap();
        let tidy = !backup.exists() && !dir.path().join("Kitbag.app.update").exists();
        (fs::read_to_string(app.join("Contents/version.txt")).unwrap(), tidy, fs::read_to_string(log).unwrap())
    }

    #[test]
    fn script_swaps_or_puts_back() {
        let (version, tidy, log) = swap("/usr/bin/true");
        assert!(version == "new" && tidy && log.contains("update finished"), "{log}");
        let (version, tidy, log) = swap("/usr/bin/false");
        assert!(version == "old" && tidy && log.contains("rolling back"), "{log}");
    }
}
