//! The launcher's search: apps, files, Kitbag's commands and lists, quick links, sums and conversions.
//! Ranking learns from what is opened.

use std::{
    collections::HashMap,
    fs,
    path::{Path, PathBuf},
    sync::{Mutex, RwLock},
};

use nucleo_matcher::{
    Config, Matcher, Utf32Str,
    pattern::{AtomKind, CaseMatching, Normalization, Pattern},
};
use serde::{Deserialize, Serialize};
use walkdir::WalkDir;

use crate::{
    calculator,
    mac_settings::{self, MacSetting},
    units,
};

#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Enum)]
pub enum EntryKind {
    Answer,
    App,
    Command,
    /// A page of System Settings, or something on one.
    Setting,
    Script,
    Snippet,
    Link,
    File,
    Folder,
    Clipboard,
    WebSearch,
}

/// Something Swift offers for searching; running it is up to Swift, which knows it by `id`.
#[derive(Clone, uniffi::Record)]
pub struct LauncherItem {
    pub id: String,
    pub title: String,
    pub subtitle: String,
    pub keywords: String,
    pub kind: EntryKind,
}

#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct LauncherHit {
    pub id: String,
    pub title: String,
    pub subtitle: String,
    pub kind: EntryKind,
    /// What to open: a path or a web address. For an answer, the text to copy.
    pub target: Option<String>,
    /// The file whose Finder icon to show.
    pub icon: Option<String>,
}

/// A web address with a name. `{query}` in it is replaced with what follows the keyword.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize, uniffi::Record)]
pub struct QuickLink {
    pub name: String,
    pub keyword: String,
    pub url: String,
}

#[derive(Clone, Copy, Default, Serialize, Deserialize)]
struct Use {
    count: f64,
    last: f64,
}

/// How long until a use counts half as much.
const HALF_LIFE: f64 = 7.0 * 86_400.0;

impl Use {
    fn weight(self, now: f64) -> f64 {
        self.count * 0.5f64.powf((now - self.last).max(0.0) / HALF_LIFE)
    }
}

#[derive(Default, Serialize, Deserialize)]
struct Saved {
    #[serde(default)]
    uses: HashMap<String, Use>,
    /// `None` until changed, so the built-in ones can still improve.
    #[serde(default)]
    links: Option<Vec<QuickLink>>,
}

/// File names packed into one string, each pointing at its folder: small even for 100,000 files.
#[derive(Default)]
struct Files {
    folders: Vec<String>,
    names: String,
    entries: Vec<FileEntry>,
}

struct FileEntry {
    start: u32,
    folder: u32,
    len: u16,
    is_folder: bool,
}

impl Files {
    fn name(&self, e: &FileEntry) -> &str {
        &self.names[e.start as usize..e.start as usize + usize::from(e.len)]
    }
}

#[derive(uniffi::Object)]
pub struct Launcher {
    store: PathBuf,
    apps: RwLock<Vec<LauncherItem>>,
    items: RwLock<Vec<LauncherItem>>,
    settings: RwLock<Vec<MacSetting>>,
    files: RwLock<Files>,
    saved: Mutex<Saved>,
    home: String,
}

#[uniffi::export]
impl Launcher {
    /// `store` is the file that remembers what you open and your quick links.
    #[uniffi::constructor]
    pub fn new(store: String) -> Self {
        let saved = fs::read(&store).ok().and_then(|d| serde_json::from_slice(&d).ok());
        Launcher {
            store: store.into(),
            apps: RwLock::default(),
            items: RwLock::default(),
            settings: RwLock::default(),
            files: RwLock::default(),
            saved: Mutex::new(saved.unwrap_or_default()),
            home: std::env::var("HOME").unwrap_or_default(),
        }
    }

