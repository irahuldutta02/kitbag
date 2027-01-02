//! Accounts from other authenticator apps: `otpauth://` links, Google Authenticator's
//! `otpauth-migration://` export, and the files Proton Authenticator and 2FAS write.

use aes_gcm::{
    Aes256Gcm, KeyInit, Nonce,
    aead::{Aead, Payload},
};
use base64::{Engine, alphabet, engine::GeneralPurpose, engine::general_purpose as b64};
use percent_encoding::percent_decode_str;
use serde_json::{Map, Value};

use crate::codes::{CodeHash, argon2id, base32_decode, base32_encode, base32_normalize};

#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct ImportedAccount {
    pub title: String,
    pub issuer: String,
    /// Normalized Base32.
    pub secret: String,
    pub digits: u32,
    pub period: u32,
    pub hash: CodeHash,
    pub steam: bool,
}

#[derive(Debug, uniffi::Record)]
pub struct ImportedAccounts {
    pub accounts: Vec<ImportedAccount>,
    /// Entries that can't be used here (counter-based codes, damaged entries).
    pub unusable: u32,
}

#[derive(Clone, Copy, uniffi::Enum)]
pub enum AccountSource {
    Proton,
    TwoFas,
    Google,
}

#[derive(Debug, PartialEq, thiserror::Error, uniffi::Error)]
pub enum ImportError {
    #[error("a different kind of file")]
    NotRecognized,
    #[error("needs a password")]
    NeedsPassword,
    #[error("wrong password")]
    WrongPassword,
    #[error("unsupported {what}")]
    Unsupported { what: String },
}

use ImportError::{NeedsPassword, NotRecognized, WrongPassword};

fn account(secret: &str) -> ImportedAccount {
    ImportedAccount {
        title: String::new(),
        issuer: String::new(),
        secret: base32_normalize(secret.into()),
        digits: 6,
        period: 30,
        hash: CodeHash::Sha1,
        steam: false,
    }
}

fn hash_named(name: &str) -> Option<CodeHash> {
    match name.to_uppercase().replace('-', "").as_str() {
        "SHA1" => Some(CodeHash::Sha1),
        "SHA256" => Some(CodeHash::Sha256),
        "SHA512" => Some(CodeHash::Sha512),
        _ => None,
    }
}

/// The first text that says something.
fn first<'a>(options: &[&'a str]) -> &'a str {
    options.iter().find(|s| !s.trim().is_empty()).copied().unwrap_or("")
}

// Links

/// The accounts in scanned or pasted text, one link per line; other lines are skipped.
#[uniffi::export]
pub fn read_otp_links(text: String) -> Vec<ImportedAccount> {
    text.lines()
        .map(str::trim)
        .flat_map(|l| if l.starts_with("otpauth-migration://") { migration(l) } else { link(l).into_iter().collect() })
        .collect()
}

fn unescape(s: &str) -> String {
    percent_decode_str(s).decode_utf8().map_or_else(|_| s.into(), Into::into)
}

/// A query value by name, still escaped.
fn query<'a>(query: &'a str, name: &str) -> Option<&'a str> {
    let pairs = query.split('&').map(|p| p.split_once('=').unwrap_or((p, "")));
    pairs.filter(|(k, _)| k.eq_ignore_ascii_case(name)).map(|(_, v)| v).next_back()
}

