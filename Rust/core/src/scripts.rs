//! The files in the Script Runner's folder.

use std::{
    cmp::Ordering,
    collections::VecDeque,
    fs,
    io::Write,
    path::{Path, PathBuf},
};

use crate::{
    files::{failed, write_whole},
    filter::fold,
    png_palette::FileError,
};

/// Dependency and cache folders: their files aren't scripts you wrote.
const SKIPPED: &[&str] = &["node_modules", "venv", "env", "__pycache__", "site-packages", "Library"];
const EXTENSIONS: &[&str] = &["py", "pyw", "js", "mjs", "cjs"];
const MAX_DEPTH: usize = 4;
const MAX_SCRIPTS: usize = 500;
const MAX_SIZE: u64 = 2_000_000;

fn is_script(path: &Path) -> bool {
    path.extension().is_some_and(|e| EXTENSIONS.iter().any(|x| e.eq_ignore_ascii_case(x)))
}

/// Paths, inside `folder`, of every Python and JavaScript file in it and its subfolders, sorted.
/// Limited in depth and number, so choosing a huge folder by mistake stays quick.
#[uniffi::export]
pub fn scan_scripts(folder: String) -> Vec<String> {
    let root = PathBuf::from(folder);
    let mut found = Vec::new();
    let mut visited = 0;
    let mut queue = VecDeque::from([(String::new(), 0)]);
    while let Some((relative, depth)) = queue.pop_front() {
        let Ok(entries) = fs::read_dir(root.join(&relative)) else { continue };
        let mut names: Vec<String> = entries.flatten().filter_map(|e| e.file_name().into_string().ok()).collect();
        names.sort();
        for name in names.iter().filter(|n| !n.starts_with('.')) {
            visited += 1;
            if found.len() >= MAX_SCRIPTS || visited > 20_000 {
                queue.clear();
                break;
            }
            let inside = if relative.is_empty() { name.clone() } else { format!("{relative}/{name}") };
            let path = root.join(&inside);
            let Ok(info) = fs::metadata(&path) else { continue }; // a broken link
            if info.is_dir() {
                // Linked folders aren't followed, so a link back to a parent can't loop.
                if !path.is_symlink() && depth < MAX_DEPTH && !SKIPPED.contains(&name.as_str()) {
                    queue.push_back((inside, depth + 1));
                }
            } else if is_script(&path) {
                found.push(inside);
            }
        }
    }
    found.sort_by(|a, b| natural_order(a, b));
    found
}

/// The Finder's order: case and accents don't matter, and "2" comes before "10".
pub fn natural_order(a: &str, b: &str) -> Ordering {
    let (fa, fb) = (fold(a), fold(b));
    let (mut x, mut y) = (fa.as_str(), fb.as_str());
    loop {
        let (Some(p), Some(q)) = (x.chars().next(), y.chars().next()) else {
            return x.len().cmp(&y.len()).then_with(|| a.cmp(b));
        };
        let order = if p.is_ascii_digit() && q.is_ascii_digit() {
            let number = |s: &str| s.find(|c: char| !c.is_ascii_digit()).unwrap_or(s.len());
            let (n, m) = (number(x), number(y));
            let (i, j) = (x[..n].trim_start_matches('0'), y[..m].trim_start_matches('0'));
            let order = i.len().cmp(&j.len()).then_with(|| i.cmp(j));
            (x, y) = (&x[n..], &y[m..]);
            order
        } else {
            (x, y) = (&x[p.len_utf8()..], &y[q.len_utf8()..]);
            p.cmp(&q)
        };
        if order.is_ne() {
            return order;
        }
    }
}

#[uniffi::export]
pub fn read_script(path: String) -> Result<String, FileError> {
    if fs::metadata(&path).map_err(failed)?.len() > MAX_SIZE {
        return Err(failed("This file is too large to edit here."));
    }
    // Anything that isn't UTF-8 would be damaged by saving it back.
    String::from_utf8(fs::read(&path).map_err(failed)?)
        .map_err(|_| failed("This file isn't UTF-8 text, so it can't be edited here."))
}

/// Saves in one step: a linked file stays a link and an executable script stays executable.
#[uniffi::export]
pub fn write_script(path: String, text: String) -> Result<(), FileError> {
    write_whole(Path::new(&path), text.as_bytes(), None).map_err(failed)
}

/// A usable file name for a new or renamed script. Adds `extension` when the typed name has no
/// script extension; `None` if the name can't be used.
#[uniffi::export]
pub fn script_file_name(typed: String, extension: String) -> Option<String> {
    let name = typed.trim();
    if name.is_empty() || name.starts_with('.') || name.contains(['/', ':']) {
        return None;
    }
    Some(if is_script(Path::new(name)) { name.into() } else { format!("{name}.{extension}") })
}

/// Makes a new file, never replacing one.
#[uniffi::export]
pub fn create_script(path: String, text: String) -> Result<(), FileError> {
    let path = Path::new(&path);
    path.parent().map_or(Ok(()), fs::create_dir_all).map_err(failed)?;
    let mut file = fs::OpenOptions::new().write(true).create_new(true).open(path).map_err(|e| {
        if e.kind() == std::io::ErrorKind::AlreadyExists {
            let name = path.file_name().unwrap_or_default().to_string_lossy();
            failed(format!("A file named {name} already exists."))
        } else {
            failed(e)
        }
    })?;
    file.write_all(text.as_bytes()).map_err(failed)
}

