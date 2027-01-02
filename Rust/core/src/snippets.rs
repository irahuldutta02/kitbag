//! Snippets: their file, spotting a typed keyword, and filling in placeholders.

use std::{
    fs,
    path::Path,
    sync::{LazyLock, Mutex},
};

use chrono::{DateTime, Datelike, Duration, Local, Months, NaiveDateTime, Offset, TimeZone, Timelike};
use regex_lite::Regex;
use serde::Deserialize;
use unicode_segmentation::UnicodeSegmentation;

use crate::{
    files::{failed, write_whole},
    png_palette::FileError,
};

#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct SnippetText {
    pub name: String,
    pub text: String,
    /// What you type to get the text. Empty for a snippet that is only kept in the list.
    pub keyword: String,
}

#[derive(Deserialize)]
struct Entry {
    name: Option<String>,
    text: String,
    keyword: Option<String>,
}

/// Reads `[{"name": "...", "text": "...", "keyword": ":..."}]`.
#[uniffi::export]
pub fn read_snippets(data: Vec<u8>) -> Result<Vec<SnippetText>, FileError> {
    let entries: Vec<Entry> = serde_json::from_slice(&data)
        .map_err(|_| failed("That file isn't a list of snippets with a name, text and keyword."))?;
    Ok(entries
        .into_iter()
        .map(|e| {
            let keyword = e.keyword.unwrap_or_default().trim().to_string();
            SnippetText { name: e.name.unwrap_or_else(|| keyword.clone()), text: e.text, keyword }
        })
        .collect())
}

/// The same format, with the fields in the order name, text, keyword.
#[uniffi::export]
pub fn write_snippets(snippets: Vec<SnippetText>) -> String {
    let quoted = |s: &str| serde_json::to_string(s).unwrap_or_default();
    let entries: Vec<String> = snippets
        .iter()
        .map(|s| {
            let mut fields =
                vec![format!("    \"name\": {}", quoted(&s.name)), format!("    \"text\": {}", quoted(&s.text))];
            if !s.keyword.is_empty() {
                fields.push(format!("    \"keyword\": {}", quoted(&s.keyword)));
            }
            format!("  {{\n{}\n  }}", fields.join(",\n"))
        })
        .collect();
    if entries.is_empty() { "[]\n".into() } else { format!("[\n{}\n]\n", entries.join(",\n")) }
}

/// The saved snippets; `None` if there is no file yet. A file that can't be read is an error, so
/// it is never written over.
#[uniffi::export]
pub fn load_snippets(path: String) -> Result<Option<Vec<SnippetText>>, FileError> {
    match fs::read(path) {
        Ok(data) => read_snippets(data).map(Some),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(None),
        Err(e) => Err(failed(e)),
    }
}

#[uniffi::export]
pub fn save_snippets(path: String, snippets: Vec<SnippetText>) -> Result<(), FileError> {
    let path = Path::new(&path);
    path.parent().map_or(Ok(()), fs::create_dir_all).map_err(failed)?;
    write_whole(path, write_snippets(snippets).as_bytes(), Some(0o600)).map_err(failed)
}

/// What to do with each snippet of another list.
#[derive(Debug, PartialEq, uniffi::Enum)]
pub enum SnippetMerge {
    Add,
    /// It has the keyword of the snippet at this position, and replaces it.
    Replace { at: u32 },
    Skip,
}

/// One with a keyword you already have replaces yours when `replacing` (an import), and is left
/// out otherwise (restoring a backup).
#[uniffi::export]
pub fn merge_snippets(mine: Vec<SnippetText>, other: Vec<SnippetText>, replacing: bool) -> Vec<SnippetMerge> {
    let mut all = mine;
    other
        .into_iter()
        .map(|new| {
            let same = all.iter().position(|s| {
                if new.keyword.is_empty() {
                    s.keyword.is_empty() && s.text == new.text
                } else {
                    s.keyword == new.keyword
                }
            });
            match same {
                None => {
                    all.push(new);
                    SnippetMerge::Add
                }
                Some(i) if replacing && all[i] != new => {
                    all[i] = new;
                    SnippetMerge::Replace { at: i as u32 }
                }
                Some(_) => SnippetMerge::Skip,
            }
        })
        .collect()
}