fn link(text: &str) -> Option<ImportedAccount> {
    let rest = text.strip_prefix("otpauth://")?;
    let rest = rest.split('#').next()?;
    let (place, q) = rest.split_once('?')?;
    let (kind, label) = place.split_once('/').unwrap_or((place, ""));
    let steam = match kind.to_lowercase().as_str() {
        "totp" => false,
        "steam" => true,
        _ => return None, // counter-based (HOTP) codes aren't supported
    };
    // In a query, `+` is a space; `%2B` is a real plus.
    let value = |name| query(q, name).map(|v| unescape(&v.replace('+', " ")));
    let secret = value("secret")?;
    base32_decode(secret.clone())?;

    let label = unescape(label);
    let named = value("issuer").unwrap_or_default();
    // The issuer itself may contain a colon, so trust it over splitting the label.
    let own = (!named.is_empty()).then(|| label.strip_prefix(&named)?.strip_prefix(':')).flatten();
    let (prefix, label) = match own {
        Some(rest) => (named.as_str(), rest),
        None => label.split_once(':').unwrap_or(("", &label)),
    };
    let issuer = first(&[&named, prefix]);

    let mut a = account(&secret);
    a.issuer = clean_label(issuer.into());
    a.title = clean_label(first(&[label, issuer, "Account"]).into());
    a.steam = steam;
    if steam {
        a.digits = 5;
        return Some(a);
    }
    if let Some(name) = value("algorithm") {
        a.hash = hash_named(&name)?;
    }
    if let Some(d) = value("digits").and_then(|d| d.parse::<i64>().ok()) {
        // Out of range: don't quietly turn it into a 6-digit account.
        a.digits = u32::try_from(d).ok().filter(|d| (4..=10).contains(d))?;
    }
    if let Some(p) = value("period").and_then(|p| p.parse().ok()).filter(|p| (1..=300).contains(p)) {
        a.period = p;
    }
    Some(a)
}

// Google Authenticator's export (a small protobuf)

enum Field<'a> {
    Number(u64),
    Bytes(&'a [u8]),
    Other,
}

fn varint(bytes: &mut &[u8]) -> Option<u64> {
    let mut out = 0;
    for shift in (0..64).step_by(7) {
        let (b, rest) = bytes.split_first()?;
        *bytes = rest;
        out |= u64::from(b & 0x7F) << shift;
        if b & 0x80 == 0 {
            return Some(out);
        }
    }
    None
}

fn field<'a>(bytes: &mut &'a [u8]) -> Option<(u64, Field<'a>)> {
    let tag = varint(bytes)?;
    let size = match tag & 7 {
        0 => return Some((tag >> 3, Field::Number(varint(bytes)?))),
        1 => 8,
        2 => usize::try_from(varint(bytes)?).ok()?,
        5 => 4,
        _ => return None,
    };
    let (data, rest) = bytes.split_at_checked(size)?;
    *bytes = rest;
    Some((tag >> 3, if tag & 7 == 2 { Field::Bytes(data) } else { Field::Other }))
}

fn migration(link: &str) -> Vec<ImportedAccount> {
    let Some(data) = link.split_once('?').and_then(|(_, q)| query(q, "data")) else { return vec![] };
    let data = unescape(data).replace([' ', '-'], "+").replace('_', "/");
    let lenient = GeneralPurpose::new(&alphabet::STANDARD, b64::NO_PAD.with_decode_allow_trailing_bits(true));
    let Ok(data) = lenient.decode(data.trim_end_matches('=')) else { return vec![] };
    let mut rest = &data[..];
    std::iter::from_fn(|| if rest.is_empty() { None } else { field(&mut rest) })
        .filter_map(|f| if let (1, Field::Bytes(b)) = f { migrated(b) } else { None })
        .collect()
}

fn migrated(mut bytes: &[u8]) -> Option<ImportedAccount> {
    let (mut secret, mut name, mut issuer) = (&[][..], String::new(), String::new());
    let (mut hash, mut digits, mut kind) = (1, 1, 2);
    while !bytes.is_empty() {
        match field(&mut bytes)? {
            (1, Field::Bytes(b)) => secret = b,
            (2, Field::Bytes(b)) => name = String::from_utf8_lossy(b).into(),
            (3, Field::Bytes(b)) => issuer = String::from_utf8_lossy(b).into(),
            (4, Field::Number(n)) => hash = n,
            (5, Field::Number(n)) => digits = n,
            (6, Field::Number(n)) => kind = n,
            _ => {}
        }
    }
    // 1 is counter-based; anything above the small enums is damaged.
    if secret.is_empty() || kind == 1 || kind > 9 || digits > 9 {
        return None;
    }
    let mut a = account(&base32_encode(secret.into()));
    a.hash = match hash {
        0 | 1 => CodeHash::Sha1,
        2 => CodeHash::Sha256,
        3 => CodeHash::Sha512,
        _ => return None, // MD5
    };
    a.digits = if digits == 2 { 8 } else { 6 };
    if let Some((before, after)) = name.split_once(':') {
        if issuer.is_empty() {
            issuer = before.trim().into();
        }
        name = after.trim().into();
    }
    a.title = first(&[&name, &issuer, "Account"]).into();
    a.issuer = issuer;
    Some(a)
}

