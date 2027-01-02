//! Two-factor codes (TOTP, RFC 6238, and Steam Guard), Base32 secrets and Argon2id keys.

use argon2::{Algorithm, Argon2, Params, Version};
use hmac::{Hmac, KeyInit, Mac};
use percent_encoding::{AsciiSet, NON_ALPHANUMERIC, utf8_percent_encode};

const BASE32: &[u8; 32] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZ234567";
const STEAM: &[u8; 26] = b"23456789BCDFGHJKMNPQRTVWXY";

#[derive(Clone, Copy, Debug, PartialEq, uniffi::Enum)]
pub enum CodeHash {
    Sha1,
    Sha256,
    Sha512,
}

/// Upper case, without the spaces, dashes and padding people copy along with a secret.
#[uniffi::export]
pub fn base32_normalize(text: String) -> String {
    text.to_uppercase().chars().filter(|c| !c.is_whitespace() && *c != '-' && *c != '=').collect()
}

#[uniffi::export]
pub fn base32_decode(text: String) -> Option<Vec<u8>> {
    let mut out = Vec::new();
    let (mut value, mut bits) = (0u32, 0);
    for ch in base32_normalize(text).chars() {
        let i = BASE32.iter().position(|b| char::from(*b) == ch)?;
        value = (value << 5) | i as u32;
        bits += 5;
        if bits >= 8 {
            bits -= 8;
            out.push((value >> bits) as u8);
            value &= (1 << bits) - 1;
        }
    }
    (!out.is_empty()).then_some(out)
}

#[uniffi::export]
pub fn base32_encode(data: Vec<u8>) -> String {
    let mut out = String::new();
    let (mut value, mut bits) = (0u32, 0);
    for byte in data {
        value = (value << 8) | u32::from(byte);
        bits += 8;
        while bits >= 5 {
            bits -= 5;
            out.push(BASE32[(value >> bits) as usize & 31].into());
            value &= (1 << bits) - 1;
        }
    }
    if bits > 0 {
        out.push(BASE32[(value << (5 - bits)) as usize & 31].into());
    }
    out
}

/// The code for a moment in time. `digits` is kept between 4 and 10; Steam codes are always five.
#[uniffi::export]
pub fn one_time_code(
    secret: Vec<u8>, hash: CodeHash, digits: u32, period: u32, steam: bool, unix_time: f64,
) -> String {
    let counter = (unix_time / f64::from(period.max(1))).floor().max(0.0) as u64;
    let mac = match hash {
        CodeHash::Sha1 => mac::<Hmac<sha1::Sha1>>(&secret, counter),
        CodeHash::Sha256 => mac::<Hmac<sha2::Sha256>>(&secret, counter),
        CodeHash::Sha512 => mac::<Hmac<sha2::Sha512>>(&secret, counter),
    };
    let o = usize::from(mac[mac.len() - 1] & 0x0F);
    let mut bin = u64::from(u32::from_be_bytes([mac[o] & 0x7F, mac[o + 1], mac[o + 2], mac[o + 3]]));
    if steam {
        return (0..5)
            .map(|_| {
                let c = STEAM[(bin % 26) as usize];
                bin /= 26;
                char::from(c)
            })
            .collect();
    }
    let n = digits.clamp(4, 10);
    format!("{:0width$}", bin % 10u64.pow(n), width = n as usize)
}

fn mac<M: Mac + KeyInit>(key: &[u8], counter: u64) -> Vec<u8> {
    let mut m = <M as KeyInit>::new_from_slice(key).expect("HMAC takes keys of any length");
    m.update(&counter.to_be_bytes());
    m.finalize().into_bytes().to_vec()
}

/// Argon2id version 1.3 with one lane, as Proton Authenticator's protected export uses.
pub fn argon2id(
    password: Vec<u8>, salt: Vec<u8>, memory_kib: u32, iterations: u32, length: u32,
) -> Option<Vec<u8>> {
    let params = Params::new(memory_kib, iterations, 1, Some(length as usize)).ok()?;
    let mut out = vec![0; length as usize];
    Argon2::new(Algorithm::Argon2id, Version::V0x13, params)
        .hash_password_into(&password, &salt, &mut out)
        .ok()?;
    Some(out)
}

/// Seconds until the current code changes.
#[uniffi::export]
pub fn code_time_left(period: i64, time: f64) -> f64 {
    let period = period.max(1) as f64;
    period - time % period
}

/// "123456" -> "123 456", "12345678" -> "1234 5678".
#[uniffi::export]
pub fn grouped_code(code: String) -> String {
    let n = code.chars().count();
    if n < 6 {
        return code;
    }
    let (at, _) = code.char_indices().nth(if n == 8 { 4 } else { 3 }).unwrap_or_default();
    format!("{} {}", &code[..at], &code[at..])
}

