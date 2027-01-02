//! Encrypted files: the `.kbak` backup and `secrets.kbs`, which holds Kitbag's own secrets.
//!
//! ```text
//! "KBAK" | version (1) | mode (1) | [password mode: rounds (4, big endian) | salt (16)] | sealed box
//! "KSEC" | version (1) | sealed box
//! ```
//!
//! A sealed box is AES-256-GCM: nonce (12), data, tag (16). The header is authenticated too, so it
//! can't be altered unnoticed.
//!
//! Backup modes:
//! - password: the key comes from the password with PBKDF2-HMAC-SHA256 (600,000 rounds, random
//!   salt). Works on any Mac, and nobody can open it without the password.
//! - this Mac: a random key kept in this Mac's secrets file. Opens only here.

use std::{collections::HashMap, fs, io, path::Path};

use aes_gcm::{
    Aes256Gcm, KeyInit, Nonce,
    aead::{Aead, Payload},
};
use hkdf::Hkdf;
use sha2::Sha256;
use unicode_segmentation::UnicodeSegmentation;

use crate::files::{private_folder, write_whole};

const VERSION: u8 = 1;
const ROUNDS: u32 = 600_000;
const SALT: usize = 16;

#[derive(Clone, Copy, Debug, PartialEq, uniffi::Enum)]
pub enum BackupMode {
    Device,
    Password,
}

#[derive(Debug, PartialEq, thiserror::Error, uniffi::Error)]
pub enum SealError {
    #[error("not one of Kitbag's files")]
    NotRecognized,
    #[error("made by a newer version")]
    Newer,
    #[error("needs a password")]
    NeedsPassword,
    #[error("the password is too short")]
    WeakPassword,
    /// The key or password is wrong, or the file is damaged.
    #[error("couldn't be opened")]
    Locked,
    #[error("{message}")]
    Failed { message: String },
}

use SealError::{Locked, NeedsPassword, Newer, NotRecognized, WeakPassword};

impl From<io::Error> for SealError {
    fn from(e: io::Error) -> Self {
        SealError::Failed { message: e.to_string() }
    }
}

fn random<const N: usize>() -> Result<[u8; N], SealError> {
    let mut bytes = [0; N];
    getrandom::fill(&mut bytes).map_err(|_| SealError::Failed { message: "No random numbers available.".into() })?;
    Ok(bytes)
}

/// A new random 256-bit key.
#[uniffi::export]
pub fn new_key() -> Result<Vec<u8>, SealError> {
    random::<32>().map(Into::into)
}

fn cipher(key: &[u8]) -> Result<Aes256Gcm, SealError> {
    Aes256Gcm::new_from_slice(key).map_err(|_| Locked)
}

fn seal(mut header: Vec<u8>, plain: &[u8], key: &[u8]) -> Result<Vec<u8>, SealError> {
    let nonce = random::<12>()?;
    let sealed = cipher(key)?.encrypt(&Nonce::from(nonce), Payload { msg: plain, aad: &header }).map_err(|_| Locked)?;
    header.extend(nonce);
    header.extend(sealed);
    Ok(header)
}

fn unseal(file: &[u8], header: usize, key: &[u8]) -> Result<Vec<u8>, SealError> {
    let (header, rest) = file.split_at(header);
    let (nonce, sealed) = rest.split_first_chunk::<12>().ok_or(Locked)?;
    cipher(key)?.decrypt(&Nonce::from(*nonce), Payload { msg: sealed, aad: header }).map_err(|_| Locked)
}

fn password_key(password: &str, salt: &[u8], rounds: u32) -> [u8; 32] {
    pbkdf2::pbkdf2_hmac_array::<Sha256, 32>(password.as_bytes(), salt, rounds)
}

// Backups

#[uniffi::export]
pub fn backup_mode(file: Vec<u8>) -> Option<BackupMode> {
    match file.get(..6)? {
        [b'K', b'B', b'A', b'K', _, 0] => Some(BackupMode::Device),
        [b'K', b'B', b'A', b'K', _, 1] => Some(BackupMode::Password),
        _ => None,
    }
}

/// Compresses and seals a backup with the password or, without one, with this Mac's key.
#[uniffi::export]
pub fn seal_backup(plain: Vec<u8>, password: Option<String>, device_key: Option<Vec<u8>>) -> Result<Vec<u8>, SealError> {
    let mut header = b"KBAK".to_vec();
    header.push(VERSION);
    let key = if let Some(password) = password {
        if password.graphemes(true).count() < 8 {
            return Err(WeakPassword);
        }
        let salt = random::<SALT>()?;
        header.push(1);
        header.extend(ROUNDS.to_be_bytes());
        header.extend(salt);
        password_key(&password, &salt, ROUNDS).to_vec()
    } else {
        header.push(0);
        device_key.ok_or(Locked)?
    };
    seal(header, &lzfse::compress(&plain)?, &key)
}