    /// Looks for installed apps again. Returns how many there are.
    pub fn refresh_apps(&self) -> u32 {
        let user = format!("{}/Applications", self.home);
        let mut found = Vec::new();
        for root in ["/Applications", "/System/Applications", user.as_str()] {
            find_apps(Path::new(root), &mut found);
        }
        let finder = Path::new("/System/Library/CoreServices/Finder.app");
        if finder.exists() {
            found.push(app_item(finder));
        }
        let n = found.len() as u32;
        *self.apps.write().unwrap() = found;
        n
    }

    /// Reads what there is in System Settings, in the first of these languages it has.
    pub fn load_settings(&self, languages: Vec<String>) -> u32 {
        let found = mac_settings::read(&languages);
        let n = found.len() as u32;
        *self.settings.write().unwrap() = found;
        n
    }

    /// Replaces the commands, snippets, clipboard items and so on.
    pub fn set_items(&self, items: Vec<LauncherItem>) {
        *self.items.write().unwrap() = items;
    }

    /// Reads the names of the files in these folders. Slow: call it away from the main thread.
    pub fn index_files(&self, roots: Vec<String>, limit: u32) -> u32 {
        let files = read_files(&roots, limit as usize);
        let n = files.entries.len() as u32;
        *self.files.write().unwrap() = files;
        n
    }

    pub fn links(&self) -> Vec<QuickLink> {
        self.saved.lock().unwrap().links.clone().unwrap_or_else(default_links)
    }

    pub fn set_links(&self, links: Vec<QuickLink>) {
        let mut saved = self.saved.lock().unwrap();
        saved.links = Some(links);
        self.save(&saved);
    }

    /// Something was opened: it ranks higher from now on.
    pub fn record_use(&self, id: String, now: f64) {
        let mut saved = self.saved.lock().unwrap();
        let weight = saved.uses.get(&id).map_or(0.0, |u| u.weight(now));
        saved.uses.insert(id, Use { count: weight + 1.0, last: now });
        if saved.uses.len() > 500 {
            saved.uses.retain(|_, u| u.weight(now) > 0.05);
        }
        self.save(&saved);
    }

    /// The best matches, best first. Nothing typed gives nothing.
    pub fn search(&self, query: String, limit: u32, now: f64) -> Vec<LauncherHit> {
        let query = query.trim();
        let limit = limit as usize;
        let uses = self.saved.lock().unwrap().uses.clone();
        let boost = |id: &str| uses.get(id).map_or(0.0, |u| (1.0 + u.weight(now)).ln() * 14.0);
        if query.is_empty() {
            return Vec::new();
        }

        let mut ranked: Vec<(f64, LauncherHit)> = Vec::new();
        let mut matcher = Matcher::new(Config::DEFAULT);
        let fuzzy = pattern(query, AtomKind::Fuzzy);
        let exact = pattern(query, AtomKind::Substring);
        for item in self.apps.read().unwrap().iter().chain(self.items.read().unwrap().iter()) {
            // Long or personal text only matches as typed; loose matches there are just noise.
            let p = match item.kind {
                EntryKind::Clipboard | EntryKind::Snippet => &exact,
                _ => &fuzzy,
            };
            if let Some(score) = score_item(p, &mut matcher, item, query) {
                ranked.push((score + kind_bonus(item.kind) + boost(&item.id), hit(item)));
            }
        }
        for s in self.settings.read().unwrap().iter() {
            if let Some(score) = score_setting(&fuzzy, &exact, &mut matcher, s, query) {
                let hit = setting_hit(s);
                ranked.push((score + boost(&hit.id), hit));
            }
        }
        if query.chars().count() >= 2 {
            self.search_files(query, &exact, &mut matcher, &boost, &mut ranked);
        }
        ranked.sort_by(|a, b| b.0.total_cmp(&a.0).then_with(|| a.1.title.len().cmp(&b.1.title.len())));

        let links = self.links();
        let mut out: Vec<LauncherHit> = Vec::new();
        if let Some(answer) = calculator::answer(query).or_else(|| units::convert(query)) {
            out.push(LauncherHit {
                id: "answer".into(),
                title: answer.clone(),
                subtitle: query.into(),
                kind: EntryKind::Answer,
                target: Some(answer),
                icon: None,
            });
        }
        // "g cats": a link's keyword, then what to look for.
        if let Some((word, rest)) = query.split_once(char::is_whitespace) {
            out.extend(
                links
                    .iter()
                    .filter(|l| !l.keyword.is_empty() && l.keyword.eq_ignore_ascii_case(word))
                    .filter(|l| l.url.contains("{query}"))
                    .map(|l| link_hit(l, rest.trim())),
            );
        }
        // Leave room for the web search at the end.
        out.extend(ranked.into_iter().map(|r| r.1).take(limit.saturating_sub(out.len() + 1)));
        if let Some(web) = links.iter().find(|l| l.url.contains("{query}")) {
            let fallback = LauncherHit { id: "web".into(), kind: EntryKind::WebSearch, ..link_hit(web, query) };
            if !out.iter().any(|h| h.target == fallback.target) {
                out.push(fallback);
            }
        }
        out
    }
}

