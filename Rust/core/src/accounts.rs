//! The Authenticator's own accounts: the saved list, and the readable JSON in a backup.

use chrono::{DateTime, SecondsFormat, Utc};
use serde_json::{Map, Value, json};

use crate::{
    account_import::read_otp_links,
    codes::{CodeHash, base32_decode, base32_normalize},
    files::failed,
    png_palette::FileError,
};

#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct Account {
    /// Empty for an account that doesn't have one yet.
    pub id: String,
    pub title: String,
    pub issuer: String,
    pub secret: String,
    pub digits: i64,
    pub period: i64,
    pub hash: CodeHash,
    pub steam: bool,
    pub pinned: bool,
    /// Seconds since 1970.
    pub created: f64,
    pub copies: i64,
}

#[derive(Debug, uniffi::Record)]
pub struct BackedUpAccounts {
    pub accounts: Vec<Account>,
    /// Entries without a usable secret.
    pub invalid: u32,
}

fn hash_name(hash: CodeHash) -> &'static str {
    match hash {
        CodeHash::Sha1 => "SHA1",
        CodeHash::Sha256 => "SHA256",
        CodeHash::Sha512 => "SHA512",
    }
}

fn hash_called(name: &str) -> CodeHash {
    match name {
        "SHA256" => CodeHash::Sha256,
        "SHA512" => CodeHash::Sha512,
        _ => CodeHash::Sha1,
    }
}

fn date_text(seconds: f64) -> String {
    let date = DateTime::<Utc>::from_timestamp(seconds as i64, 0).unwrap_or_default();
    date.to_rfc3339_opts(SecondsFormat::Secs, true)
}

fn now() -> f64 {
    Utc::now().timestamp_millis() as f64 / 1000.0
}

fn text(o: &Map<String, Value>, key: &str) -> Option<String> {
    o.get(key)?.as_str().map(Into::into)
}

fn date(o: &Map<String, Value>, key: &str) -> Option<f64> {
    let date = DateTime::parse_from_rfc3339(o.get(key)?.as_str()?).ok()?;
    Some(date.timestamp_millis() as f64 / 1000.0)
}

/// A whole number, also when written as `30.0`.
fn number(o: &Map<String, Value>, key: &str) -> Option<i64> {
    let v = o.get(key)?;
    v.as_i64().or_else(|| v.as_f64().filter(|f| f.fract() == 0.0 && f.abs() < 1e15).map(|f| f as i64))
}

/// The saved list.
#[uniffi::export]
pub fn encode_accounts(accounts: Vec<Account>) -> Vec<u8> {
    let list: Vec<Value> = accounts
        .iter()
        .map(|a| {
            json!({
                "id": a.id, "title": a.title, "issuer": a.issuer, "secret": a.secret, "digits": a.digits,
                "period": a.period, "algorithm": hash_name(a.hash), "type": if a.steam { "STEAM" } else { "TOTP" },
                "pinned": a.pinned, "created": date_text(a.created), "copies": a.copies,
            })
        })
        .collect();
    serde_json::to_vec_pretty(&list).unwrap_or_default()
}

/// Reads the saved list. Missing fields are fine, so older lists still load; an entry without a
/// title or secret means the list is damaged, which must not pass for a shorter list.
#[uniffi::export]
pub fn decode_accounts(data: Vec<u8>) -> Result<Vec<Account>, FileError> {
    let list: Vec<Map<String, Value>> =
        serde_json::from_slice(&data).map_err(|_| failed("The saved accounts are damaged."))?;
    let read = |o: &Map<String, Value>| {
        Some(Account {
            id: text(o, "id").unwrap_or_default(),
            title: text(o, "title")?,
            issuer: text(o, "issuer").unwrap_or_default(),
            secret: base32_normalize(text(o, "secret")?),
            digits: number(o, "digits").unwrap_or(6),
            period: number(o, "period").unwrap_or(30),
            hash: hash_called(&text(o, "algorithm").unwrap_or_default()),
            steam: text(o, "type").is_some_and(|t| t == "STEAM"),
            pinned: o.get("pinned").and_then(Value::as_bool).unwrap_or(false),
            created: date(o, "created").unwrap_or_else(now),
            copies: number(o, "copies").unwrap_or(0),
        })
    };
    list.iter().map(read).collect::<Option<_>>().ok_or_else(|| failed("The saved accounts are damaged."))
}

/// The backup: every account with its secret, and the link other authenticator apps understand.
/// `links` holds one for each account.
#[uniffi::export]
pub fn encode_account_backup(accounts: Vec<Account>, links: Vec<String>) -> Vec<u8> {
    let entries: Vec<Value> = accounts
        .iter()
        .zip(links)
        .map(|(a, link)| {
            json!({
                "id": a.id, "title": a.title, "issuer": a.issuer, "secret": a.secret, "digits": a.digits,
                "period": a.period, "algorithm": hash_name(a.hash), "type": if a.steam { "STEAM" } else { "TOTP" },
                "pinned": a.pinned, "createdAt": date_text(a.created), "uri": link,
            })
        })
        .collect();
    let file = json!({ "app": "Kitbag Authenticator", "version": 1, "exportedAt": date_text(now()), "entries": entries });
    serde_json::to_vec_pretty(&file).unwrap_or_default()
}

