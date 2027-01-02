//! The clipboard history on disk: `history.json` plus one payload file for each heavy item.

use std::{
    collections::HashMap,
    fs, io,
    path::{Path, PathBuf},
    time::{Duration, SystemTime},
};

use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};

use crate::{
    files::{failed, private_folder, write_whole},
    png_palette::FileError,
};

/// The history's dates count from 2001, as Apple's do.
const YEAR_2001: f64 = 978_307_200.0;

#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize, uniffi::Enum)]
#[serde(rename_all = "lowercase")]
pub enum ClipType {
    Text,
    Image,
    Files,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize, uniffi::Record)]
#[serde(rename_all = "camelCase")]
pub struct ClipRecord {
    pub id: String,
    pub kind: ClipType,
    pub text: String,
    pub hash: String,
    /// Seconds since 2001.
    pub date: f64,
    pub pinned: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub app: Option<String>,
    pub has_payload: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub detail: Option<String>,
}

fn index(folder: &str) -> PathBuf {
    Path::new(folder).join("history.json")
}

fn payload_path(folder: &str, id: &str) -> PathBuf {
    Path::new(folder).join(format!("{id}.clip"))
}

/// Makes the folder (only you can open it) and reads the history.
#[uniffi::export]
pub fn open_clips(folder: String) -> Vec<ClipRecord> {
    let _ = private_folder(Path::new(&folder));
    fs::read(index(&folder)).ok().and_then(|d| serde_json::from_slice(&d).ok()).unwrap_or_default()
}

#[uniffi::export]
pub fn save_clips(folder: String, items: Vec<ClipRecord>) -> Result<(), FileError> {
    let data = serde_json::to_vec(&items).map_err(failed)?;
    write_whole(&index(&folder), &data, Some(0o600)).map_err(failed)
}

#[derive(uniffi::Record)]
pub struct ClipRank {
    pub pinned: bool,
    pub date: f64,
}

/// Positions in the list as it was given.
#[derive(Debug, PartialEq, uniffi::Record)]
pub struct ClipOrder {
    pub keep: Vec<u32>,
    pub drop: Vec<u32>,
}

/// Pinned first, then newest first. Unpinned items beyond `limit` are dropped.
#[uniffi::export]
pub fn arrange_clips(items: Vec<ClipRank>, limit: Option<u32>) -> ClipOrder {
    let mut order: Vec<usize> = (0..items.len()).collect();
    order.sort_by(|&a, &b| {
        let (a, b) = (&items[a], &items[b]);
        b.pinned.cmp(&a.pinned).then(b.date.total_cmp(&a.date))
    });
    let pinned = items.iter().filter(|i| i.pinned).count();
    let end = limit.map_or(items.len(), |l| (pinned + l as usize).min(items.len()));
    let positions = |p: &[usize]| p.iter().map(|&i| i as u32).collect();
    ClipOrder { keep: positions(&order[..end]), drop: positions(&order[end..]) }
}

/// The same copy always gives the same hash.
#[uniffi::export]
pub fn clip_hash(kind: ClipType, content: Vec<u8>) -> String {
    let name: &[u8] = match kind {
        ClipType::Text => b"text",
        ClipType::Image => b"image",
        ClipType::Files => b"files",
    };
    hex(&Sha256::new().chain_update(name).chain_update(content).finalize())
}

pub fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

/// An item's data, by clipboard type.
#[uniffi::export]
pub fn read_clip_payload(folder: String, id: String) -> Option<HashMap<String, Vec<u8>>> {
    let value = plist::Value::from_file(payload_path(&folder, &id)).ok()?;
    value.into_dictionary()?.into_iter().map(|(k, v)| Some((k, v.into_data()?))).collect()
}

#[uniffi::export]
pub fn write_clip_payload(folder: String, id: String, payload: HashMap<String, Vec<u8>>) -> Result<(), FileError> {
    let values: plist::Dictionary = payload.into_iter().map(|(k, v)| (k, plist::Value::Data(v))).collect();
    let mut data = Vec::new();
    plist::Value::Dictionary(values).to_writer_binary(&mut data).map_err(failed)?;
    write_whole(&payload_path(&folder, &id), &data, Some(0o600)).map_err(failed)
}

#[uniffi::export]
pub fn remove_clip_payloads(folder: String, ids: Vec<String>) {
    for id in ids {
        let _ = fs::remove_file(payload_path(&folder, &id));
    }
}

// Backup

/// Pinned items with their contents, for a backup.
#[uniffi::export]
pub fn export_clips(folder: String, items: Vec<ClipRecord>) -> Result<Vec<u8>, FileError> {
    let list = items.into_iter().map(|c| {
        let payload = c.has_payload.then(|| fs::read(payload_path(&folder, &c.id)).ok()).flatten();
        let mut item = plist::Dictionary::new();
        let kind = match c.kind {
            ClipType::Text => "text",
            ClipType::Image => "image",
            ClipType::Files => "files",
        };
        let date = SystemTime::UNIX_EPOCH + Duration::from_secs_f64((c.date + YEAR_2001).max(0.0));
        item.insert("id".into(), c.id.into());
        item.insert("kind".into(), kind.into());
        item.insert("text".into(), c.text.into());
        item.insert("hash".into(), c.hash.into());
        item.insert("date".into(), plist::Value::Date(date.into()));
        item.insert("pinned".into(), c.pinned.into());
        item.insert("hasPayload".into(), c.has_payload.into());
        for (key, value) in [("app", c.app), ("detail", c.detail)] {
            if let Some(value) = value {
                item.insert(key.into(), value.into());
            }
        }
        let mut entry = plist::Dictionary::new();
        entry.insert("item".into(), item.into());
        if let Some(payload) = payload {
            entry.insert("payload".into(), plist::Value::Data(payload));
        }
        plist::Value::Dictionary(entry)
    });
    let mut out = Vec::new();
    plist::Value::Array(list.collect()).to_writer_binary(&mut out).map_err(failed)?;
    Ok(out)
}

