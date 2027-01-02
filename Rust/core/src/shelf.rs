//! The File Shelf's work on files: converting a batch, sizes, zip and sound, and pasted items. macOS's
//! own picture, PDF, text and video code does the conversion itself, through `FileConverter`.

use std::{
    collections::HashMap,
    env, fs, io,
    path::{Path, PathBuf},
    sync::Arc,
    time::{Duration, SystemTime},
};

use walkdir::WalkDir;

use crate::{
    files::{failed, write_whole},
    http::{CancelFlag, ProgressListener},
    png_palette::FileError,
    shell,
    snippets::uuid,
};

#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct MergedFile {
    pub path: String,
    /// Files that couldn't be read and are not in it.
    pub skipped: Vec<String>,
}

#[uniffi::export(with_foreign)]
pub trait FileConverter: Send + Sync {
    /// Writes the new file, or files, into `folder`. `suffix` keeps the name apart from the original's;
    /// it is empty when the new file is to take the original's name.
    fn convert(&self, source: String, folder: String, suffix: String) -> Result<Vec<String>, FileError>;
    fn merge(&self, sources: Vec<String>, folder: String) -> Result<MergedFile, FileError>;
    /// Moves a file to the Trash and says where it went.
    fn trash(&self, path: String) -> Result<String, FileError>;
}

#[derive(Clone, uniffi::Enum)]
pub enum SavePlace {
    /// Next to each original.
    Original,
    Folder { path: String },
    /// The original goes to the Trash and the new file takes its place.
    Replace,
}

#[derive(Clone, Debug, uniffi::Record)]
pub struct ConvertFailure {
    pub name: String,
    pub reason: String,
}

#[derive(Clone, Debug, Default, uniffi::Record)]
pub struct ConvertOutcome {
    /// The new files.
    pub saved: Vec<String>,
    /// Which of the sources they came from, by position.
    pub done: Vec<u32>,
    pub failed: Vec<ConvertFailure>,
    /// How many were left alone because they couldn't be made smaller.
    pub no_gain: u32,
    pub saved_bytes: i64,
    pub cancelled: bool,
}

#[derive(Clone, Copy, Debug, PartialEq, uniffi::Record)]
pub struct SizeEstimate {
    pub before: u64,
    /// Nothing if it can't be converted.
    pub after: Option<u64>,
}

fn name(path: &str) -> String {
    Path::new(path).file_name().unwrap_or_default().to_string_lossy().into()
}

fn stem(path: &str) -> String {
    Path::new(path).file_stem().unwrap_or_default().to_string_lossy().into()
}

/// A folder that is deleted again at the end.
struct Scratch(PathBuf);

impl Scratch {
    fn new() -> Result<Self, FileError> {
        let path = env::temp_dir().join(format!("kitbag-{}", uuid()));
        fs::create_dir_all(&path).map_err(failed)?;
        Ok(Self(path))
    }

    fn path(&self) -> String {
        self.0.to_string_lossy().into()
    }
}