// Files

/// Reads another app's export. The file is judged by its contents, not its name. A protected file
/// takes a moment to unlock.
#[uniffi::export]
pub fn read_accounts_file(
    data: Vec<u8>, source: AccountSource, password: Option<String>,
) -> Result<ImportedAccounts, ImportError> {
    let password = password.filter(|p| !p.is_empty());
    let all: Vec<Option<ImportedAccount>> = match source {
        AccountSource::Google => {
            let found = read_otp_links(String::from_utf8_lossy(&data).into());
            if found.is_empty() {
                return Err(NotRecognized);
            }
            found.into_iter().map(Some).collect()
        }
        AccountSource::Proton => proton_entries(&data, password.as_deref())?.iter().map(proton_account).collect(),
        AccountSource::TwoFas => two_fas_services(&data, password.as_deref())?.iter().map(two_fas_account).collect(),
    };
    let total = all.len();
    let accounts: Vec<_> = all.into_iter().flatten().collect();
    Ok(ImportedAccounts { unusable: (total - accounts.len()) as u32, accounts })
}

fn object(data: &[u8]) -> Result<Map<String, Value>, ImportError> {
    serde_json::from_slice(data).map_err(|_| NotRecognized)
}

fn text<'a>(v: &'a Value, key: &str) -> &'a str {
    v.get(key).and_then(Value::as_str).unwrap_or("")
}

fn unbase64(v: Option<&str>) -> Result<Vec<u8>, ImportError> {
    b64::STANDARD.decode(v.ok_or(NotRecognized)?).map_err(|_| NotRecognized)
}

/// AES-256-GCM, with the tag at the end of `sealed`.
fn unseal(key: &[u8], nonce: &[u8], sealed: &[u8], aad: &[u8]) -> Result<Vec<u8>, ImportError> {
    let nonce = Nonce::try_from(nonce).map_err(|_| NotRecognized)?;
    let cipher = Aes256Gcm::new_from_slice(key).map_err(|_| NotRecognized)?;
    cipher.decrypt(&nonce, Payload { msg: sealed, aad }).map_err(|_| WrongPassword)
}

/// Proton: `{version, entries: […]}`. Protected: `{version, salt, content}`, where the key is
/// Argon2id(password, salt; 19 MiB, 2 passes) and `content` is nonce, then text, then tag.
fn proton_entries(data: &[u8], password: Option<&str>) -> Result<Vec<Value>, ImportError> {
    let root = object(data)?;
    let version = || match root.get("version").and_then(Value::as_i64) {
        Some(v) if v != 1 => Err(ImportError::Unsupported { what: format!("export version {v}") }),
        _ => Ok(()),
    };
    if let Some(entries) = root.get("entries") {
        let entries = entries.as_array().ok_or(NotRecognized)?;
        version()?;
        return Ok(entries.clone());
    }
    let (Some(salt), Some(content)) = (root.get("salt"), root.get("content")) else { return Err(NotRecognized) };
    let password = password.ok_or(NeedsPassword)?;
    version()?;
    let (salt, content) = (unbase64(salt.as_str())?, unbase64(content.as_str())?);
    if salt.len() != 16 || content.len() <= 28 {
        return Err(NotRecognized);
    }
    let key = argon2id(password.into(), salt, 19 * 1024, 2, 32).ok_or(NotRecognized)?;
    let plain = unseal(&key, &content[..12], &content[12..], b"proton.authenticator.export.v1")?;
    if object(&plain)?.contains_key("entries") { proton_entries(&plain, None) } else { Err(NotRecognized) }
}