/// Reads a backup's items and puts their contents in the folder. `known` are the hashes already
/// in the history: those come back without their contents being written.
#[uniffi::export]
pub fn import_clips(folder: String, data: Vec<u8>, known: Vec<String>) -> Result<Vec<ClipRecord>, FileError> {
    let damaged = || failed("The saved clipboard items are damaged.");
    let value = plist::Value::from_reader(io::Cursor::new(data)).map_err(|_| damaged())?;
    let mut found = Vec::new();
    for entry in value.into_array().ok_or_else(damaged)? {
        let mut entry = entry.into_dictionary().ok_or_else(damaged)?;
        let item = entry.get("item").and_then(plist::Value::as_dictionary).and_then(record).ok_or_else(damaged)?;
        if item.has_payload && !known.contains(&item.hash) {
            // Without its contents the item would paste as something else.
            let Some(payload) = entry.remove("payload").and_then(plist::Value::into_data) else { continue };
            if write_whole(&payload_path(&folder, &item.id), &payload, Some(0o600)).is_err() {
                continue;
            }
        }
        found.push(item);
    }
    Ok(found)
}

fn record(d: &plist::Dictionary) -> Option<ClipRecord> {
    let text = |key| d.get(key).and_then(plist::Value::as_string).map(String::from);
    let flag = |key| d.get(key).and_then(plist::Value::as_boolean);
    // The ID becomes a file name, so it may only be one.
    let id = text("id").filter(|id| id.len() == 36 && id.chars().all(|c| c.is_ascii_hexdigit() || c == '-'))?;
    let date = SystemTime::from(d.get("date")?.as_date()?).duration_since(SystemTime::UNIX_EPOCH).ok()?;
    Some(ClipRecord {
        id,
        kind: match text("kind")?.as_str() {
            "text" => ClipType::Text,
            "image" => ClipType::Image,
            "files" => ClipType::Files,
            _ => return None,
        },
        text: text("text")?,
        hash: text("hash")?,
        date: date.as_secs_f64() - YEAR_2001,
        pinned: flag("pinned")?,
        app: text("app"),
        has_payload: flag("hasPayload")?,
        detail: text("detail"),
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Written by the Swift code that came before this one.
    const HISTORY: &[u8] = include_bytes!("../tests/fixtures/history.json");
    const PINNED: &[u8] = include_bytes!("../tests/fixtures/pinned.plist");
    const A: &str = "0B1E0F0A-0000-4000-8000-00000000000A";

    #[test]
    fn reads_histories_written_before() {
        let dir = tempfile::tempdir().unwrap();
        let folder = dir.path().to_string_lossy().to_string();
        fs::write(dir.path().join("history.json"), HISTORY).unwrap();
        fs::write(dir.path().join(format!("{A}.clip")), include_bytes!("../tests/fixtures/payload.clip")).unwrap();
        let items = open_clips(folder.clone());
        assert_eq!((items.len(), items[0].date, items[0].text.as_str()), (2, 800_000_000.125, "héllo / \"x\""));
        assert_eq!((items[1].kind, items[1].app.clone(), items[0].pinned), (ClipType::Files, None, true));
        save_clips(folder.clone(), items.clone()).unwrap();
        assert_eq!(open_clips(folder.clone()), items);

        let payload = read_clip_payload(folder.clone(), A.into()).unwrap();
        assert_eq!(payload["public.rtf"], b"{\\rtf1}");
        write_clip_payload(folder.clone(), A.into(), payload.clone()).unwrap();
        assert_eq!(read_clip_payload(folder.clone(), A.into()).unwrap(), payload);

        // The backup section, both as written before and as written now.
        let ours = export_clips(folder, items.clone()).unwrap();
        for data in [PINNED.to_vec(), ours] {
            let other = tempfile::tempdir().unwrap();
            let folder = other.path().to_string_lossy().to_string();
            let back = import_clips(folder.clone(), data, vec![]).unwrap();
            assert_eq!(back.len(), 2);
            assert!((back[0].date - items[0].date).abs() < 0.001);
            assert_eq!(ClipRecord { date: items[0].date, ..back[0].clone() }, items[0]);
            assert_eq!(read_clip_payload(folder, A.into()).unwrap(), payload);
        }
        assert!(import_clips("/tmp".into(), b"no".to_vec(), vec![]).is_err());
    }

    #[test]
    fn keeps_pinned_and_newest() {
        let rank = |pinned, date| ClipRank { pinned, date };
        let order = arrange_clips(vec![rank(false, 1.0), rank(true, 0.0), rank(false, 3.0), rank(false, 2.0)], Some(2));
        assert_eq!(order, ClipOrder { keep: vec![1, 2, 3], drop: vec![0] });
    }
}
