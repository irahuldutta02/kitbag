//! Videos for the player: browsing folders, looking inside files and converting them with FFmpeg.

use std::{
    cmp::Ordering,
    collections::HashMap,
    env, fs,
    io::{Read, Seek, SeekFrom},
    iter::Peekable,
    os::unix::fs::MetadataExt,
    path::{Component, Path, PathBuf},
    process::{Command, Output, Stdio},
    str::Chars,
    sync::{Arc, Mutex},
    thread,
    time::{SystemTime, UNIX_EPOCH},
};

use md5::{Digest, Md5};
use percent_encoding::percent_decode_str;
use serde::{Deserialize, Serialize};

use crate::{
    clipboard::hex,
    files::{failed, write_whole},
    filter::fold,
    png_palette::FileError,
    shell::{ProgramRun, first_program, home},
    snippets::uuid,
};

const VIDEOS: [&str; 11] = ["mkv", "mp4", "m4v", "mov", "avi", "webm", "ts", "flv", "wmv", "mpg", "mpeg"];
const IMAGES: [&str; 10] = ["jpg", "jpeg", "png", "webp", "heic", "heif", "gif", "tiff", "tif", "bmp"];
const SUBTITLES: [&str; 5] = ["srt", "ass", "ssa", "vtt", "sub"];

/// The longest position (about a month) a request may name; anything beyond is junk.
pub const MAX_SECONDS: f64 = 86_400.0 * 30.0;

fn has_type(path: &str, types: &[&str]) -> bool {
    let kind = Path::new(path).extension().unwrap_or_default().to_string_lossy().to_lowercase();
    types.contains(&kind.as_str())
}

#[uniffi::export]
pub fn is_video_path(path: String) -> bool {
    has_type(&path, &VIDEOS)
}

pub fn is_subtitle_path(path: &str) -> bool {
    has_type(path, &SUBTITLES)
}

pub fn is_image_path(path: &str) -> bool {
    has_type(path, &IMAGES)
}

/// File name extensions, without the dot.
#[uniffi::export]
pub fn video_extensions() -> Vec<String> {
    VIDEOS.map(Into::into).into()
}

#[uniffi::export]
pub fn subtitle_extensions() -> Vec<String> {
    SUBTITLES.map(Into::into).into()
}

// Paths

/// Accepts pasted paths: quotes, file:// addresses, escaped spaces, `~`. An empty one means
/// `fallback`, or else the home folder.
#[uniffi::export]
pub fn expand_video_path(path: String, fallback: String) -> String {
    let mut p = path.trim().to_string();
    if p.to_lowercase().starts_with("file://") {
        let rest = &p[7..];
        p = percent_decode_str(&rest[rest.find('/').unwrap_or(0)..]).decode_utf8_lossy().into();
    }
    for quote in ['"', '\''] {
        if let Some(inner) = p.strip_prefix(quote).and_then(|p| p.strip_suffix(quote)) {
            p = inner.into();
            break;
        }
    }
    // A real file name may hold a backslash, so only for a path that doesn't exist as it is.
    if p.contains('\\') && !from_home(&p).exists() {
        let mut out = String::new();
        let mut chars = p.chars();
        while let Some(c) = chars.next() {
            out.push(if c == '\\' { chars.next().unwrap_or(c) } else { c });
        }
        p = out.trim().into();
    }
    if p.is_empty() {
        return if fallback.is_empty() { text(&home()) } else { expand_video_path(fallback, String::new()) };
    }
    let mut clean = PathBuf::from("/");
    for part in from_home(&p).components() {
        match part {
            Component::Normal(name) => clean.push(name),
            Component::ParentDir => drop(clean.pop()),
            _ => {}
        }
    }
    text(&clean)
}

fn from_home(path: &str) -> PathBuf {
    match path.strip_prefix('~') {
        Some("") => home(),
        Some(rest) if rest.starts_with('/') => home().join(rest.trim_start_matches('/')),
        _ => path.into(),
    }
}

fn text(path: &Path) -> String {
    path.to_string_lossy().into()
}

pub fn expand(path: &str) -> String {
    expand_video_path(path.into(), String::new())
}

/// A usable position from a request: 0 if it is missing, `None` if it makes no sense.
pub fn parse_seconds(text: Option<&str>) -> Option<f64> {
    match text {
        None | Some("") => Some(0.0),
        Some(t) => t.parse().ok().filter(|s| (0.0..=MAX_SECONDS).contains(s)),
    }
}

// Folders

#[derive(Serialize)]
pub struct Listing {
    pub dir: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub file: Option<String>,
    pub parent: String,
    pub entries: Vec<Entry>,
}

#[derive(Serialize)]
pub struct Entry {
    pub name: String,
    #[serde(rename = "type")]
    pub kind: &'static str,
    pub path: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub size: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub ext: Option<String>,
}

