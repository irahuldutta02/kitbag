//! Writing files in one step, so a crash never leaves half a file.

use std::{
    fs,
    io::{self, Write},
    os::unix::fs::{OpenOptionsExt, PermissionsExt},
    path::Path,
    sync::atomic::{AtomicU32, Ordering},
};

use crate::png_palette::FileError;

pub fn failed(message: impl ToString) -> FileError {
    FileError::Failed { message: message.to_string() }
}

/// Replaces a file in one step. A linked file stays a link. `mode` is its permissions; without
/// one, a file that exists keeps its own.
pub fn write_whole(path: &Path, data: &[u8], mode: Option<u32>) -> io::Result<()> {
    static NEXT: AtomicU32 = AtomicU32::new(0);
    let target = fs::canonicalize(path).unwrap_or_else(|_| path.into());
    let existing = fs::metadata(&target).ok().map(|m| m.permissions().mode() & 0o7777);
    let name = target.file_name().unwrap_or_default().to_string_lossy();
    let n = NEXT.fetch_add(1, Ordering::Relaxed);
    let scratch = target.with_file_name(format!(".{name}.kitbag-{}-{n}", std::process::id()));
    let write = || -> io::Result<()> {
        // Private from the first byte, whatever it becomes afterwards.
        let mut file = fs::OpenOptions::new().write(true).create_new(true).mode(0o600).open(&scratch)?;
        file.write_all(data)?;
        file.set_permissions(fs::Permissions::from_mode(mode.or(existing).unwrap_or(0o644)))?;
        fs::rename(&scratch, &target)
    };
    write().inspect_err(|_| drop(fs::remove_file(&scratch)))
}

/// Writes a file only you can read, making its folder (also private) if needed.
#[uniffi::export]
pub fn write_private_file(path: String, data: Vec<u8>) -> Result<(), FileError> {
    let path = Path::new(&path);
    private_folder(path.parent().unwrap_or(Path::new("/"))).map_err(failed)?;
    write_whole(path, &data, Some(0o600)).map_err(failed)
}

/// Makes a folder only you can open. One that is already there is left as it is.
pub fn private_folder(path: &Path) -> io::Result<()> {
    use std::os::unix::fs::DirBuilderExt;
    fs::DirBuilder::new().recursive(true).mode(0o700).create(path)
}