impl Launcher {
    fn save(&self, saved: &Saved) {
        // What you open is private: only this user may read it. Losing it is harmless, so no error.
        if let Ok(data) = serde_json::to_vec(saved) {
            let scratch = self.store.with_extension("tmp");
            let _ = self.store.parent().map(fs::create_dir_all);
            if write_private(&scratch, &data).is_ok() {
                let _ = fs::rename(&scratch, &self.store);
            }
        }
    }

    fn search_files(
        &self, query: &str, pattern: &Pattern, matcher: &mut Matcher, boost: &dyn Fn(&str) -> f64,
        out: &mut Vec<(f64, LauncherHit)>,
    ) {
        let files = self.files.read().unwrap();
        let mut buf = Vec::new();
        let mut best: Vec<(f64, usize)> = files
            .entries
            .iter()
            .enumerate()
            .filter_map(|(i, e)| {
                let name = files.name(e);
                let s = f64::from(pattern.score(Utf32Str::new(name, &mut buf), matcher)?);
                Some((s + name_bonus(name, query) - name.len() as f64 * 0.1, i))
            })
            .collect();
        best.sort_by(|a, b| b.0.total_cmp(&a.0));
        // A file may have gone since it was indexed, so check the few that would be shown.
        let found = best.into_iter().take(60).filter_map(|(score, i)| {
            let e = &files.entries[i];
            let folder = &files.folders[e.folder as usize];
            let path = format!("{folder}/{}", files.name(e));
            fs::symlink_metadata(&path).ok()?;
            let id = format!("file:{path}");
            let kind = if e.is_folder { EntryKind::Folder } else { EntryKind::File };
            Some((
                score + kind_bonus(kind) + boost(&id),
                LauncherHit {
                    id,
                    title: files.name(e).into(),
                    subtitle: self.short(folder),
                    kind,
                    icon: Some(path.clone()),
                    target: Some(path),
                },
            ))
        });
        out.extend(found.take(20));
    }

    fn short(&self, path: &str) -> String {
        match path.strip_prefix(&self.home) {
            Some(rest) if !self.home.is_empty() && (rest.is_empty() || rest.starts_with('/')) => format!("~{rest}"),
            _ => path.into(),
        }
    }
}

fn write_private(path: &Path, data: &[u8]) -> std::io::Result<()> {
    use std::{io::Write, os::unix::fs::OpenOptionsExt};
    fs::OpenOptions::new().write(true).create(true).truncate(true).mode(0o600).open(path)?.write_all(data)
}

fn pattern(query: &str, kind: AtomKind) -> Pattern {
    Pattern::new(query, CaseMatching::Ignore, Normalization::Smart, kind)
}

fn kind_bonus(kind: EntryKind) -> f64 {
    match kind {
        EntryKind::App => 24.0,
        EntryKind::Command => 18.0,
        EntryKind::Link | EntryKind::Script | EntryKind::Setting => 12.0,
        EntryKind::Snippet => 6.0,
        EntryKind::Folder => 2.0,
        EntryKind::File => 0.0,
        _ => -12.0,
    }
}