/// The folders and videos in a folder, or in the folder of a file.
pub fn list_folder(path: Option<&str>, fallback: &str) -> Result<Listing, String> {
    let path = path.unwrap_or_default();
    let mut target = expand_video_path(path.into(), fallback.into());
    if !Path::new(&target).exists() {
        if !path.is_empty() {
            return Err(format!("Folder not found: {target}"));
        }
        target = text(&home()); // the default folder may not exist yet
    }
    let is_folder = Path::new(&target).is_dir();
    let parent = |p: &str| text(Path::new(p).parent().unwrap_or(Path::new("/")));
    let dir = if is_folder { target.clone() } else { parent(&target) };
    let mut entries: Vec<Entry> = fs::read_dir(&dir)
        .map_err(|e| format!("This folder can't be opened: {e}"))?
        .flatten()
        .filter_map(|e| {
            let name = e.file_name().to_string_lossy().into_owned();
            let path = e.path();
            if name.starts_with('.') || is_hidden(&e.metadata().ok()?) {
                return None;
            }
            let about = e.metadata().ok()?;
            let path_text = text(&path);
            if about.is_dir() {
                return Some(Entry { name, kind: "dir", path: path_text, size: None, ext: None });
            }
            let ext = path.extension()?.to_string_lossy().to_uppercase();
            has_type(&path_text, &VIDEOS).then_some(Entry {
                name,
                kind: "video",
                path: path_text,
                size: Some(about.len()),
                ext: Some(ext),
            })
        })
        .collect();
    entries.sort_by(|a, b| a.kind.cmp(b.kind).then_with(|| natural_order(&a.name, &b.name)));
    Ok(Listing { parent: parent(&dir), dir, file: (!is_folder).then_some(target), entries })
}

fn is_hidden(about: &fs::Metadata) -> bool {
    use std::os::macos::fs::MetadataExt;
    about.st_flags() & libc::UF_HIDDEN != 0
}

/// The order of names in Finder: "Episode 2" before "Episode 10".
fn natural_order(a: &str, b: &str) -> Ordering {
    /// Spaces, then signs, then digits, then letters.
    fn rank(c: char) -> u8 {
        match c {
            _ if c.is_whitespace() => 0,
            _ if c.is_ascii_digit() => 2,
            _ if c.is_alphanumeric() => 3,
            _ => 1,
        }
    }
    fn number(chars: &mut Peekable<Chars>) -> String {
        let mut digits = String::new();
        while let Some(d) = chars.next_if(char::is_ascii_digit) {
            digits.push(d);
        }
        digits.trim_start_matches('0').into()
    }
    let (x, y) = (fold(a), fold(b));
    let (mut x, mut y) = (x.chars().peekable(), y.chars().peekable());
    loop {
        let order = match (x.peek().copied(), y.peek().copied()) {
            (None, None) => return a.cmp(b),
            (None, _) => return Ordering::Less,
            (_, None) => return Ordering::Greater,
            (Some(c), Some(d)) if c.is_ascii_digit() && d.is_ascii_digit() => {
                let (n, m) = (number(&mut x), number(&mut y));
                n.len().cmp(&m.len()).then(n.cmp(&m))
            }
            (Some(c), Some(d)) => {
                x.next();
                y.next();
                rank(c).cmp(&rank(d)).then(c.cmp(&d))
            }
        };
        if order.is_ne() {
            return order;
        }
    }
}

// FFmpeg

#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct FfmpegStatus {
    pub ffmpeg_path: Option<String>,
    pub ffprobe_path: Option<String>,
    pub version: Option<String>,
}

pub const NO_FFMPEG: &str = "FFmpeg isn't installed. Install it from Kitbag Settings (brew install ffmpeg).";

/// Where `ffmpeg` and `ffprobe` are. `custom` is a program or a folder chosen in Settings.
pub fn find_ffmpeg(custom: &str) -> (Option<String>, Option<String>) {
    let search = env::var("PATH").unwrap_or_default();
    let folders = || {
        let usual = ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin"];
        usual.into_iter().chain(search.split(':').filter(|f| !f.is_empty())).map(PathBuf::from)
    };
    let chosen = (!custom.trim().is_empty()).then(|| PathBuf::from(expand(custom)));
    let chosen = chosen.map(|p| if p.is_dir() { p.join("ffmpeg") } else { p });
    let ffmpeg = first_program(chosen.into_iter().chain(folders().map(|f| f.join("ffmpeg"))));
    let beside = ffmpeg.as_ref().and_then(|f| Some(Path::new(f).parent()?.to_path_buf()));
    let ffprobe = first_program(beside.into_iter().chain(folders()).map(|f| f.join("ffprobe")));
    (ffmpeg, ffprobe)
}

#[uniffi::export]
pub fn check_ffmpeg(custom: String) -> FfmpegStatus {
    let (ffmpeg_path, ffprobe_path) = find_ffmpeg(&custom);
    let version = ffmpeg_path.as_ref().and_then(|f| {
        let out = collect(Command::new(f).arg("-version")).ok()?;
        let text = String::from_utf8_lossy(&out.stdout);
        let line = text.lines().next()?;
        // "ffmpeg version 7.1 Copyright …"
        Some(line.strip_prefix("ffmpeg version ").and_then(|l| l.split(' ').next()).unwrap_or(line).to_string())
    });
    FfmpegStatus { ffmpeg_path, ffprobe_path, version }
}

fn collect(command: &mut Command) -> std::io::Result<Output> {
    command.stdin(Stdio::null()).output()
}

#[derive(Clone, Debug, Serialize)]
pub struct Probe {
    pub duration: f64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub video: Option<VideoTrack>,
    pub audio: Vec<Track>,
    pub subs: Vec<Track>,
    pub external: Vec<SubtitleFile>,
    /// Only for what looks like an unfinished download: how much of it is really on disk, 0 to 1.
    #[serde(rename = "onDisk", skip_serializing_if = "Option::is_none")]
    pub on_disk: Option<f64>,
}