/// Remembers the last 100 characters typed, in memory only, and says when they end in a keyword.
#[derive(Default, uniffi::Object)]
pub struct KeywordWatcher {
    typed: Mutex<String>,
}

const REMEMBERED: usize = 100;

#[uniffi::export]
impl KeywordWatcher {
    #[uniffi::constructor]
    pub fn new() -> Self {
        Self::default()
    }

    pub fn reset(&self) {
        self.typed.lock().unwrap().clear();
    }

    pub fn backspace(&self) {
        let mut typed = self.typed.lock().unwrap();
        if let Some((end, _)) = typed.grapheme_indices(true).next_back() {
            typed.truncate(end);
        }
    }

    /// The position of the keyword that was just completed; the longest if several end here.
    #[uniffi::method(name = "type")]
    pub fn type_text(&self, text: String, keywords: Vec<String>) -> Option<u32> {
        let mut typed = self.typed.lock().unwrap();
        let mut found = None;
        for character in text.graphemes(true) {
            typed.push_str(character);
            let extra = typed.graphemes(true).count().saturating_sub(REMEMBERED);
            if extra > 0 {
                let start = typed.grapheme_indices(true).nth(extra).map_or(0, |(i, _)| i);
                typed.drain(..start);
            }
            let ending = keywords.iter().enumerate().filter(|(_, k)| !k.is_empty() && typed.ends_with(k.as_str()));
            if let Some((i, _)) = ending.max_by_key(|(_, k)| k.graphemes(true).count()) {
                found = Some(i as u32);
                typed.clear();
            }
        }
        found
    }
}

#[derive(Debug, PartialEq, uniffi::Record)]
pub struct FilledSnippet {
    pub text: String,
    /// How far to move the cursor left afterwards, for `{cursor}`.
    pub cursor_back: u32,
}