fn proton_account(item: &Value) -> Option<ImportedAccount> {
    let content = item.get("content")?;
    let (uri, name) = (content.get("uri")?.as_str()?.trim(), text(content, "name"));
    let lower = uri.to_lowercase();
    if lower.starts_with("steam://") || (text(content, "entry_type") == "Steam" && !lower.starts_with("otpauth://")) {
        // steam://SECRET, optionally with ?name=…
        let rest = if lower.starts_with("steam://") { &uri["steam://".len()..] } else { uri };
        let (secret, q) = rest.split_once('?').unwrap_or((rest, ""));
        base32_decode(secret.into())?;
        let in_link = unescape(query(q, "name").unwrap_or(""));
        let title = first(&[name, &in_link, "Steam"]).trim().into();
        return Some(ImportedAccount { title, issuer: "Steam".into(), digits: 5, steam: true, ..account(secret) });
    }
    let mut a = link(uri)?;
    if a.title == "Account" && !name.is_empty() {
        a.title = name.into();
    }
    Some(a)
}

/// 2FAS: `{schemaVersion, services: […]}`. Protected: `servicesEncrypted` is `text+tag:salt:nonce`, and
/// the key is PBKDF2-SHA256(password, salt; 10,000 rounds).
fn two_fas_services(data: &[u8], password: Option<&str>) -> Result<Vec<Value>, ImportError> {
    let root = object(data)?;
    let schema = root.get("schemaVersion").and_then(Value::as_i64).ok_or(NotRecognized)?;
    if schema > 4 {
        return Err(ImportError::Unsupported { what: format!("backup version {schema}") });
    }
    let Some(sealed) = root.get("servicesEncrypted").and_then(Value::as_str) else {
        return root.get("services").and_then(Value::as_array).cloned().ok_or(NotRecognized);
    };
    let password = password.ok_or(NeedsPassword)?;
    let mut parts = sealed.split(':');
    let (body, salt, nonce) = (unbase64(parts.next())?, unbase64(parts.next())?, unbase64(parts.next())?);
    if body.len() <= 16 {
        return Err(NotRecognized);
    }
    let key = pbkdf2::pbkdf2_hmac_array::<sha2::Sha256, 32>(password.as_bytes(), &salt, 10_000);
    serde_json::from_slice(&unseal(&key, &nonce, &body, b"")?).map_err(|_| NotRecognized)
}

fn two_fas_account(s: &Value) -> Option<ImportedAccount> {
    let name = text(s, "name");
    let otp = s.get("otp")?.as_object().map(|_| &s["otp"])?;
    let secret = text(s, "secret");
    base32_decode(secret.into())?;
    let issuer = first(&[text(otp, "issuer").trim(), name]);
    // The label is often "Issuer:account".
    let label = text(otp, "label").trim();
    let label = label.strip_prefix(issuer).and_then(|l| l.strip_prefix(':')).unwrap_or(label);
    let mut a = account(secret);
    a.title = first(&[text(otp, "account").trim(), label, name, "Account"]).into();
    a.issuer = issuer.into();
    match text(otp, "tokenType").to_uppercase().as_str() {
        "STEAM" => (a.steam, a.digits) = (true, 5),
        "TOTP" => {
            let number = |key: &str, range: std::ops::RangeInclusive<i64>, default: u32| {
                match otp.get(key).and_then(Value::as_i64) {
                    Some(n) => range.contains(&n).then_some(n as u32),
                    None => Some(default),
                }
            };
            a.digits = number("digits", 4..=10, 6)?;
            a.period = number("period", 1..=300, 30)?;
            if let Some(name) = otp.get("algorithm").and_then(Value::as_str) {
                a.hash = hash_named(name)?;
            }
        }
        _ => return None, // HOTP and anything else
    }
    Some(a)
}

// Names