#[derive(Clone, Debug, Serialize)]
pub struct VideoTrack {
    pub codec: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub pix_fmt: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub width: Option<u32>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub height: Option<u32>,
}

#[derive(Clone, Debug, Serialize)]
pub struct Track {
    /// From 1, among the tracks of its kind.
    pub id: usize,
    pub lang: String,
    pub title: String,
    pub codec: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub channels: Option<u32>,
    pub default: bool,
}

#[derive(Clone, Debug, Serialize)]
pub struct SubtitleFile {
    pub name: String,
    pub path: String,
}

fn read_probe(json: &[u8], file: &str) -> Result<Probe, String> {
    #[derive(Deserialize)]
    struct Answer {
        #[serde(default)]
        streams: Vec<Stream>,
        format: Option<Format>,
    }
    #[derive(Deserialize)]
    struct Format {
        duration: Option<String>,
    }
    #[derive(Deserialize)]
    struct Stream {
        codec_type: Option<String>,
        codec_name: Option<String>,
        pix_fmt: Option<String>,
        width: Option<u32>,
        height: Option<u32>,
        channels: Option<u32>,
        #[serde(default)]
        tags: HashMap<String, String>,
        #[serde(default)]
        disposition: HashMap<String, i64>,
    }
    let answer: Answer = serde_json::from_slice(json).map_err(|_| "ffprobe could not read this file.")?;
    let duration = answer.format.and_then(|f| f.duration?.parse().ok()).unwrap_or(0.0);
    let mut probe = Probe {
        duration,
        video: None,
        audio: Vec::new(),
        subs: Vec::new(),
        external: subtitles_beside(Path::new(file)),
        on_disk: None,
    };
    for s in answer.streams {
        let (tracks, codec) = match s.codec_type.as_deref() {
            Some("audio") => (&mut probe.audio, "audio"),
            Some("subtitle") => (&mut probe.subs, "sub"),
            Some("video") if probe.video.is_none() => {
                let codec = s.codec_name.unwrap_or_else(|| "unknown".into());
                probe.video = Some(VideoTrack { codec, pix_fmt: s.pix_fmt, width: s.width, height: s.height });
                continue;
            }
            _ => continue,
        };
        let tag = |name: &str| s.tags.get(name).or_else(|| s.tags.get(&name.to_uppercase())).cloned();
        tracks.push(Track {
            id: tracks.len() + 1,
            lang: tag("language").unwrap_or_else(|| "und".into()),
            title: tag("title").unwrap_or_default(),
            codec: s.codec_name.unwrap_or_else(|| codec.into()),
            channels: s.channels,
            default: s.disposition.get("default").is_some_and(|d| *d != 0),
        });
    }
    Ok(probe)
}

/// Subtitle files next to a video whose names start like its own.
fn subtitles_beside(video: &Path) -> Vec<SubtitleFile> {
    let base = video.file_stem().unwrap_or_default().to_string_lossy();
    let folder = fs::read_dir(video.parent().unwrap_or(Path::new("/")));
    let mut found: Vec<SubtitleFile> = folder
        .into_iter()
        .flatten()
        .flatten()
        .map(|e| SubtitleFile { name: e.file_name().to_string_lossy().into(), path: text(&e.path()) })
        .filter(|s| !s.name.starts_with('.') && s.name.starts_with(&*base) && is_subtitle_path(&s.path))
        .collect();
    found.sort_by(|a, b| natural_order(&a.name, &b.name));
    found
}

/// Downloaders reserve the full size first, so what is missing is holes or zeros. Going to such a
/// part can never work. `None` when the file looks complete.
fn unfinished_share(path: &Path) -> Option<f64> {
    let about = fs::metadata(path).ok().filter(|m| m.len() > 0)?;
    let used = about.blocks() * 512;
    // Some network volumes say 0 blocks.
    let share = if used > 0 { (used as f64 / about.len() as f64).min(1.0) } else { 1.0 };
    if share < 0.9 && about.len() > 50_000_000 {
        return Some(share);
    }
    // One filled with zeros first has no holes, but ends in zeros.
    let mut file = fs::File::open(path).ok()?;
    file.seek(SeekFrom::Start(about.len().saturating_sub(65_536))).ok()?;
    let mut tail = Vec::new();
    file.take(65_536).read_to_end(&mut tail).ok()?;
    (!tail.is_empty() && tail.iter().all(|b| *b == 0)).then_some(share.min(0.99))
}

/// What the player asked for.
pub struct StreamRequest<'a> {
    pub file: &'a str,
    /// From 1.
    pub audio: usize,
    pub from: f64,
    pub enhance: bool,
    pub hardware: bool,
    /// The browser plays HEVC itself.
    pub plays_hevc: bool,
}