/// Extra for a name that starts with what was typed, and more when it is the whole name.
fn name_bonus(name: &str, query: &str) -> f64 {
    let (n, q) = (name.to_lowercase(), query.to_lowercase());
    if n == q {
        60.0
    } else if n.starts_with(&q) {
        30.0
    } else {
        0.0
    }
}

fn score_item(p: &Pattern, m: &mut Matcher, item: &LauncherItem, query: &str) -> Option<f64> {
    let mut buf = Vec::new();
    if let Some(s) = p.score(Utf32Str::new(&item.title, &mut buf), m) {
        return Some(f64::from(s) + name_bonus(&item.title, query) - (item.title.len() as f64 * 0.1).min(10.0));
    }
    if item.keywords.is_empty() {
        return None;
    }
    // Keywords only match as typed, so a few letters don't drag in everything.
    let all = format!("{} {}", item.title, item.keywords);
    let s = pattern(query, AtomKind::Substring).score(Utf32Str::new(&all, &mut buf), m)?;
    Some(f64::from(s) * 0.6)
}

/// Pages match loosely, like apps. The hundreds of things on them only match whole words or their
/// beginnings, and their other words need a few letters first.
fn score_setting(fuzzy: &Pattern, exact: &Pattern, m: &mut Matcher, s: &MacSetting, query: &str) -> Option<f64> {
    let mut buf = Vec::new();
    if let Some(score) = (if s.is_page { fuzzy } else { exact }).score(Utf32Str::new(&s.title, &mut buf), m) {
        let bonus = if s.is_page { kind_bonus(EntryKind::Setting) + 4.0 } else { 0.0 };
        // Lifts options up to where pages are; pages have that already, and apps come before both.
        let at_word = if !s.is_page && starts_words(&s.title, query) { 16.0 } else { 0.0 };
        return Some(
            f64::from(score) + bonus + at_word + name_bonus(&s.title, query) - (s.title.len() as f64 * 0.1).min(10.0),
        );
    }
    let all = format!("{} {} {}", s.title, s.page, s.keywords);
    (query.chars().count() >= 3 && starts_words(&all, query)).then_some(if s.is_page { 60.0 } else { 40.0 })
}

/// Whether each typed word is the beginning of a word in the text.
fn starts_words(text: &str, query: &str) -> bool {
    let text = text.to_lowercase();
    let words: Vec<&str> = text.split(|c: char| !c.is_alphanumeric()).collect();
    query.to_lowercase().split_whitespace().all(|q| words.iter().any(|w| w.starts_with(q)))
}

fn setting_hit(s: &MacSetting) -> LauncherHit {
    LauncherHit {
        id: format!("setting:{}#{}", s.url, s.title),
        title: s.title.clone(),
        subtitle: if s.is_page { String::new() } else { s.page.clone() },
        kind: EntryKind::Setting,
        target: Some(s.url.clone()),
        icon: Some(s.icon.clone()).filter(|i| !i.is_empty()),
    }
}

fn hit(item: &LauncherItem) -> LauncherHit {
    let path: Option<String> = item.id.strip_prefix("app:").map(Into::into);
    LauncherHit {
        id: item.id.clone(),
        title: item.title.clone(),
        subtitle: item.subtitle.clone(),
        kind: item.kind,
        target: path.clone(),
        icon: path,
    }
}

fn default_links() -> Vec<QuickLink> {
    [
        ("Google", "g", "https://www.google.com/search?q={query}"),
        ("YouTube", "yt", "https://www.youtube.com/results?search_query={query}"),
        ("GitHub", "gh", "https://github.com/search?q={query}"),
    ]
    .map(|(name, keyword, url)| QuickLink { name: name.into(), keyword: keyword.into(), url: url.into() })
    .to_vec()
}