// For a backup

/// The scripts in a folder and their paths inside it, as a property list.
#[uniffi::export]
pub fn export_scripts(folder: String) -> Result<Vec<u8>, FileError> {
    let root = PathBuf::from(&folder);
    let mut files = plist::Dictionary::new();
    for path in scan_scripts(folder) {
        if let Ok(data) = fs::read(root.join(&path)) && data.len() as u64 <= MAX_SIZE {
            files.insert(path, plist::Value::Data(data));
        }
    }
    let mut out = Vec::new();
    plist::Value::from(files).to_writer_binary(&mut out).map_err(failed)?;
    Ok(out)
}

/// Writes back the scripts that aren't there; files that exist are never changed. If the folder
/// can't be made (it came from another Mac), `fallback` is used. Returns how many were written.
#[uniffi::export]
pub fn restore_scripts(data: Vec<u8>, folder: String, fallback: String) -> Result<u32, FileError> {
    let files = plist::Value::from_reader(std::io::Cursor::new(data)).ok().and_then(plist::Value::into_dictionary);
    let files = files.ok_or_else(|| failed("The scripts in this backup can't be read."))?;
    if files.is_empty() {
        return Ok(0);
    }
    let root = if fs::create_dir_all(&folder).is_ok() { folder } else { fallback };
    let mut written = 0;
    for (path, data) in files {
        let (inside, Some(data)) = (Path::new(&path), data.into_data()) else { continue };
        // Only script files, and never outside the folder.
        let safe = inside.components().all(|c| matches!(c, std::path::Component::Normal(_)));
        let target = Path::new(&root).join(inside);
        if !safe || !is_script(inside) || target.symlink_metadata().is_ok() {
            continue;
        }
        fs::create_dir_all(target.parent().unwrap_or(Path::new("/"))).map_err(failed)?;
        write_whole(&target, &data, None).map_err(failed)?;
        written += 1;
    }
    Ok(written)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::{PermissionsExt, symlink};

    #[test]
    fn scans_in_finder_order() {
        let dir = tempfile::tempdir().unwrap();
        for p in ["b10.py", "b2.py", "A.JS", "notes.txt", ".x.py", "venv/v.py", "t/c.mjs"] {
            let p = dir.path().join(p);
            fs::create_dir_all(p.parent().unwrap()).unwrap();
            fs::write(p, "").unwrap();
        }
        symlink(dir.path(), dir.path().join("loop")).unwrap();
        assert_eq!(scan_scripts(dir.path().to_string_lossy().into()), ["A.JS", "b2.py", "b10.py", "t/c.mjs"]);
        assert!(scan_scripts("/nonexistent".into()).is_empty());
    }

    #[test]
    fn saving_keeps_links_and_permissions() {
        let dir = tempfile::tempdir().unwrap();
        let (real, link) = (dir.path().join("a.py"), dir.path().join("l.py"));
        fs::write(&real, "old").unwrap();
        fs::set_permissions(&real, fs::Permissions::from_mode(0o755)).unwrap();
        symlink(&real, &link).unwrap();
        write_script(link.to_string_lossy().into(), "new".into()).unwrap();
        assert!(link.is_symlink());
        assert_eq!(read_script(real.to_string_lossy().into()).unwrap(), "new");
        assert_eq!(fs::metadata(&real).unwrap().permissions().mode() & 0o777, 0o755);
        assert_eq!(fs::read_dir(dir.path()).unwrap().count(), 2);
        assert!(create_script(real.to_string_lossy().into(), "x".into()).is_err());
        fs::write(&real, [0xff, 0xfe]).unwrap();
        assert!(read_script(real.to_string_lossy().into()).is_err());
    }

    #[test]
    fn backs_up_and_restores() {
        let (from, to) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
        let path = |d: &tempfile::TempDir| d.path().to_string_lossy().to_string();
        fs::create_dir(from.path().join("tools")).unwrap();
        fs::write(from.path().join("tools/a.py"), "new").unwrap();
        fs::write(from.path().join("b.js"), "new").unwrap();
        fs::write(to.path().join("b.js"), "mine").unwrap();
        let data = export_scripts(path(&from)).unwrap();
        assert_eq!(restore_scripts(data, path(&to), String::new()).unwrap(), 1);
        assert_eq!(fs::read_to_string(to.path().join("tools/a.py")).unwrap(), "new");
        assert_eq!(fs::read_to_string(to.path().join("b.js")).unwrap(), "mine");
        let mut bad = plist::Dictionary::new();
        for p in ["../x.py", "/tmp/kitbag-x.py", "notes.txt"] {
            bad.insert(p.into(), plist::Value::Data(vec![1]));
        }
        let mut data = Vec::new();
        plist::Value::from(bad).to_writer_xml(&mut data).unwrap();
        assert_eq!(restore_scripts(data, "/dev/null/x".into(), path(&to)).unwrap(), 0);
        assert!(restore_scripts(b"?".to_vec(), path(&to), String::new()).is_err());
    }
}