/// FFmpeg's arguments for a stream the browser can play.
pub fn stream_arguments(r: &StreamRequest, probe: &Probe) -> Vec<String> {
    let video = probe.video.as_ref();
    let codec = video.map_or("", |v| v.codec.as_str());
    let plain_h264 = codec == "h264" && video.and_then(|v| v.pix_fmt.as_deref()) == Some("yuv420p");
    // Copying costs almost no processor time. H.264 is only copied from the start. HEVC also from
    // a key frame, which the player has looked up (`keyframe_time`).
    let copy_hevc = r.plays_hevc && codec == "hevc";
    let copy = !r.enhance && (copy_hevc || (plain_h264 && r.from == 0.0));
    let seconds = |s: f64| format!("{s:.3}");
    let audio = r.audio.max(1) - 1;

    let mut args: Vec<String> = Vec::new();
    let mut add = |more: &[&str]| args.extend(more.iter().map(|&a| a.to_string()));
    add(&["-nostdin", "-v", "error"]);
    if r.hardware && !copy {
        add(&["-hwaccel", "videotoolbox"]); // falls back to software on its own
    }
    if copy && r.from > 0.0 {
        // Sent to exactly the key frame, ffmpeg aims about 0.13 s early for files with B-frames and
        // starts one whole key frame back, while the sound starts where asked: they would stay that
        // far apart. So aim the picture slightly later, and add the same amount back to its times.
        let nudge = 0.15;
        add(&["-noaccurate_seek", "-ss", &seconds(r.from + nudge), "-itsoffset", &seconds(nudge), "-i", r.file]);
        add(&["-ss", &seconds(r.from), "-i", r.file, "-map", "0:v:0", "-map", &format!("1:a:{audio}?")]);
    } else {
        add(&["-ss", &seconds(r.from), "-i", r.file, "-map", "0:v:0", "-map", &format!("0:a:{audio}?")]);
    }
    if copy {
        add(&["-c:v", "copy"]);
        if copy_hevc {
            add(&["-tag:v", "hvc1"]);
        }
    } else {
        if r.enhance {
            add(&["-vf", "hqdn3d=1.5:1.5:6:6,unsharp=5:5:0.7:5:5:0.0"]);
        }
        if r.hardware {
            let rate = if r.enhance { "12M" } else { "8M" };
            add(&["-c:v", "h264_videotoolbox", "-allow_sw", "1", "-b:v", rate, "-pix_fmt", "yuv420p"]);
        } else {
            add(&["-c:v", "libx264", "-preset", "veryfast", "-crf", "20", "-pix_fmt", "yuv420p"]);
        }
    }
    add(&["-c:a", "aac", "-b:a", "192k", "-ac", "2", "-af", "aresample=async=1:first_pts=0", "-sn"]);
    // delay_moov lets each track's start offset be recorded. Without it picture and sound drift
    // apart by several frames.
    add(&["-map_chapters", "-1", "-movflags", "frag_keyframe+empty_moov+delay_moov+default_base_moof"]);
    add(&["-f", "mp4", "pipe:1"]);
    args
}

// The engine: everything that is remembered or kept on disk

const SPRITE_COLUMNS: u32 = 10;
const SPRITES_PER_SHEET: u32 = SPRITE_COLUMNS * SPRITE_COLUMNS;
const SPRITE_WIDTH: u32 = 200;

/// Preview pictures for the timeline. A sheet is one JPEG of 100 of them.
#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SpriteInfo {
    /// Seconds of video between two pictures.
    pub interval: f64,
    pub cols: u32,
    pub per_sheet: u32,
    pub w: u32,
    pub h: u32,
    pub count: u32,
    /// Sheets the whole film needs, and how many are complete.
    pub sheets: u32,
    pub ready: u32,
    pub running: bool,
    /// Over, successfully or not: no more sheets will appear.
    pub done: bool,
}

pub struct VideoEngine {
    cache: PathBuf,
    probes: Mutex<HashMap<String, Arc<Probe>>>,
    /// Sprite folders being filled.
    sprite_jobs: Mutex<HashMap<PathBuf, Arc<ProgramRun>>>,
    /// Held while FFmpeg makes sprites, and thumbnails: one of each at a time.
    sprite_turn: Mutex<()>,
    thumbnail_turn: Mutex<()>,
    wallpaper: Mutex<String>,
}

/// Makes a JPEG of a picture file, at most `side` pixels long.
pub type RenderImage<'a> = &'a dyn Fn(&str, u32, f64) -> Option<Vec<u8>>;

impl VideoEngine {
    pub fn new(cache: PathBuf) -> Self {
        Self {
            cache,
            probes: Mutex::default(),
            sprite_jobs: Mutex::default(),
            sprite_turn: Mutex::default(),
            thumbnail_turn: Mutex::default(),
            wallpaper: Mutex::default(),
        }
    }

    pub fn probe(&self, file: &str, custom: &str) -> Result<Arc<Probe>, String> {
        let about = fs::metadata(file).map_err(|_| format!("File not found: {file}"))?;
        let key = format!("{file}:{}:{}", about.mtime(), about.mtime_nsec());
        if let Some(known) = self.probes.lock().unwrap().get(&key) {
            return Ok(known.clone());
        }
        let ffprobe = find_ffmpeg(custom).1.ok_or(NO_FFMPEG)?;
        let args = ["-v", "error", "-print_format", "json", "-show_streams", "-show_format"];
        let out = collect(Command::new(ffprobe).args(args).arg(file)).map_err(|e| format!("Failed to launch ffprobe: {e}"))?;
        if !out.status.success() {
            let reason = String::from_utf8_lossy(&out.stderr).trim().to_string();
            return Err(if reason.is_empty() { "ffprobe could not read this file.".into() } else { reason });
        }
        let mut probe = read_probe(&out.stdout, file)?;
        probe.on_disk = unfinished_share(Path::new(file));
        let probe = Arc::new(probe);
        let mut known = self.probes.lock().unwrap();
        if known.len() > 128 {
            known.clear();
        }
        known.insert(key, probe.clone());
        Ok(probe)
    }