/// Undoes what links and web pages do to a name: `%20`, `&amp;` and `+` for a space.
#[uniffi::export]
pub fn clean_label(text: String) -> String {
    let mut s = entities(text.trim());
    let b = s.as_bytes();
    if b.windows(3).any(|w| w[0] == b'%' && w[1].is_ascii_hexdigit() && w[2].is_ascii_hexdigit()) {
        s = unescape(&s);
    }
    // A `+` standing in for a space: no real spaces, not an email address, and a `+` between words
    // (so "C++" and "name+tag@example.com" are left alone).
    let chars: Vec<char> = s.chars().collect();
    let word = |c: char| c != '+' && !c.is_whitespace();
    if !s.contains([' ', '@']) && chars.windows(3).any(|w| word(w[0]) && w[1] == '+' && word(w[2])) {
        s = s.replace('+', " ");
    }
    while s.contains("  ") {
        s = s.replace("  ", " ");
    }
    s.trim().into()
}

/// `&amp;`, `&lt;`, `&gt;`, `&quot;`, `&apos;`, `&nbsp;`, and numbers such as `&#39;` or `&#x27;`.
fn entities(text: &str) -> String {
    let mut out = String::new();
    let mut rest = text;
    while let Some(i) = rest.find('&') {
        out.push_str(&rest[..i]);
        rest = &rest[i..];
        let found = rest.find(';').and_then(|end| Some((entity(&rest[1..end])?, end)));
        let (c, used) = found.map_or(('&', 1), |(c, end)| (c, end + 1));
        out.push(c);
        rest = &rest[used..];
    }
    out + rest
}

fn entity(name: &str) -> Option<char> {
    Some(match name {
        "amp" => '&',
        "lt" => '<',
        "gt" => '>',
        "quot" => '"',
        "apos" => '\'',
        "nbsp" => ' ',
        _ => {
            let n = name.strip_prefix('#')?;
            let code = match n.strip_prefix(['x', 'X']) {
                Some(hex) => u32::from_str_radix(hex, 16),
                None => n.parse(),
            };
            char::from_u32(code.ok()?)?
        }
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reads_links() {
        let all = read_otp_links(
            "otpauth://totp/Some%20Co%3A%20Ltd:me@x.com?secret=jbsw%20y3dp&issuer=Some+Co%3A+Ltd&digits=8\nhello\n\
             otpauth://totp/x?secret=AAAAAAAA&digits=99\notpauth://hotp/x?secret=AAAAAAAA\notpauth://steam/?secret=AAAAAAAA"
                .into(),
        );
        assert_eq!(all.len(), 2);
        assert_eq!((all[0].issuer.as_str(), all[0].title.as_str()), ("Some Co: Ltd", "me@x.com"));
        assert_eq!((all[0].secret.as_str(), all[0].digits), ("JBSWY3DP", 8));
        assert_eq!((all[1].title.as_str(), all[1].digits, all[1].steam), ("Account", 5, true));
    }

    #[test]
    fn damaged_input_never_panics() {
        for n in 0..200u8 {
            let junk: Vec<u8> = (0..n).map(|i| i.wrapping_mul(37).wrapping_add(n)).collect();
            let text = b64::STANDARD.encode(&junk);
            read_otp_links(format!("otpauth-migration://offline?data={text}"));
            for source in [AccountSource::Proton, AccountSource::TwoFas, AccountSource::Google] {
                assert!(read_accounts_file(junk.clone(), source, None).is_err());
            }
            clean_label(String::from_utf8_lossy(&junk).into());
        }
        for odd in ["%", "&#;", "&#xD800;", "&é;", "otpauth://", "otpauth://totp", "otpauth-migration://"] {
            clean_label(odd.into());
            assert!(read_otp_links(odd.into()).is_empty());
        }
    }

    #[test]
    fn cleans_names() {
        for (dirty, clean) in [
            ("Amazon+Web+Services+(AWS)", "Amazon Web Services (AWS)"),
            ("Tom%20%26%20Jerry", "Tom & Jerry"),
            ("Ben &amp; Jerry&#39;s &#x26; co", "Ben & Jerry's & co"),
            ("C++", "C++"),
            ("name+tag@example.com", "name+tag@example.com"),
            ("AT&T", "AT&T"),
        ] {
            assert_eq!(clean_label(dirty.into()), clean);
        }
    }
}