fn link_hit(link: &QuickLink, query: &str) -> LauncherHit {
    LauncherHit {
        id: format!("link:{}", link.name),
        title: format!("Search {} for “{query}”", link.name),
        subtitle: String::new(),
        kind: EntryKind::Link,
        target: Some(link.url.replace("{query}", &percent_encode(query))),
        icon: None,
    }
}

fn percent_encode(text: &str) -> String {
    text.bytes()
        .map(|b| match b {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'_' | b'.' | b'~' => char::from(b).to_string(),
            _ => format!("%{b:02X}"),
        })
        .collect()
}

fn is_app(path: &Path) -> bool {
    path.extension().is_some_and(|e| e == "app")
}

/// Apps in a folder and the folders inside it, but not apps inside other apps.
fn find_apps(root: &Path, out: &mut Vec<LauncherItem>) {
    let mut walk = WalkDir::new(root).min_depth(1).max_depth(3).into_iter();
    while let Some(entry) = walk.next() {
        let Ok(entry) = entry else { continue };
        let hidden = entry.file_name().to_string_lossy().starts_with('.');
        if is_app(entry.path()) && !hidden {
            out.push(app_item(entry.path()));
        }
        if entry.file_type().is_dir() && (hidden || is_app(entry.path())) {
            walk.skip_current_dir();
        }
    }
}

fn app_item(path: &Path) -> LauncherItem {
    let title = path.file_stem().unwrap_or_default().to_string_lossy().to_string();
    let info = plist::Value::from_file(path.join("Contents/Info.plist")).ok();
    let info = info.as_ref().and_then(plist::Value::as_dictionary);
    let text = |key| info?.get(key)?.as_string();
    // "Code" for Visual Studio Code: another name people may type.
    let other = text("CFBundleDisplayName").or_else(|| text("CFBundleName")).unwrap_or_default();
    LauncherItem {
        id: format!("app:{}", path.display()),
        keywords: if other == title { String::new() } else { other.into() },
        title,
        subtitle: String::new(),
        kind: EntryKind::App,
    }
}

/// Folders full of files nobody looks for by name.
const SKIPPED: &[&str] = &["node_modules", "target", "DerivedData", "Pods", "venv", "__pycache__", "Library"];
/// Folders the Finder shows as one file.
const PACKAGES: &[&str] = &[
    "app", "photoslibrary", "framework", "xcodeproj", "xcworkspace", "bundle", "pages", "numbers", "key", "rtfd",
    "fcpbundle", "logicx", "band", "imovielibrary", "musiclibrary", "tvlibrary", "dSYM", "playground",
];

fn read_files(roots: &[String], limit: usize) -> Files {
    let mut files = Files::default();
    for root in roots {
        // A folder inside another one on the list is already covered.
        if roots.iter().any(|r| r != root && Path::new(root).starts_with(r)) {
            continue;
        }
        // Each folder's number, by depth, for the files below it.
        let mut parents: Vec<u32> = Vec::new();
        let mut walk = WalkDir::new(root).into_iter();
        while let Some(entry) = walk.next() {
            if files.entries.len() >= limit {
                return files;
            }
            let Ok(entry) = entry else { continue };
            let is_dir = entry.file_type().is_dir();
            let Some(name) = entry.file_name().to_str() else {
                if is_dir {
                    walk.skip_current_dir();
                }
                continue;
            };
            let depth = entry.depth();
            if depth > 0 {
                if name.starts_with('.') || (is_dir && SKIPPED.contains(&name)) {
                    if is_dir {
                        walk.skip_current_dir();
                    }
                    continue;
                }
                files.entries.push(FileEntry {
                    start: files.names.len() as u32,
                    folder: parents[depth - 1],
                    len: name.len() as u16,
                    is_folder: is_dir,
                });
                files.names.push_str(name);
            }
            if is_dir {
                if depth > 0 && entry.path().extension().is_some_and(|e| PACKAGES.iter().any(|p| e == *p)) {
                    walk.skip_current_dir();
                    continue;
                }
                parents.truncate(depth);
                parents.push(files.folders.len() as u32);
                files.folders.push(entry.path().to_string_lossy().trim_end_matches('/').into());
            }
        }
    }
    files.names.shrink_to_fit();
    files.entries.shrink_to_fit();
    files.folders.shrink_to_fit();
    files
}