/// Accepts Kitbag's backup, a bare list of accounts, or text with `otpauth://` links. `None` for
/// anything else.
#[uniffi::export]
pub fn decode_account_backup(data: Vec<u8>) -> Option<BackedUpAccounts> {
    let parsed = serde_json::from_slice::<Value>(&data).ok();
    let list = parsed.as_ref().and_then(|v| v.as_array().or_else(|| v.get("entries")?.as_array()));
    if let Some(list) = list {
        let objects: Option<Vec<_>> = list
            .iter()
            .map(|v| v.as_object().filter(|o| text(o, "title").is_some() && text(o, "secret").is_some()))
            .collect();
        if let Some(objects) = objects {
            let accounts: Vec<Account> = objects.iter().filter_map(|o| backed_up(o)).collect();
            return Some(BackedUpAccounts { invalid: (objects.len() - accounts.len()) as u32, accounts });
        }
    }
    let found = read_otp_links(String::from_utf8(data).ok()?);
    let accounts: Vec<Account> = found
        .into_iter()
        .map(|a| Account {
            id: String::new(),
            title: a.title,
            issuer: a.issuer,
            secret: a.secret,
            digits: a.digits.into(),
            period: a.period.into(),
            hash: a.hash,
            steam: a.steam,
            pinned: false,
            created: now(),
            copies: 0,
        })
        .collect();
    (!accounts.is_empty()).then_some(BackedUpAccounts { accounts, invalid: 0 })
}

fn backed_up(o: &Map<String, Value>) -> Option<Account> {
    let issuer = text(o, "issuer").unwrap_or_default();
    let named = text(o, "title")?;
    let title = match (named.trim().is_empty(), issuer.is_empty()) {
        (false, _) => named,
        (true, false) => issuer.clone(),
        (true, true) => "Account".into(),
    };
    let secret = base32_normalize(text(o, "secret")?);
    base32_decode(secret.clone())?;
    let steam = text(o, "type").is_some_and(|t| t.eq_ignore_ascii_case("steam"));
    Some(Account {
        id: text(o, "id").unwrap_or_default(),
        title,
        issuer,
        secret,
        digits: number(o, "digits").filter(|d| (4..=10).contains(d)).unwrap_or(if steam { 5 } else { 6 }),
        period: number(o, "period").filter(|p| (1..=300).contains(p)).unwrap_or(30),
        hash: hash_called(&text(o, "algorithm").unwrap_or_default().to_uppercase()),
        steam,
        pinned: o.get("pinned").and_then(Value::as_bool).unwrap_or(false),
        created: date(o, "createdAt").unwrap_or_else(now),
        copies: 0,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    /// As the Swift code before this one wrote it.
    const SAVED: &str = r#"[
  {
    "algorithm" : "SHA256",
    "copies" : 4,
    "created" : "2026-11-16T10:00:00Z",
    "digits" : 8,
    "id" : "0B1E0F0A-0000-4000-8000-00000000000A",
    "issuer" : "GitHub/é",
    "period" : 60,
    "pinned" : true,
    "secret" : "JBSWY3DPEHPK3PXP",
    "title" : "me",
    "type" : "STEAM"
  }
]"#;

    #[test]
    fn saved_lists_round_trip() {
        let list = decode_accounts(SAVED.into()).unwrap();
        let a = &list[0];
        assert_eq!((a.digits, a.period, a.copies, a.steam, a.pinned), (8, 60, 4, true, true));
        assert_eq!((a.hash, a.created, a.issuer.as_str()), (CodeHash::Sha256, 1_794_823_200.0, "GitHub/é"));
        assert_eq!(decode_accounts(encode_accounts(list.clone())).unwrap(), list);
        assert!(decode_accounts(b"[{\"title\": \"no secret\"}]".to_vec()).is_err());
        assert!(decode_accounts(b"{}".to_vec()).is_err());
        assert_eq!(decode_accounts(br#"[{"title":"t","secret":"jbsw y3dp"}]"#.to_vec()).unwrap()[0].secret, "JBSWY3DP");
    }

    #[test]
    fn backups_merge_from_several_kinds_of_file() {
        let list = decode_accounts(SAVED.into()).unwrap();
        let again = decode_account_backup(encode_account_backup(list.clone(), vec!["otpauth://x".into()])).unwrap();
        assert_eq!(again.accounts, [Account { copies: 0, ..list[0].clone() }]);
        let bare = br#"[{"title":" ","issuer":"X","secret":"JBSWY3DP","digits":99},{"title":"bad","secret":"1"}]"#;
        let bare = decode_account_backup(bare.to_vec()).unwrap();
        assert_eq!((bare.invalid, bare.accounts[0].title.as_str(), bare.accounts[0].digits), (1, "X", 6));
        let links = decode_account_backup(b"otpauth://totp/A:b?secret=JBSWY3DP".to_vec()).unwrap();
        assert_eq!(links.accounts[0].issuer, "A");
        assert!(decode_account_backup(b"hello".to_vec()).is_none());
    }
}