static PLACEHOLDER: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r#"\{(date|time|datetime|day|clipboard|cursor|uuid)((?:\s+\w+="[^"]*")*)\s*\}"#).unwrap()
});
static OPTION: LazyLock<Regex> = LazyLock::new(|| Regex::new(r#"(\w+)="([^"]*)""#).unwrap());

/// Fills in `{date}`, `{time}`, `{datetime}`, `{day}` (each taking `format="dd/MM/yyyy"` and
/// `offset="+1d"`), `{clipboard}`, `{uuid}` and `{cursor}`. Any other braces stay as they are.
/// `now` is in seconds since 1970.
#[uniffi::export]
pub fn fill_snippet(text: String, clipboard: String, now: f64) -> FilledSnippet {
    let now = DateTime::from_timestamp_millis((now * 1000.0) as i64).unwrap_or_default().with_timezone(&Local);
    let mut out = String::new();
    let mut cursor = None;
    let mut end = 0;
    for m in PLACEHOLDER.captures_iter(&text) {
        let whole = m.get(0).unwrap();
        out.push_str(&text[end..whole.start()]);
        end = whole.end();
        let options = &m[2];
        let option =
            |name: &str| OPTION.captures_iter(options).filter(|o| &o[1] == name).last().map(|o| o[2].to_string());
        let format = match &m[1] {
            "clipboard" => {
                out.push_str(&clipboard);
                continue;
            }
            "uuid" => {
                out.push_str(&uuid());
                continue;
            }
            "cursor" => {
                cursor = Some(out.len());
                continue;
            }
            "time" => "h:mm a",
            "datetime" => "d MMM yyyy 'at' h:mm a",
            "day" => "EEEE",
            _ => "d MMM yyyy",
        };
        let date = shift(now, &option("offset").unwrap_or_default());
        out.push_str(&format_date(date, option("format").as_deref().unwrap_or(format)));
    }
    out.push_str(&text[end..]);
    let cursor_back = cursor.map_or(0, |c| out[c..].graphemes(true).count() as u32);
    FilledSnippet { text: out, cursor_back }
}

/// A random (version 4) UUID.
pub fn uuid() -> String {
    let mut b = [0u8; 16];
    let _ = getrandom::fill(&mut b);
    b[6] = b[6] & 0x0f | 0x40;
    b[8] = b[8] & 0x3f | 0x80;
    let hex: String = b.iter().map(|b| format!("{b:02X}")).collect();
    format!("{}-{}-{}-{}-{}", &hex[..8], &hex[8..12], &hex[12..16], &hex[16..20], &hex[20..])
}

/// "+2d -1M": minutes (m), hours (h), days (d), months (M), years (y).
fn shift(date: DateTime<Local>, offset: &str) -> DateTime<Local> {
    offset.split(' ').fold(date, |date, step| {
        let moved = || {
            let (number, unit) = step.split_at_checked(step.len().checked_sub(1)?)?;
            let n: i64 = number.parse().ok()?;
            let months = |n: i64| {
                let by = Months::new(u32::try_from(n.unsigned_abs()).ok()?);
                let day = date.naive_local();
                local(if n < 0 { day.checked_sub_months(by) } else { day.checked_add_months(by) }?)
            };
            match unit {
                "m" => date.checked_add_signed(Duration::try_minutes(n)?),
                "h" => date.checked_add_signed(Duration::try_hours(n)?),
                "d" => local(date.naive_local().checked_add_signed(Duration::try_days(n)?)?),
                "M" => months(n),
                "y" => months(n.checked_mul(12)?),
                _ => None,
            }
        };
        moved().unwrap_or(date)
    })
}

/// A wall-clock time; one that the clocks skip moves an hour on.
fn local(time: NaiveDateTime) -> Option<DateTime<Local>> {
    let at = |t: NaiveDateTime| Local.from_local_datetime(&t).earliest();
    at(time).or_else(|| at(time + Duration::hours(1)))
}

const MONTHS: [&str; 12] = [
    "January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November",
    "December",
];
const DAYS: [&str; 7] = ["Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"];

/// A date in the patterns macOS uses ("EEE d MMM yyyy, HH:mm"), in English.
fn format_date(date: DateTime<Local>, pattern: &str) -> String {
    let mut out = String::new();
    let mut rest = pattern.chars().peekable();
    while let Some(c) = rest.next() {
        if c == '\'' {
            // Quoted text; two quotes are one quote.
            if rest.next_if_eq(&'\'').is_some() {
                out.push('\'');
                continue;
            }
            while let Some(c) = rest.next() {
                if c != '\'' || rest.next_if_eq(&'\'').is_some() {
                    out.push(c);
                } else {
                    break;
                }
            }
        } else if c.is_ascii_alphabetic() {
            let mut n = 1;
            while rest.next_if_eq(&c).is_some() {
                n += 1;
            }
            out.push_str(&field(date, c, n));
        } else {
            out.push(c);
        }
    }
    out
}

fn field(date: DateTime<Local>, letter: char, n: usize) -> String {
    let number = |v: i64| format!("{v:0n$}");
    let year = |y: i32| if n == 2 { format!("{:02}", y.rem_euclid(100)) } else { number(y.into()) };
    let name = |full: &str| match n {
        4 => full.to_string(),
        5 => full[..1].to_string(),
        6 if letter.eq_ignore_ascii_case(&'e') || letter == 'c' => full[..2].to_string(),
        _ => full[..3].to_string(),
    };
    let weekday = date.weekday().num_days_from_sunday() as usize;
    // Weeks start on Sunday, and the one with 1 January in it is the first.
    let to_saturday = date.date_naive() + Duration::days(6 - weekday as i64);
    let hour = i64::from(date.hour());
    match letter {
        'y' | 'u' => year(date.year()),
        'Y' => year(to_saturday.year()),
        'G' => if n == 4 { "Anno Domini" } else if n == 5 { "A" } else { "AD" }.into(),
        'M' | 'L' if n > 2 => name(MONTHS[date.month0() as usize]),
        'M' | 'L' => number(date.month().into()),
        'Q' | 'q' => match (date.month0() / 3 + 1, n) {
            (q, 1 | 2 | 5) => format!("{q:0width$}", width = if n == 2 { 2 } else { 1 }),
            (q, 3) => format!("Q{q}"),
            (q, _) => format!("{} quarter", ["1st", "2nd", "3rd", "4th"][q as usize - 1]),
        },
        'w' if to_saturday.year() != date.year() => number(1),
        'w' => number(i64::from(to_saturday.ordinal0()) / 7 + 1),
        'd' => number(date.day().into()),
        'D' => number(date.ordinal().into()),
        'F' => number(i64::from(date.day0()) / 7 + 1),
        'E' => name(DAYS[weekday]),
        'e' | 'c' if n > 2 => name(DAYS[weekday]),
        'e' | 'c' => number(weekday as i64 + 1),
        'a' => match (hour < 12, n) {
            (true, 5) => "a",
            (false, 5) => "p",
            (true, _) => "AM",
            (false, _) => "PM",
        }
        .into(),
        'H' => number(hour),
        'k' => number(if hour == 0 { 24 } else { hour }),
        'h' => number(if hour % 12 == 0 { 12 } else { hour % 12 }),
        'K' => number(hour % 12),
        'm' => number(date.minute().into()),
        's' => number(date.second().into()),
        'S' => format!("{:09}{:0>n$}", date.nanosecond() % 1_000_000_000, "")[..n].into(),
        'A' => number(i64::from(date.num_seconds_from_midnight()) * 1000 + i64::from(date.timestamp_subsec_millis())),
        'Z' | 'z' | 'X' | 'x' | 'O' | 'v' | 'V' => zone(date, letter, n),
        _ => String::new(),
    }
}

fn zone(date: DateTime<Local>, letter: char, n: usize) -> String {
    let minutes = date.offset().fix().local_minus_utc() / 60;
    let (sign, h, m) = (if minutes < 0 { '-' } else { '+' }, minutes.abs() / 60, minutes.abs() % 60);
    match (letter, n) {
        ('X', _) | ('Z', 5) if minutes == 0 => "Z".into(),
        ('X' | 'x', 1) if m == 0 => format!("{sign}{h:02}"),
        ('X' | 'x', 3 | 5) | ('Z', 5) => format!("{sign}{h:02}:{m:02}"),
        ('X' | 'x', _) | ('Z', 1..=3) => format!("{sign}{h:02}{m:02}"),
        _ if minutes == 0 => "GMT".into(),
        ('Z' | 'z' | 'O' | 'v' | 'V', 4) => format!("GMT{sign}{h:02}:{m:02}"),
        _ if m == 0 => format!("GMT{sign}{h}"),
        _ => format!("GMT{sign}{h}:{m:02}"),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn matches_keywords() {
        let w = KeywordWatcher::new();
        let keys = || vec![":name".to_string(), "x:name".into(), String::new()];
        assert_eq!(w.type_text("hello :nam".into(), keys()), None);
        assert_eq!(w.type_text("e".into(), keys()), Some(0));
        w.type_text(":na👩‍👩‍👧".into(), keys());
        w.backspace();
        assert_eq!(w.type_text("me".into(), keys()), Some(0));
        assert_eq!(w.type_text("x:name".into(), keys()), Some(1));
        w.type_text("é".repeat(500), keys());
        assert_eq!(w.typed.lock().unwrap().graphemes(true).count(), REMEMBERED);
    }

    #[test]
    fn fills_in_placeholders() {
        let fill = |t: &str| fill_snippet(t.into(), "{date}".into(), 86_400.0 * 200.0 + 43_200.0);
        assert_eq!(fill(r#"{date format="MM/dd/yyyy"}"#).text, "07/20/1970");
        assert_eq!(fill(r#"{date format="dd MMM" offset="+1d +1M"}"#).text, "21 Aug");
        assert_eq!(fill("a {clipboard} b").text, "a {date} b");
        assert_eq!(fill("${HOME} {x} {}").text, "${HOME} {x} {}");
        assert_eq!(fill("<b>{cursor}é</b>"), FilledSnippet { text: "<b>é</b>".into(), cursor_back: 5 });
        assert_eq!(fill("{uuid}").text.len(), 36);
        assert_eq!(fill(r#"{date offset="x é +"}"#).text, "20 Jul 1970");
    }
}