#[cfg(test)]
mod tests {
    use super::*;

    fn item(id: &str, title: &str, keywords: &str, kind: EntryKind) -> LauncherItem {
        LauncherItem { id: id.into(), title: title.into(), subtitle: String::new(), keywords: keywords.into(), kind }
    }

    fn launcher(dir: &Path) -> Launcher {
        let l = Launcher::new(dir.join("launcher.json").to_string_lossy().into());
        *l.apps.write().unwrap() = ["Safari", "System Settings", "Visual Studio Code", "Slack", "Notes"]
            .map(|n| item(&format!("app:/A/{n}.app"), n, "", EntryKind::App))
            .to_vec();
        l.set_items(vec![
            item("cmd:left", "Left Half", "window tile", EntryKind::Command),
            item("clip:1", "safari is a browser", "", EntryKind::Clipboard),
        ]);
        l
    }

    fn titles(l: &Launcher, q: &str) -> Vec<String> {
        l.search(q.into(), 20, 0.0).into_iter().map(|h| h.title).collect()
    }

    #[test]
    fn finds_by_start_initials_and_keywords() {
        let dir = tempfile::tempdir().unwrap();
        let l = launcher(dir.path());
        assert_eq!(titles(&l, "saf")[0], "Safari");
        assert_eq!(titles(&l, "vsc")[0], "Visual Studio Code");
        assert_eq!(titles(&l, "code")[0], "Visual Studio Code");
        assert_eq!(titles(&l, "settings sys")[0], "System Settings");
        assert_eq!(titles(&l, "window")[0], "Left Half");
        assert_eq!(titles(&l, "zzzz"), ["Search Google for “zzzz”"]);
        assert_eq!(l.search("saf".into(), 20, 0.0)[0].target.as_deref(), Some("/A/Safari.app"));
    }

    #[test]
    fn learns_what_is_opened_and_remembers_it() {
        let dir = tempfile::tempdir().unwrap();
        let l = launcher(dir.path());
        assert_eq!(titles(&l, "s")[0], "Slack"); // the shortest of the equals
        for _ in 0..3 {
            l.record_use("app:/A/System Settings.app".into(), 0.0);
        }
        assert_eq!(titles(&l, "s")[0], "System Settings");
        let again = launcher(dir.path());
        assert_eq!(titles(&again, "s")[0], "System Settings");
        // Months later it no longer stands out.
        assert_eq!(again.search("s".into(), 20, 86_400.0 * 365.0)[0].title, "Slack");
    }

    #[test]
    fn nothing_typed_shows_nothing() {
        let dir = tempfile::tempdir().unwrap();
        let l = launcher(dir.path());
        l.record_use("app:/A/Slack.app".into(), 0.0);
        assert!(titles(&l, "").is_empty() && titles(&l, "  ").is_empty());
    }

    #[test]
    fn finds_apple_settings() {
        let dir = tempfile::tempdir().unwrap();
        let l = launcher(dir.path());
        assert!(l.load_settings(vec!["en-IN".into()]) > 300);
        for (typed, wanted) in [
            ("bluetooth", "Bluetooth"),
            ("keyb", "Keyboard"),
            ("wifi", "Wi\u{2011}Fi"),
            ("hot corners", "Hot Corners"),
            ("smart quotes", "Use smart quotes and dashes"),
            ("wallpaper", "Wallpaper"),
            ("dnd", "Do Not Disturb"),
            ("night shift", "Night Shift options"),
            ("battery", "Battery"),
        ] {
            let found = titles(&l, typed);
            println!("{typed}: {:?}", &found[..found.len().min(6)]);
            assert!(found.iter().take(3).any(|t| t == wanted), "{typed}: {found:?}");
        }
        l.apps.write().unwrap().push(item("app:/A/Spotify.app", "Spotify", "", EntryKind::App));
        assert_eq!(titles(&l, "spot")[0], "Spotify");
        assert_eq!(titles(&l, "saf")[0], "Safari"); // settings don't push apps down
        let hit = &l.search("bluetooth".into(), 5, 0.0)[0];
        assert_eq!(hit.target.as_deref(), Some("x-apple.systempreferences:com.apple.BluetoothSettings"));
    }