#[uniffi::export]
pub fn open_backup(file: Vec<u8>, password: Option<String>, device_key: Option<Vec<u8>>) -> Result<Vec<u8>, SealError> {
    let mode = backup_mode(file.clone()).filter(|_| file.len() > 6).ok_or(NotRecognized)?;
    if file[4] > VERSION {
        return Err(Newer);
    }
    let plain = match mode {
        BackupMode::Device => unseal(&file, 6, &device_key.ok_or(Locked)?)?,
        BackupMode::Password => {
            let header = 6 + 4 + SALT;
            if file.len() <= header {
                return Err(NotRecognized);
            }
            let password = password.ok_or(NeedsPassword)?;
            let rounds = u32::from_be_bytes([file[6], file[7], file[8], file[9]]);
            if !(100_000..=10_000_000).contains(&rounds) {
                return Err(NotRecognized);
            }
            unseal(&file, header, &password_key(&password, &file[10..header], rounds))?
        }
    };
    lzfse::expand(&plain)
}

/// Apple's LZFSE, from the system's libcompression.
mod lzfse {
    use super::SealError;

    const LZFSE: u32 = 0x801;

    #[link(name = "compression")]
    unsafe extern "C" {
        fn compression_encode_buffer(out: *mut u8, room: usize, data: *const u8, len: usize, scratch: *mut u8, kind: u32) -> usize;
        fn compression_decode_buffer(out: *mut u8, room: usize, data: *const u8, len: usize, scratch: *mut u8, kind: u32) -> usize;
    }

    pub fn compress(data: &[u8]) -> Result<Vec<u8>, SealError> {
        // Data that can't be made smaller grows a little.
        let mut out = vec![0; data.len() + data.len() / 8 + 4096];
        // SAFETY: both buffers are valid for the lengths given; no scratch buffer is allowed.
        let n = unsafe {
            compression_encode_buffer(out.as_mut_ptr(), out.len(), data.as_ptr(), data.len(), std::ptr::null_mut(), LZFSE)
        };
        if n == 0 {
            return Err(SealError::Failed { message: "Couldn't compress the backup.".into() });
        }
        out.truncate(n);
        Ok(out)
    }

    pub fn expand(data: &[u8]) -> Result<Vec<u8>, SealError> {
        let mut room = data.len().saturating_mul(4).max(1 << 16);
        loop {
            let mut out = vec![0; room];
            // SAFETY: as above.
            let n = unsafe {
                compression_decode_buffer(out.as_mut_ptr(), room, data.as_ptr(), data.len(), std::ptr::null_mut(), LZFSE)
            };
            // A full buffer means there may be more.
            if n < room {
                out.truncate(n);
                return if n == 0 { Err(SealError::Locked) } else { Ok(out) };
            }
            room = room.checked_mul(2).filter(|r| *r <= 1 << 34).ok_or(SealError::Locked)?;
        }
    }
}

// Kitbag's own secrets

/// The key comes from this Mac's hardware ID, so the file is no use on another Mac.
fn secrets_key(machine: &str) -> Result<[u8; 32], SealError> {
    let mut key = [0; 32];
    Hkdf::<Sha256>::new(Some(b"com.irahuldutta.Kitbag.secrets.v1"), machine.as_bytes())
        .expand(b"file", &mut key)
        .map_err(|_| Locked)?;
    Ok(key)
}

/// `None` only when there is no file: one that can't be opened is an error, so it is never
/// mistaken for "empty".
#[uniffi::export]
pub fn read_secrets(path: String, machine: String) -> Result<Option<HashMap<String, Vec<u8>>>, SealError> {
    let file = match fs::read(&path) {
        Ok(file) => file,
        Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(None),
        Err(e) => return Err(e.into()),
    };
    if file.len() <= 5 || !file.starts_with(b"KSEC") {
        return Err(NotRecognized);
    }
    if file[4] > VERSION {
        return Err(Newer);
    }
    let plain = unseal(&file, 5, &secrets_key(&machine)?)?;
    let values = plist::Value::from_reader(io::Cursor::new(plain)).ok().and_then(plist::Value::into_dictionary);
    let secrets = values.ok_or(Locked)?.into_iter().map(|(k, v)| Some((k, v.into_data()?)));
    secrets.collect::<Option<_>>().map(Some).ok_or(Locked)
}

#[uniffi::export]
pub fn write_secrets(path: String, machine: String, secrets: HashMap<String, Vec<u8>>) -> Result<(), SealError> {
    let values: plist::Dictionary = secrets.into_iter().map(|(k, v)| (k, plist::Value::Data(v))).collect();
    let mut plain = Vec::new();
    plist::Value::Dictionary(values)
        .to_writer_binary(&mut plain)
        .map_err(|e| SealError::Failed { message: e.to_string() })?;
    let mut header = b"KSEC".to_vec();
    header.push(VERSION);
    let file = seal(header, &plain, &secrets_key(&machine)?)?;
    let path = Path::new(&path);
    private_folder(path.parent().unwrap_or(Path::new("/")))?;
    Ok(write_whole(path, &file, Some(0o600))?)
}