    /// Subtitles as WebVTT, from a subtitle file or from a track (from 1) of a video.
    pub fn subtitles(&self, video: Option<&str>, track: usize, file: Option<&str>, custom: &str) -> Result<Vec<u8>, String> {
        let ffmpeg = find_ffmpeg(custom).0.ok_or(NO_FFMPEG)?;
        let mut command = Command::new(ffmpeg);
        command.args(["-nostdin", "-v", "error", "-i"]);
        match (file, video) {
            (Some(f), _) if !Path::new(f).exists() => return Err("Subtitle file not found.".into()),
            (Some(f), _) => command.arg(f),
            (None, Some(v)) => command.arg(v).args(["-map", &format!("0:s:{}", track.max(1) - 1)]),
            _ => return Err("Missing subtitle source.".into()),
        };
        let out = collect(command.args(["-f", "webvtt", "pipe:1"])).map_err(|_| "Failed to run ffmpeg for subtitles.")?;
        if out.status.success() && !out.stdout.is_empty() {
            return Ok(out.stdout);
        }
        Err("Cannot convert this subtitle track (image-based subs like PGS/VobSub aren't supported).".into())
    }

    /// Where a copied stream from `time` really starts: ffmpeg picks its own key frame, which can
    /// be several seconds earlier. So ask ffmpeg itself.
    pub fn keyframe_time(&self, file: &str, time: f64, custom: &str) -> f64 {
        let (Some(ffmpeg), Some(ffprobe)) = find_ffmpeg(custom) else { return 0.0 };
        if time <= 0.0 || !has_type(file, &VIDEOS) {
            return 0.0;
        }
        let scratch = env::temp_dir().join(format!("kb-kf-{}.mkv", uuid()));
        let cut = ["-map", "0:v:0", "-c:v", "copy", "-frames:v", "1", "-an", "-sn", "-copyts", "-f", "matroska"];
        let show = ["-v", "error", "-select_streams", "v:0", "-show_entries", "packet=pts_time", "-of", "csv=p=0"];
        let find = || {
            let from = ["-nostdin", "-v", "error", "-y", "-noaccurate_seek", "-ss", &format!("{time:.3}"), "-i", file];
            let made = collect(Command::new(ffmpeg).args(from).args(cut).arg(&scratch)).ok()?;
            let out = made.status.success().then(|| collect(Command::new(ffprobe).args(show).arg(&scratch)))?.ok()?;
            let times = String::from_utf8_lossy(&out.stdout).lines().filter_map(|l| l.trim().parse().ok()).reduce(f64::min);
            times.filter(|_| out.status.success())
        };
        let found = find();
        let _ = fs::remove_file(&scratch);
        found.unwrap_or(time)
    }

    /// A small JPEG of a frame.
    pub fn thumbnail(&self, file: &str, custom: &str) -> Option<Vec<u8>> {
        let folder = self.cache.join("thumbs");
        let name = file_digest(file)?;
        let made = folder.join(format!("{name}.jpg"));
        let cached = || fs::read(&made).ok().filter(|d| !d.is_empty());
        if let Some(data) = cached() {
            return Some(data);
        }
        let ffmpeg = find_ffmpeg(custom).0?;
        fs::create_dir_all(&folder).ok()?;
        let _turn = self.thumbnail_turn.lock().unwrap();
        // Another request for it may have been first.
        if let Some(data) = cached() {
            return Some(data);
        }
        let scratch = folder.join(format!("{name}-{}.jpg", uuid()));
        for from in ["60", "10", "0"] {
            // taskpolicy -b: in the background, so browsing a big folder doesn't slow the Mac down.
            let mut command = Command::new("/usr/sbin/taskpolicy");
            command.args(["-b", &ffmpeg, "-nostdin", "-v", "error", "-y", "-hwaccel", "videotoolbox", "-ss", from, "-i", file]);
            command.args(["-frames:v", "1", "-vf", "scale=360:-2", "-q:v", "5"]).arg(&scratch);
            collect(&mut command).ok()?;
            if let Some(data) = fs::read(&scratch).ok().filter(|d| !d.is_empty()) {
                let _ = fs::rename(&scratch, &made);
                return Some(data);
            }
            let _ = fs::remove_file(&scratch);
        }
        None
    }

    // Timeline previews

    fn sprite_folder(&self, file: &str) -> Option<PathBuf> {
        Some(self.cache.join("sprites").join(format!("v2-{}", file_digest(file)?)))
    }

    /// What previews there are. Only with `start` are missing ones made, in the background.
    pub fn sprite_info(self: &Arc<Self>, file: &str, start: bool, custom: &str) -> Option<SpriteInfo> {
        let folder = self.sprite_folder(file)?;
        let probe = self.probe(file, custom).ok()?;
        let video = probe.video.as_ref()?;
        let (width, height) = (video.width.filter(|w| *w > 0)?, video.height.filter(|h| *h > 0)?);
        if !probe.duration.is_finite() || probe.duration <= 1.0 {
            return None;
        }
        let (w, h) = (SPRITE_WIDTH, sprite_height(width, height));
        let interval = sprite_interval(probe.duration);
        let count = (probe.duration / interval).ceil().max(1.0) as u32;
        let is_done = || folder.join("done").exists();
        let mut done = is_done();
        if !done && start {
            self.make_sprites(file, &folder, h, interval, probe.duration > 1_200.0, custom);
        }
        let running = self.sprite_jobs.lock().unwrap().contains_key(&folder);
        if !running {
            done = is_done();
        }
        Some(SpriteInfo {
            interval,
            cols: SPRITE_COLUMNS,
            per_sheet: SPRITES_PER_SHEET,
            w,
            h,
            count,
            sheets: count.div_ceil(SPRITES_PER_SHEET),
            ready: ready_sheets(&folder, done),
            running,
            done,
        })
    }