    #[test]
    fn answers_and_links() {
        let dir = tempfile::tempdir().unwrap();
        let l = launcher(dir.path());
        let hit = &l.search("12*3".into(), 20, 0.0)[0];
        assert_eq!((hit.kind, hit.target.as_deref()), (EntryKind::Answer, Some("36")));
        assert_eq!(l.search("1 km in m".into(), 20, 0.0)[0].title, "1000 m");
        let yt = &l.search("YT big cats & co".into(), 20, 0.0)[0];
        let url = "https://www.youtube.com/results?search_query=big%20cats%20%26%20co";
        assert_eq!(yt.target.as_deref(), Some(url));
        l.set_links(vec![]);
        assert!(titles(&l, "zzzz").is_empty());
        assert!(launcher(dir.path()).links().is_empty());
    }

    #[test]
    fn indexes_files_but_not_clutter() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().join("Docs");
        for p in ["Taxes/Invoice 2026.pdf", "node_modules/invoice.js", ".hidden/invoice.txt", "My.app/Contents/invoice", "Café.txt"] {
            let p = root.join(p);
            fs::create_dir_all(p.parent().unwrap()).unwrap();
            fs::write(p, "").unwrap();
        }
        let l = launcher(dir.path());
        let roots = vec![root.to_string_lossy().to_string(), root.join("Taxes").to_string_lossy().into()];
        assert_eq!(l.index_files(roots, 1000), 4); // Taxes, the invoice, My.app, Café.txt
        let found = l.search("invoice".into(), 20, 0.0);
        assert_eq!(found.len(), 2); // and the web search
        assert_eq!(found[0].target, Some(root.join("Taxes/Invoice 2026.pdf").to_string_lossy().into()));
        assert_eq!(l.search("cafe".into(), 20, 0.0)[0].title, "Café.txt");
        assert_eq!(l.search("taxes".into(), 20, 0.0)[0].kind, EntryKind::Folder);
        fs::remove_file(root.join("Taxes/Invoice 2026.pdf")).unwrap();
        assert_eq!(l.search("invoice".into(), 20, 0.0).len(), 1);
    }

    #[test]
    fn finds_real_apps() {
        let dir = tempfile::tempdir().unwrap();
        let l = Launcher::new(dir.path().join("x.json").to_string_lossy().into());
        assert!(l.refresh_apps() > 10);
        assert_eq!(l.search("system settings".into(), 5, 0.0)[0].title, "System Settings");
    }

    #[test]
    fn stays_quick_with_many_files() {
        let dir = tempfile::tempdir().unwrap();
        let l = launcher(dir.path());
        let mut files = Files { folders: vec!["/nowhere".into()], ..Files::default() };
        for i in 0..200_000u32 {
            let name = format!("Quarterly report {i} final version.docx");
            files.entries.push(FileEntry {
                start: files.names.len() as u32, folder: 0, len: name.len() as u16, is_folder: false,
            });
            files.names.push_str(&name);
        }
        *l.files.write().unwrap() = files;
        let t = std::time::Instant::now();
        l.search("report 1999".into(), 20, 0.0);
        println!("200,000 files: {:?}", t.elapsed());
        assert!(t.elapsed().as_millis() < 1500); // generous: tests run unoptimised
    }
}