#[derive(uniffi::Record)]
pub struct AccountLink {
    pub title: String,
    pub issuer: String,
    /// Base32.
    pub secret: String,
    pub steam: bool,
    pub algorithm: String,
    pub digits: i64,
    pub period: i64,
}

/// The standard link other authenticator apps understand.
#[uniffi::export]
pub fn account_link(a: AccountLink) -> String {
    const PLAIN: &AsciiSet = &NON_ALPHANUMERIC.remove(b'-').remove(b'.').remove(b'_').remove(b'~');
    let escape = |text: &str| utf8_percent_encode(text, PLAIN).to_string();
    let (title, issuer) = (escape(&a.title), escape(&a.issuer));
    let mut link = format!("otpauth://{}/", if a.steam { "steam" } else { "totp" });
    if !issuer.is_empty() {
        link += &format!("{issuer}:");
    }
    link += &format!("{title}?secret={}", a.secret);
    if !issuer.is_empty() {
        link += &format!("&issuer={issuer}");
    }
    if !a.steam {
        link += &format!("&algorithm={}&digits={}&period={}", a.algorithm, a.digits, a.period);
    }
    link
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rfc6238_vectors() {
        let key = |n: usize| b"1234567890".iter().cycle().take(n).copied().collect::<Vec<_>>();
        let code = |n, h, t| one_time_code(key(n), h, 8, 30, false, t);
        assert_eq!(code(20, CodeHash::Sha1, 59.0), "94287082");
        assert_eq!(code(32, CodeHash::Sha256, 59.0), "46119246");
        assert_eq!(code(64, CodeHash::Sha512, 59.0), "90693936");
        assert_eq!(code(20, CodeHash::Sha1, 1_111_111_109.0), "07081804");
        assert_eq!(code(20, CodeHash::Sha1, 20_000_000_000.0), "65353130");
        assert_eq!(one_time_code(key(20), CodeHash::Sha1, 5, 30, true, 59.0).len(), 5);
    }

    #[test]
    fn base32_round_trips() {
        let data: Vec<u8> = (0..20u32).map(|i| (i * 13) as u8).collect();
        assert_eq!(base32_decode(base32_encode(data.clone())), Some(data));
        assert_eq!(base32_decode("jbsw y3dp-ehpk 3pxp=".into()), base32_decode("JBSWY3DPEHPK3PXP".into()));
        assert_eq!(base32_decode("not base32!".into()), None);
        assert_eq!(base32_decode(String::new()), None);
    }

    #[test]
    fn argon2_matches_reference() {
        let hex = |pw: &str, salt: &str, memory, passes| {
            let key = argon2id(pw.into(), salt.into(), memory, passes, 32).unwrap();
            key.iter().map(|b| format!("{b:02x}")).collect::<String>()
        };
        let expected = "90a7dfe3c606d9439470a366ccdba2145ccd34bdb78730362a50b3a40398075f";
        assert_eq!(hex("pw", "saltsaltsaltsalt", 64, 3), expected);
        // The parameters Proton uses.
        let expected = "ae4d8c8b713876044c8347c76986a9b5655944aaacfffe9bea4dff9e7b6a1899";
        assert_eq!(hex("correct horse", "0123456789abcdef", 19456, 2), expected);
    }

    #[test]
    fn argon2_refuses_bad_parameters() {
        assert!(argon2id(b"pw".to_vec(), b"saltsaltsaltsalt".to_vec(), 64, 3, 32).is_some());
        assert!(argon2id(b"pw".to_vec(), b"saltsaltsaltsalt".to_vec(), 1, 3, 32).is_none());
        assert!(argon2id(b"pw".to_vec(), b"saltsaltsaltsalt".to_vec(), 64, 0, 32).is_none());
    }

    #[test]
    fn links_and_grouping() {
        let link = |issuer: &str, steam| {
            let (title, secret) = ("me@x é".into(), "ABC".into());
            account_link(AccountLink { title, issuer: issuer.into(), secret, steam, algorithm: "SHA1".into(), digits: 6, period: 30 })
        };
        assert_eq!(link("A/B", false), "otpauth://totp/A%2FB:me%40x%20%C3%A9?secret=ABC&issuer=A%2FB&algorithm=SHA1&digits=6&period=30");
        assert_eq!(link("", true), "otpauth://steam/me%40x%20%C3%A9?secret=ABC");
        let group = |c: &str| grouped_code(c.into());
        assert_eq!((group("123456"), group("12345678"), group("123")), ("123 456".into(), "1234 5678".into(), "123".into()));
        assert_eq!((code_time_left(30, 61.0), code_time_left(30, 60.0)), (29.0, 30.0));
    }
}