    /// A sheet (from 0), once it is complete.
    pub fn sprite_sheet(&self, file: &str, n: u32) -> Option<Vec<u8>> {
        let folder = self.sprite_folder(file)?;
        let ready = ready_sheets(&folder, folder.join("done").exists());
        (n < ready).then(|| fs::read(folder.join(sheet_name(n))).ok())?
    }

    fn make_sprites(self: &Arc<Self>, file: &str, folder: &Path, h: u32, interval: f64, key_frames: bool, custom: &str) {
        let Some(ffmpeg) = find_ffmpeg(custom).0 else { return };
        let run = ProgramRun::new();
        {
            let mut jobs = self.sprite_jobs.lock().unwrap();
            if jobs.contains_key(folder) {
                return;
            }
            jobs.insert(folder.into(), run.clone());
        }
        let mut command = Command::new(ffmpeg);
        command.args(["-nostdin", "-v", "error", "-y"]);
        // Of a film only key frames are read, which takes well under a minute; `fps` repeats the
        // last one to fill every place. A short clip has too few of them.
        if key_frames {
            command.args(["-skip_frame", "nokey"]);
        }
        let filter = format!(
            "setpts=PTS-STARTPTS,fps=1/{interval},scale={SPRITE_WIDTH}:{h}:flags=fast_bilinear,\
             tile={SPRITE_COLUMNS}x{SPRITE_COLUMNS}"
        );
        command.args(["-i", file, "-map", "0:v:0", "-an", "-sn", "-vf", &filter, "-q:v", "6"]);
        command.arg(folder.join("s%03d.jpg")).stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::null());
        let (engine, folder) = (self.clone(), folder.to_path_buf());
        thread::spawn(move || {
            let mut make = || {
                let _turn = engine.sprite_turn.lock().unwrap();
                if run.is_stopped() {
                    return None;
                }
                // Left over from a run that was cut short.
                let _ = fs::remove_dir_all(&folder);
                fs::create_dir_all(&folder).ok()?;
                let mut child = run.start(&mut command).ok()?;
                run.finish(&mut child).ok()?;
                // A failed run (an unfinished download, say) is over too, with the sheets it made.
                // A stopped one isn't marked, so the next request starts again.
                (!run.is_stopped()).then(|| fs::write(folder.join("done"), "").ok())?
            };
            make();
            engine.sprite_jobs.lock().unwrap().remove(&folder);
        });
    }

    pub fn stop_background_work(&self) {
        self.sprite_jobs.lock().unwrap().values().for_each(|run| run.stop());
    }

    // Backgrounds

    pub fn wallpaper(&self, source: Option<String>, render: RenderImage) -> Option<Vec<u8>> {
        let cached = self.cache.join("wallpaper.jpg");
        let Some((source, about)) = source.and_then(|s| Some((fs::metadata(&s).ok()?, s))).map(|(a, s)| (s, a)) else {
            return fs::read(cached).ok();
        };
        let key = format!("{source}:{}", about.mtime());
        if *self.wallpaper.lock().unwrap() == key
            && let Ok(data) = fs::read(&cached)
        {
            return Some(data);
        }
        let Some(data) = render(&source, 2560, 0.82) else { return fs::read(cached).ok() };
        if self.keep(&cached, &data) {
            *self.wallpaper.lock().unwrap() = key;
        }
        Some(data)
    }

    pub fn background(&self, path: &str, render: RenderImage) -> Option<Vec<u8>> {
        let about = fs::metadata(path).ok().filter(|_| is_image_path(path))?;
        let digest = hex(&Md5::digest(format!("{path}:{}", about.mtime()))[..6]);
        let cached = self.cache.join(format!("bg-{digest}.jpg"));
        if let Ok(data) = fs::read(&cached) {
            return Some(data);
        }
        let data = render(path, 2560, 0.84)?;
        self.keep(&cached, &data);
        Some(data)
    }

    fn keep(&self, file: &Path, data: &[u8]) -> bool {
        fs::create_dir_all(&self.cache).and_then(|()| write_whole(file, data, None)).is_ok()
    }
}

/// Names what is kept for a video; it changes when the file does. `None` if it isn't a video.
fn file_digest(file: &str) -> Option<String> {
    let about = fs::metadata(file).ok().filter(|_| has_type(file, &VIDEOS))?;
    Some(hex(&Md5::digest(format!("{file}:{}:{}", about.mtime(), about.len()))[..8]))
}

/// Even, as the encoder wants.
fn sprite_height(width: u32, height: u32) -> u32 {
    let half = f64::from(SPRITE_WIDTH) * f64::from(height) / f64::from(width) / 2.0;
    (half.round() as u32 * 2).max(2)
}

/// Short videos get about 100 pictures, films one every 10 seconds and very long ones fewer, so a
/// few sheets still cover them.
fn sprite_interval(duration: f64) -> f64 {
    match duration {
        ..=1_000.0 => (duration / 100.0).ceil().max(1.0),
        ..=9_000.0 => 10.0,
        _ => (duration / 900.0 / 5.0).ceil() * 5.0,
    }
}