/// Kitbag's own backups in a folder beyond the newest `keep`; other files are never among them.
#[uniffi::export]
pub fn old_backups(folder: String, extension: String, keep: u32) -> Vec<String> {
    let files = std::fs::read_dir(folder).into_iter().flatten().flatten().map(|f| f.path());
    let ours = files.filter(|p| {
        let name = p.file_name().unwrap_or_default().to_string_lossy();
        name.starts_with("Kitbag ") && p.extension().is_some_and(|e| *e == *extension)
    });
    let mut ours: Vec<_> = ours.map(|p| (p.metadata().and_then(|m| m.modified()).ok(), p)).collect();
    ours.sort_by(|a, b| b.cmp(a));
    ours.into_iter().skip(keep.max(1) as usize).map(|(_, p)| p.to_string_lossy().into()).collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::PermissionsExt;

    /// Written by the Swift code that came before this one.
    const PASSWORD: &[u8] = include_bytes!("../tests/fixtures/password.kbak");
    const DEVICE: &[u8] = include_bytes!("../tests/fixtures/device.kbak");
    const SECRETS: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fixtures/secrets.kbs");

    fn sample() -> Vec<u8> {
        "otpauth://totp/x?secret=JBSWY3DPEHPK3PXP\n".repeat(400).into()
    }

    #[test]
    fn opens_backups_made_before() {
        assert_eq!(open_backup(PASSWORD.into(), Some("correct horse".into()), None).unwrap(), sample());
        assert_eq!(open_backup(DEVICE.into(), None, Some(vec![7; 32])).unwrap(), sample());
        assert_eq!(open_backup(DEVICE.into(), None, Some(vec![8; 32])), Err(Locked));
        assert_eq!(open_backup(PASSWORD.into(), None, None), Err(NeedsPassword));
        assert_eq!(open_backup(PASSWORD.into(), Some("wrong horse".into()), None), Err(Locked));
        for cut in [0, 5, 6, 12, 26, 30] {
            assert!(open_backup(PASSWORD[..cut].into(), Some("correct horse".into()), None).is_err());
        }
    }

    #[test]
    fn seals_and_opens() {
        let noise: Vec<u8> = (0..300_000u32).map(|i| (i.wrapping_mul(2_654_435_761) >> 13) as u8).collect();
        for data in [sample(), noise, b"a".to_vec()] {
            let file = seal_backup(data.clone(), None, Some(vec![1; 32])).unwrap();
            assert_eq!(open_backup(file, None, Some(vec![1; 32])).unwrap(), data);
        }
        assert_eq!(seal_backup(sample(), Some("short".into()), None), Err(WeakPassword));
        let mut newer = DEVICE.to_vec();
        newer[4] = 2;
        assert_eq!(open_backup(newer, None, Some(vec![7; 32])), Err(Newer));
    }

    #[test]
    fn secrets_written_before_still_open() {
        let all = read_secrets(SECRETS.into(), "MAC-1".into()).unwrap().unwrap();
        assert_eq!(all["backupPassword"], b"hunter22");
        assert_eq!(all["backupDeviceKey"], [9; 32]);
        assert_eq!(read_secrets(SECRETS.into(), "MAC-2".into()), Err(Locked));

        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("new/secrets.kbs");
        let text = path.to_string_lossy().to_string();
        assert_eq!(read_secrets(text.clone(), "M".into()), Ok(None));
        write_secrets(text.clone(), "M".into(), all.clone()).unwrap();
        assert_eq!(read_secrets(text, "M".into()), Ok(Some(all)));
        assert_eq!(fs::metadata(path).unwrap().permissions().mode() & 0o777, 0o600);
    }

    #[test]
    fn old_backups_are_ours_only() {
        let dir = tempfile::tempdir().unwrap();
        let start = std::time::SystemTime::UNIX_EPOCH;
        for (i, name) in ["Kitbag 1.kbak", "Kitbag 2.kbak", "Kitbag 3.kbak", "Kitbag 0.txt", "Other.kbak"].iter().enumerate() {
            let file = std::fs::File::create(dir.path().join(name)).unwrap();
            file.set_modified(start + std::time::Duration::from_secs(1000 * i as u64)).unwrap();
        }
        let old = |keep| old_backups(dir.path().to_string_lossy().into(), "kbak".into(), keep);
        assert_eq!(old(2), [dir.path().join("Kitbag 1.kbak").to_string_lossy()]);
        assert_eq!((old(0).len(), old(9).len()), (2, 0));
    }
}