impl Drop for Scratch {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

/// The folder a converted file is written to.
fn output_folder(source: &str, place: &SavePlace) -> Result<String, FileError> {
    if let SavePlace::Folder { path } = place {
        fs::create_dir_all(path).map_err(|e| failed(format!("couldn't be saved ({e})")))?;
        return Ok(path.clone());
    }
    let folder = Path::new(source).parent().unwrap_or(Path::new("/"));
    let text = std::ffi::CString::new(folder.as_os_str().as_encoded_bytes()).map_err(failed)?;
    // SAFETY: a valid, terminated path.
    if unsafe { libc::access(text.as_ptr(), libc::W_OK) } != 0 {
        return Err(failed("couldn't be saved (its folder is read-only)"));
    }
    Ok(folder.to_string_lossy().into())
}

/// Converts the files one after another. With `only_smaller`, a file that wouldn't shrink is left alone.
#[uniffi::export]
pub fn convert_files(
    sources: Vec<String>,
    place: SavePlace,
    only_smaller: bool,
    converter: Arc<dyn FileConverter>,
    cancel: Arc<CancelFlag>,
    listener: Arc<dyn ProgressListener>,
) -> ConvertOutcome {
    let mut all = ConvertOutcome::default();
    for (i, source) in sources.iter().enumerate() {
        if cancel.is_cancelled() {
            break;
        }
        match convert_one(source, &place, only_smaller, &*converter) {
            Ok(None) => all.no_gain += 1,
            Ok(Some((files, before, after))) => {
                all.saved.extend(files);
                all.done.push(i as u32);
                all.saved_bytes += before as i64 - after as i64;
            }
            Err(_) if cancel.is_cancelled() => break, // stopped on purpose: not the file's fault
            Err(e) => all.failed.push(ConvertFailure { name: name(source), reason: e.to_string() }),
        }
        listener.progress((i + 1) as f64);
    }
    all.cancelled = cancel.is_cancelled();
    all
}

type Converted = (Vec<String>, u64, u64);

fn convert_one(source: &str, place: &SavePlace, only_smaller: bool, c: &dyn FileConverter) -> Result<Option<Converted>, FileError> {
    let scratch = if matches!(place, SavePlace::Replace) { Some(Scratch::new()?) } else { None };
    let (folder, suffix) = match &scratch {
        Some(s) => (s.path(), ""),
        None => (output_folder(source, place)?, " "),
    };
    let before = size_on_disk(source.into());
    let mut files = c.convert(source.into(), folder, suffix.into())?;
    let after = files.iter().map(|f| size_on_disk(f.clone())).sum();
    if only_smaller && after >= before {
        files.iter().for_each(|f| drop(fs::remove_file(f)));
        return Ok(None);
    }
    if scratch.is_some() {
        files = files.iter().map(|new| replace(source, new, c)).collect::<Result<_, _>>()?;
    }
    Ok(Some((files, before, after)))
}

/// The original goes to the Trash, so it can be put back, and the new file takes its path.
fn replace(original: &str, new: &str, c: &dyn FileConverter) -> Result<String, FileError> {
    let trashed = c.trash(original.into())?;
    if let Err(e) = move_file(Path::new(new), Path::new(original)) {
        let _ = move_file(Path::new(&trashed), Path::new(original));
        return Err(failed(format!("couldn't be saved ({e})")));
    }
    Ok(original.into())
}

/// Also between disks. Never leaves half a file at `to`, and never overwrites one.
fn move_file(from: &Path, to: &Path) -> io::Result<()> {
    if to.symlink_metadata().is_ok() {
        return Err(io::ErrorKind::AlreadyExists.into());
    }
    match fs::rename(from, to) {
        Err(e) if e.kind() == io::ErrorKind::CrossesDevices => {
            let partial = to.with_added_extension("part");
            fs::copy(from, &partial)
                .and_then(|_| fs::rename(&partial, to))
                .inspect_err(|_| drop(fs::remove_file(&partial)))?;
            fs::remove_file(from)
        }
        r => r,
    }
}

/// Joins pictures and PDFs, in this order, into one PDF.
#[uniffi::export]
pub fn merge_files(
    sources: Vec<String>,
    place: SavePlace,
    converter: Arc<dyn FileConverter>,
    cancel: Arc<CancelFlag>,
) -> Result<MergedFile, FileError> {
    let folder = output_folder(sources.first().map_or("/", |s| s), &place)?;
    let merged = converter.merge(sources, folder)?;
    if cancel.is_cancelled() {
        let _ = fs::remove_file(&merged.path);
        return Err(failed("Cancelled."));
    }
    Ok(merged)
}

/// Really converts into a folder that is then deleted, to learn the true size. Several sources are
/// merged into one file.
#[uniffi::export]
pub fn estimate_size(sources: Vec<String>, merge: bool, converter: Arc<dyn FileConverter>) -> SizeEstimate {
    let before = sources.iter().map(|s| size_on_disk(s.clone())).sum();
    let work = || -> Result<u64, FileError> {
        let scratch = Scratch::new()?;
        let files = if merge {
            vec![converter.merge(sources, scratch.path())?.path]
        } else {
            let source = sources.into_iter().next().ok_or_else(|| failed("Nothing to convert."))?;
            converter.convert(source, scratch.path(), " ".into())?
        };
        Ok(files.into_iter().map(size_on_disk).sum())
    };
    SizeEstimate { before, after: work().ok() }
}

/// A folder is the sum of what is inside it.
#[uniffi::export]
pub fn size_on_disk(path: String) -> u64 {
    WalkDir::new(path)
        .follow_root_links(true)
        .into_iter()
        .filter_map(|e| e.ok()?.metadata().ok())
        .filter(fs::Metadata::is_file)
        .map(|m| m.len())
        .sum()
}

/// `name.ext`, or `name 2.ext`, `name 3.ext`… when that already exists. Without an extension it is
/// for a folder.
#[uniffi::export]
pub fn unused_path(folder: String, name: String, extension: String) -> String {
    let dot = if extension.is_empty() { "" } else { "." };
    let path = |n: u32| {
        let number = if n == 1 { String::new() } else { format!(" {n}") };
        Path::new(&folder).join(format!("{name}{number}{dot}{extension}"))
    };
    let free = (1..).map(path).find(|p| p.symlink_metadata().is_err());
    free.unwrap_or_default().to_string_lossy().into()
}

/// "a + b" for two files, "a + 3 more" for more.
#[uniffi::export]
pub fn merged_name(paths: Vec<String>) -> String {
    let short = |p: &String| stem(p).chars().take(40).collect::<String>();
    match &paths[..] {
        [] => "Merged".into(),
        [one] => short(one),
        [a, b] => format!("{} + {}", short(a), short(b)),
        [first, rest @ ..] => format!("{} + {} more", short(first), rest.len()),
    }
}

/// Puts a file or a whole folder in a zip, the way the Finder does.
#[uniffi::export]
pub fn zip_item(path: String, folder: String) -> Result<String, FileError> {
    let base = if Path::new(&path).is_dir() { name(&path) } else { stem(&path) };
    let to = unused_path(folder, if base.is_empty() { "Archive".into() } else { base }, "zip".into());
    tool("/usr/bin/ditto", &["-c", "-k", "--sequesterRsrc", "--keepParent", &path, &to], &to)?;
    Ok(to)
}

/// Turns a sound file into WAV, or else AIFF, at `to`.
#[uniffi::export]
pub fn convert_sound(path: String, to: String, wav: bool) -> Result<(), FileError> {
    let (kind, samples) = if wav { ("WAVE", "LEI16") } else { ("AIFF", "BEI16") };
    tool("/usr/bin/afconvert", &["-f", kind, "-d", samples, &path, &to], &to)
}

fn tool(program: &str, args: &[&str], makes: &str) -> Result<(), FileError> {
    let result = shell::stream(program, args, &HashMap::new(), Default::default(), None, &None);
    let why = match result {
        Some(r) if r.ok() => return Ok(()),
        Some(r) => r.output.trim().to_string(),
        None => String::new(),
    };
    let _ = fs::remove_file(makes);
    let start = why.char_indices().rev().nth(119).map_or(0, |(i, _)| i);
    Err(failed(format!("couldn't be saved ({})", if why.is_empty() { "conversion failed" } else { &why[start..] })))
}

// Pasted items: each is a small file in a folder of its own, so names stay clean

fn new_file(root: &str, name: &str, data: &[u8]) -> Result<String, FileError> {
    let folder = Path::new(root).join(uuid());
    fs::create_dir_all(&folder).map_err(failed)?;
    let file = folder.join(name);
    write_whole(&file, data, None).map_err(failed)?;
    Ok(file.to_string_lossy().into())
}

/// A short label that is safe in a file name.
fn label(text: &str) -> String {
    let text: String = text.chars().map(|c| if "/:\\\n\r\t\0".contains(c) { ' ' } else { c }).collect();
    let short = text.trim().chars().take(32).collect::<String>().trim().to_string();
    short.trim_start_matches('.').to_string() // not a hidden file
}

/// Keeps pasted text: a web link as a link file, anything else as a text file.
#[uniffi::export]
pub fn keep_pasted_text(root: String, text: String) -> Result<String, FileError> {
    let text = text.trim();
    if is_web_link(text) {
        return keep_pasted_link(root, text.into());
    }
    let name = Some(label(text)).filter(|l| !l.is_empty()).unwrap_or_else(|| "Pasted text".into());
    new_file(&root, &format!("{name}.txt"), text.as_bytes())
}

/// Keeps a link as a `.webloc` file, which opens it when double-clicked.
#[uniffi::export]
pub fn keep_pasted_link(root: String, link: String) -> Result<String, FileError> {
    let rest = link.split_once("://").map_or(link.as_str(), |(_, r)| r);
    let place = rest.split(['/', '?', '#']).next().unwrap_or(rest);
    let host = place.rsplit('@').next().unwrap_or(place).split(':').next().unwrap_or(place);
    let host = if link.contains("://") && !host.is_empty() { host } else { &link };
    let mut data = Vec::new();
    let values = plist::Dictionary::from_iter([("URL".to_string(), plist::Value::from(link.clone()))]);
    plist::Value::from(values).to_writer_xml(&mut data).map_err(failed)?;
    new_file(&root, &format!("{}.webloc", label(&format!("Link – {host}"))), &data)
}

#[uniffi::export]
pub fn keep_pasted_image(root: String, png: Vec<u8>) -> Result<String, FileError> {
    new_file(&root, "Pasted image.png", &png)
}

/// Only if the whole text is one.
fn is_web_link(text: &str) -> bool {
    let scheme = text.split_once(':').map(|(s, rest)| (s.to_ascii_lowercase(), rest));
    !text.contains(char::is_whitespace)
        && scheme.is_some_and(|(s, rest)| match s.as_str() {
            "http" | "https" | "ftp" => rest.strip_prefix("//").is_some_and(|r| !r.is_empty()),
            "mailto" => !rest.is_empty(),
            _ => false,
        })
}

/// Deletes pasted items older than a week.
#[uniffi::export]
pub fn clean_old_pastes(root: String) {
    let old = SystemTime::now() - Duration::from_secs(7 * 24 * 3600);
    for folder in fs::read_dir(root).into_iter().flatten().flatten() {
        if folder.metadata().and_then(|m| m.modified()).is_ok_and(|m| m < old) {
            let _ = fs::remove_dir_all(folder.path());
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::Mutex;

    /// "Converts" by writing half of a file, or twice of it when asked to grow.
    struct Fake {
        grow: bool,
        bin: PathBuf,
        cancel: Arc<CancelFlag>,
    }

    impl FileConverter for Fake {
        fn convert(&self, source: String, folder: String, suffix: String) -> Result<Vec<String>, FileError> {
            if source.contains("bad") {
                return Err(failed("can't be read"));
            }
            if source.contains("stop") {
                self.cancel.cancel();
                return Err(failed("Cancelled."));
            }
            let data = fs::read(&source).map_err(failed)?;
            let to = unused_path(folder, format!("{}{}", stem(&source), suffix.trim_end()), "out".into());
            fs::write(&to, if self.grow { [&data[..], &data].concat() } else { data[..data.len() / 2].into() }).map_err(failed)?;
            Ok(vec![to])
        }
        fn merge(&self, sources: Vec<String>, folder: String) -> Result<MergedFile, FileError> {
            let to = unused_path(folder, merged_name(sources), "pdf".into());
            fs::write(&to, "pdf").map_err(failed)?;
            Ok(MergedFile { path: to, skipped: vec![] })
        }
        fn trash(&self, path: String) -> Result<String, FileError> {
            let to = self.bin.join(name(&path));
            fs::rename(path, &to).map_err(failed)?;
            Ok(to.to_string_lossy().into())
        }
    }

    #[derive(Default)]
    struct Heard(Mutex<Vec<f64>>);
    impl ProgressListener for Heard {
        fn progress(&self, value: f64) {
            self.0.lock().unwrap().push(value);
        }
    }

    fn setup(grow: bool) -> (tempfile::TempDir, Arc<Fake>, Arc<CancelFlag>, impl Fn(&str) -> String) {
        let dir = tempfile::tempdir().unwrap();
        let bin = dir.path().join("bin");
        fs::create_dir(&bin).unwrap();
        let cancel = CancelFlag::new();
        let root = dir.path().to_path_buf();
        let file = move |n: &str| {
            fs::write(root.join(n), "0123456789").unwrap();
            root.join(n).to_string_lossy().to_string()
        };
        (dir, Arc::new(Fake { grow, bin, cancel: cancel.clone() }), cancel, file)
    }

    #[test]
    fn converts_a_batch() {
        let (dir, fake, cancel, file) = setup(false);
        let heard = Arc::new(Heard::default());
        let out = convert_files(vec![file("a.txt"), file("bad.txt"), file("c.txt")], SavePlace::Original, false, fake, cancel, heard.clone());
        assert_eq!((out.done, out.saved_bytes, out.failed.len(), out.cancelled), (vec![0, 2], 10, 1, false));
        assert_eq!((out.failed[0].name.as_str(), out.failed[0].reason.as_str()), ("bad.txt", "can't be read"));
        assert!(dir.path().join("a.out").exists() && *heard.0.lock().unwrap() == [1.0, 2.0, 3.0]);
    }

    #[test]
    fn replaces_keeps_and_cancels() {
        let (dir, fake, cancel, file) = setup(false);
        let heard = Arc::new(Heard::default());
        let a = file("a.txt");
        let out = convert_files(vec![a.clone()], SavePlace::Replace, true, fake, cancel, heard.clone());
        assert_eq!(out.saved, std::slice::from_ref(&a));
        assert_eq!(fs::read_to_string(&a).unwrap(), "01234");
        assert_eq!(fs::read_to_string(dir.path().join("bin/a.txt")).unwrap(), "0123456789");

        let (dir, fake, cancel, file) = setup(true); // would get bigger: nothing changes
        let out = convert_files(vec![file("a.txt")], SavePlace::Replace, true, fake, cancel, heard.clone());
        assert_eq!((out.no_gain, out.saved.len()), (1, 0));
        assert!(dir.path().join("a.txt").exists() && fs::read_dir(dir.path().join("bin")).unwrap().count() == 0);

        let (_dir, fake, cancel, file) = setup(false);
        let out = convert_files(vec![file("a.txt"), file("stop"), file("c.txt")], SavePlace::Original, false, fake, cancel, heard);
        assert!(out.cancelled && out.failed.is_empty() && out.done == [0]);
    }

    #[test]
    fn estimates_and_merges() {
        let (dir, fake, cancel, file) = setup(false);
        let (a, b) = (file("a.txt"), file("b.txt"));
        assert_eq!(estimate_size(vec![a.clone()], false, fake.clone()), SizeEstimate { before: 10, after: Some(5) });
        assert_eq!(estimate_size(vec![a.clone(), b.clone()], true, fake.clone()).after, Some(3));
        assert_eq!(estimate_size(vec![file("bad")], false, fake.clone()).after, None);
        let m = merge_files(vec![a.clone(), b.clone()], SavePlace::Original, fake.clone(), cancel.clone()).unwrap();
        assert_eq!(name(&m.path), "a + b.pdf");
        cancel.cancel();
        assert!(merge_files(vec![a.clone(), b, a], SavePlace::Original, fake, cancel).is_err());
        assert!(!dir.path().join("a + 2 more.pdf").exists());
    }

    #[test]
    fn zips_and_reports_errors() {
        let (dir, _, _, file) = setup(false);
        let folder = dir.path().to_string_lossy().to_string();
        let zip = zip_item(file("a.txt"), folder.clone()).unwrap();
        assert!(zip.ends_with("/a.zip") && size_on_disk(zip) > 0);
        let to = format!("{folder}/x.wav");
        let e = convert_sound(file("no-sound.m4a"), to.clone(), true).unwrap_err().to_string();
        assert!(e.starts_with("couldn't be saved (") && !Path::new(&to).exists(), "{e}");
        assert_eq!(size_on_disk(folder), 20 + fs::metadata(dir.path().join("a.zip")).unwrap().len());
    }

    #[test]
    fn keeps_pasted_items() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().to_string_lossy().to_string();
        let text = keep_pasted_text(root.clone(), " notes: a/b\nmore ".into()).unwrap();
        assert_eq!((name(&text).as_str(), fs::read_to_string(&text).unwrap().as_str()), ("notes  a b more.txt", "notes: a/b\nmore"));
        assert_eq!(name(&keep_pasted_text(root.clone(), "///".into()).unwrap()), "Pasted text.txt");
        let link = keep_pasted_text(root.clone(), "https://me@www.example.com:80/a?b".into()).unwrap();
        assert_eq!(name(&link), "Link – www.example.com.webloc");
        let saved = plist::Value::from_file(&link).unwrap();
        assert_eq!(saved.as_dictionary().unwrap()["URL"].as_string(), Some("https://me@www.example.com:80/a?b"));
        for no in ["see https://a.b", "file:///etc", "https://", "note:x"] {
            assert!(!is_web_link(no), "{no}");
        }
        assert!(is_web_link("mailto:a@b.c"));
        let old = Path::new(&text).parent().unwrap();
        let week = SystemTime::now() - Duration::from_secs(8 * 24 * 3600);
        fs::File::open(old).unwrap().set_modified(week).unwrap();
        clean_old_pastes(root);
        assert!(!old.exists() && Path::new(&link).exists());
    }
}