fn sheet_name(n: u32) -> String {
    format!("s{:03}.jpg", n + 1)
}

/// A sheet is whole once the next one exists, or everything is done.
fn ready_sheets(folder: &Path, done: bool) -> u32 {
    let there = (0..).take_while(|n| folder.join(sheet_name(*n)).exists()).count() as u32;
    if done { there } else { there.saturating_sub(1) }
}

// Recent videos

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize, uniffi::Record)]
#[serde(rename_all = "camelCase")]
pub struct RecentVideo {
    pub path: String,
    pub name: String,
    pub position: f64,
    pub duration: f64,
    /// Seconds since 2001, as Apple counts.
    pub last_played_at: f64,
}

#[uniffi::export]
pub fn read_recent_videos(data: Vec<u8>) -> Vec<RecentVideo> {
    serde_json::from_slice(&data).unwrap_or_default()
}

#[uniffi::export]
pub fn write_recent_videos(recents: Vec<RecentVideo>) -> Result<Vec<u8>, FileError> {
    serde_json::to_vec(&recents).map_err(failed)
}

/// Whether this is far enough in, and far enough from the end, to go on from.
#[uniffi::export]
pub fn can_resume_video(position: f64, duration: f64) -> bool {
    duration > 0.0 && position > 15.0 && position < duration - 30.0
}

/// Puts a video on top of the list, with its position if that is worth going on from.
pub fn record_progress(recents: &mut Vec<RecentVideo>, path: &str, position: f64, duration: f64, remember: bool) {
    let path = expand(path);
    recents.retain(|r| r.path != path);
    let since_1970 = SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default().as_secs_f64();
    let recent = RecentVideo {
        name: Path::new(&path).file_name().unwrap_or_default().to_string_lossy().into(),
        path,
        position: if remember && can_resume_video(position, duration) { position } else { 0.0 },
        duration,
        last_played_at: since_1970 - 978_307_200.0,
    };
    recents.insert(0, recent);
    recents.truncate(20);
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn understands_pasted_paths() {
        let home = text(&home());
        let cases = [
            ("~", home.clone()),
            ("~/Movies", format!("{home}/Movies")),
            ("\"~/Movies\"", format!("{home}/Movies")),
            (" '~/Movies/' ", format!("{home}/Movies")),
            ("/tmp/My\\ Video\\ File.mkv", "/tmp/My Video File.mkv".into()),
            ("file:///tmp/hello%20world.mp4", "/tmp/hello world.mp4".into()),
            ("file://localhost/tmp/a.mp4", "/tmp/a.mp4".into()),
            ("/a/./b/../c//d", "/a/c/d".into()),
            ("/../..", "/".into()),
            ("\"", "/\"".into()),
        ];
        for (typed, path) in cases {
            assert_eq!(expand(typed), path, "{typed}");
        }
        assert_eq!(expand_video_path(" ".into(), "~/Downloads".into()), format!("{home}/Downloads"));
        assert_eq!(expand(""), home);
    }

    #[test]
    fn positions_must_make_sense() {
        assert_eq!(parse_seconds(None), Some(0.0));
        assert_eq!(parse_seconds(Some("12.5")), Some(12.5));
        for bad in ["nan", "inf", "-1", "x", "1e12"] {
            assert_eq!(parse_seconds(Some(bad)), None);
        }
    }

    #[test]
    fn lists_folders_then_videos_in_natural_order() {
        let root = tempfile::tempdir().unwrap();
        for d in ["Season 10", "Season 2", ".hidden"] {
            fs::create_dir(root.path().join(d)).unwrap();
        }
        for f in ["Episode 10.mkv", "episode 2.mp4", "notes.txt", ".secret.mp4"] {
            fs::write(root.path().join(f), "ab").unwrap();
        }
        let path = text(root.path());
        let list = list_folder(Some(&path), "").unwrap();
        let names: Vec<_> = list.entries.iter().map(|e| e.name.as_str()).collect();
        assert_eq!(names, ["Season 2", "Season 10", "episode 2.mp4", "Episode 10.mkv"]);
        assert_eq!((list.entries[2].ext.as_deref(), list.entries[2].size), (Some("MP4"), Some(2)));
        assert_eq!(list.file, None);
        // A file selects itself in its folder.
        let file = format!("{path}/episode 2.mp4");
        let list = list_folder(Some(&file), "").unwrap();
        assert_eq!((list.dir, list.file), (path.clone(), Some(file)));
        assert!(list_folder(Some(&format!("{path}/nope")), "").is_err());
        assert_eq!(list_folder(None, &format!("{path}/nope")).unwrap().dir, text(&home()));
    }

    #[test]
    fn names_sort_like_in_finder() {
        let mut names = ["b", "a10", "A2", "_x", "é", "a 1", "a02", "2", "f"];
        names.sort_by(|a, b| natural_order(a, b));
        assert_eq!(names, ["_x", "2", "a 1", "A2", "a02", "a10", "b", "é", "f"]);
    }

    fn probe(codec: &str) -> Probe {
        let json = format!(
            r#"{{"streams": [{{"codec_type": "video", "codec_name": "{codec}", "pix_fmt": "yuv420p", "width": 1920, "height": 1080}}]}}"#
        );
        read_probe(json.as_bytes(), "/nope/a.mp4").unwrap()
    }

    #[test]
    fn reads_tracks_and_finds_subtitles() {
        let dir = tempfile::tempdir().unwrap();
        for f in ["Movie.mkv", "Movie.en.srt", "Other.srt"] {
            fs::write(dir.path().join(f), "").unwrap();
        }
        let json = br#"{"format": {"duration": "3725.5"}, "streams": [
          {"codec_type": "video", "codec_name": "hevc", "pix_fmt": "yuv420p10le", "width": 3840, "height": 2160},
          {"codec_type": "audio", "codec_name": "eac3", "channels": 6, "tags": {"LANGUAGE": "eng", "title": "English 5.1"}, "disposition": {"default": 1}},
          {"codec_type": "audio", "codec_name": "aac", "channels": 2},
          {"codec_type": "subtitle", "codec_name": "subrip", "tags": {"language": "eng"}},
          {"codec_type": "video", "codec_name": "mjpeg"}]}"#;
        let p = read_probe(json, &text(&dir.path().join("Movie.mkv"))).unwrap();
        assert_eq!((p.duration, p.video.as_ref().unwrap().codec.as_str()), (3725.5, "hevc"));
        let audio: Vec<_> = p.audio.iter().map(|a| (a.id, a.lang.as_str(), a.title.as_str(), a.default)).collect();
        assert_eq!(audio, [(1, "eng", "English 5.1", true), (2, "und", "", false)]);
        assert_eq!((p.subs.len(), p.external.len(), p.external[0].name.as_str()), (1, 1, "Movie.en.srt"));
        let shown = serde_json::to_value(&p).unwrap();
        assert_eq!(shown["video"]["pix_fmt"], "yuv420p10le");
        assert!(shown["audio"][0]["default"] == true && shown.get("onDisk").is_none());
    }

    #[test]
    fn copies_only_what_browsers_can_play() {
        let args = |codec: &str, from: f64, enhance: bool, hardware: bool, plays_hevc: bool| {
            let r = StreamRequest { file: "/tmp/a.mp4", audio: 2, from, enhance, hardware, plays_hevc };
            stream_arguments(&r, &probe(codec)).join(" ")
        };
        let copied = args("h264", 0.0, false, true, false);
        assert!(copied.contains("-c:v copy") && copied.contains("0:a:1?") && !copied.contains("videotoolbox"));
        let later = args("h264", 45.0, false, true, false);
        assert!(later.contains("-ss 45.000 -i") && later.contains("h264_videotoolbox -allow_sw 1 -b:v 8M"));
        let enhanced = args("h264", 0.0, true, true, false);
        assert!(enhanced.contains("-vf hqdn3d") && enhanced.contains("12M"));
        assert!(args("h264", 10.0, false, false, false).contains("libx264"));
        assert!(args("hevc", 0.0, false, true, false).contains("h264_videotoolbox"));
        let hevc = args("hevc", 30.0, false, true, true);
        assert!(hevc.contains("-ss 30.150 -itsoffset 0.150 -i /tmp/a.mp4 -ss 30.000 -i") && hevc.contains("1:a:1?"));
        assert!(hevc.contains("-c:v copy -tag:v hvc1"));
    }

    #[test]
    fn notices_unfinished_downloads() {
        let dir = tempfile::tempdir().unwrap();
        let file = dir.path().join("a.mp4");
        fs::write(&file, [1; 9000]).unwrap();
        assert_eq!(unfinished_share(&file), None);
        fs::write(&file, [&[1; 9000][..], &[0; 70_000]].concat()).unwrap();
        assert_eq!(unfinished_share(&file), Some(0.99));
        fs::File::create(&file).unwrap().set_len(60_000_000).unwrap();
        assert!(unfinished_share(&file).is_some_and(|s| s <= 0.99));
    }

    #[test]
    fn spaces_previews_by_length() {
        assert_eq!([30.0, 250.0, 1_000.0, 7_200.0, 20_000.0].map(sprite_interval), [1.0, 3.0, 10.0, 10.0, 25.0]);
        assert_eq!((sprite_height(1920, 1080), sprite_height(1920, 800), sprite_height(9000, 1)), (112, 84, 2));
    }

    #[test]
    fn remembers_positions_worth_resuming() {
        let old = br#"[{"path":"/tmp/old.mkv","name":"old.mkv","position":50,"duration":100.5,"lastPlayedAt":788000000.25}]"#;
        let mut all = read_recent_videos(old.to_vec());
        assert_eq!(all[0].last_played_at, 788_000_000.25);
        record_progress(&mut all, "/tmp/a.mkv", 120.0, 600.0, true);
        record_progress(&mut all, "/tmp/b.mkv", 590.0, 600.0, true); // nearly over
        record_progress(&mut all, "/tmp/a.mkv", 130.0, 600.0, true);
        let shown: Vec<_> = all.iter().map(|r| (r.name.as_str(), r.position)).collect();
        assert_eq!(shown, [("a.mkv", 130.0), ("b.mkv", 0.0), ("old.mkv", 50.0)]);
        record_progress(&mut all, "/tmp/a.mkv", 130.0, 600.0, false);
        assert_eq!(all[0].position, 0.0);
        for n in 0..30 {
            record_progress(&mut all, &format!("/tmp/{n}.mkv"), 0.0, 0.0, true);
        }
        assert_eq!(all.len(), 20);
        assert_eq!(read_recent_videos(write_recent_videos(all.clone()).unwrap()), all);
    }
}
