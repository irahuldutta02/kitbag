//! The video player's web server. It only listens on this Mac, and only answers its own page.

use std::{
    collections::HashMap,
    io::{self, ErrorKind, Read, Write},
    net::{Ipv4Addr, Shutdown, TcpListener, TcpStream},
    os::fd::AsRawFd,
    path::Path,
    process::{Command, Stdio},
    sync::{
        Arc, Mutex,
        mpsc::{self, Receiver},
    },
    thread,
    time::{Duration, Instant},
};

use percent_encoding::percent_decode_str;
use serde::{Deserialize, Serialize};

use crate::{
    clipboard::hex,
    files::failed,
    png_palette::FileError,
    shell::ProgramRun,
    video::{
        MAX_SECONDS, NO_FFMPEG, RecentVideo, StreamRequest, VideoEngine, expand, find_ffmpeg, is_subtitle_path,
        is_video_path, list_folder, parse_seconds, record_progress, stream_arguments,
    },
};

// Settings shared with the page

#[derive(Clone, Debug, PartialEq, Serialize, uniffi::Record)]
#[serde(rename_all = "camelCase")]
pub struct PlayerConfig {
    /// Goes up with every change, so the page knows when to look again.
    pub config_version: i64,
    pub default_folder: String,
    pub default_quality: String,
    pub default_speed: f64,
    pub skip_seconds: i64,
    pub preferred_audio_language: String,
    pub subtitle_behavior: String,
    pub remember_position: bool,
    pub hardware_acceleration: bool,
    pub theme: String,
    pub glass_style: String,
    pub glass_transparency: f64,
    pub glass_blur: f64,
    pub background_dimming: f64,
    pub background_preset: String,
    pub custom_background_path: String,
    pub subtitle_size: String,
    pub subtitle_style: String,
    pub port: i64,
    pub server_mode: String,
    #[serde(rename = "customFFmpegPath")]
    pub custom_ffmpeg_path: String,
}

/// What the page may change.
#[derive(Clone, Debug, Default, PartialEq, Deserialize, uniffi::Record)]
#[serde(rename_all = "camelCase")]
pub struct PlayerPatch {
    #[uniffi(default = None)]
    pub theme: Option<String>,
    #[uniffi(default = None)]
    pub glass_style: Option<String>,
    #[uniffi(default = None)]
    pub glass_transparency: Option<f64>,
    #[uniffi(default = None)]
    pub glass_blur: Option<f64>,
    #[uniffi(default = None)]
    pub background_dimming: Option<f64>,
    #[uniffi(default = None)]
    pub background_preset: Option<String>,
    #[uniffi(default = None)]
    pub custom_background_path: Option<String>,
    #[uniffi(default = None)]
    pub subtitle_size: Option<String>,
    #[uniffi(default = None)]
    pub subtitle_style: Option<String>,
    #[uniffi(default = None)]
    pub default_quality: Option<String>,
    #[uniffi(default = None)]
    pub default_speed: Option<f64>,
    #[uniffi(default = None)]
    pub skip_seconds: Option<i64>,
}

/// The settings after a change from the page. Values that don't exist are left out.
#[uniffi::export]
pub fn apply_player_patch(config: PlayerConfig, patch: PlayerPatch) -> PlayerConfig {
    fn pick<T: PartialEq>(to: &mut T, new: Option<T>, allowed: impl Fn(&T) -> bool) {
        if let Some(new) = new.filter(allowed) {
            *to = new;
        }
    }
    fn among<const N: usize>(names: [&'static str; N]) -> impl Fn(&String) -> bool {
        move |v| names.contains(&v.as_str())
    }
    let level = |v: Option<f64>, most: f64| v.filter(|v| v.is_finite()).map(|v| v.clamp(0.0, most));
    let mut c = config;
    pick(&mut c.theme, patch.theme, among(["system", "dark", "light"]));
    pick(&mut c.glass_style, patch.glass_style, among(["clear", "tinted"]));
    pick(&mut c.glass_transparency, level(patch.glass_transparency, 100.0), |_| true);
    pick(&mut c.glass_blur, level(patch.glass_blur, 60.0), |_| true);
    pick(&mut c.background_dimming, level(patch.background_dimming, 85.0), |_| true);
    let presets = ["desktop", "aurora", "sunset", "midnight", "ember", "graphite", "custom"];
    pick(&mut c.background_preset, patch.background_preset, among(presets));
    pick(&mut c.custom_background_path, patch.custom_background_path, |_| true);
    pick(&mut c.subtitle_size, patch.subtitle_size, among(["small", "medium", "large", "extraLarge"]));
    pick(&mut c.subtitle_style, patch.subtitle_style, among(["pill", "classic", "contrast"]));
    pick(&mut c.default_quality, patch.default_quality, among(["orig", "enhance"]));
    pick(&mut c.default_speed, patch.default_speed, |v| [0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0].contains(v));
    pick(&mut c.skip_seconds, patch.skip_seconds, |v| [5, 10, 15, 30].contains(v));
    c.config_version += 1;
    c
}

// The server

#[derive(Clone, Copy, Debug, Default, PartialEq, uniffi::Record)]
pub struct ServerStats {
    pub is_running: bool,
    pub port: u16,
    pub client_count: u32,
    pub active_streams: u32,
}

/// What only the app can do. Called from the server's own threads.
#[uniffi::export(with_foreign)]
pub trait PlayerHost: Send + Sync {
    fn stats_changed(&self, stats: ServerStats);
    /// The page changed these settings. Answer with `VideoServer.patch_applied` once they are stored.
    fn settings_changed(&self, config: PlayerConfig);
    fn recents_changed(&self, recents: Vec<RecentVideo>);
    /// Lets the user choose a file: "video", "subtitle" or "image".
    fn pick_file(&self, kind: String) -> Option<String>;
    fn wallpaper_path(&self) -> Option<String>;
    /// A JPEG of a picture, at most `side` pixels long.
    fn render_image(&self, path: String, side: u32, quality: f64) -> Option<Vec<u8>>;
    fn log(&self, event: String);
}

#[derive(uniffi::Object)]
pub struct VideoServer {
    host: Arc<dyn PlayerHost>,
    engine: Arc<VideoEngine>,
    /// A random value the page gets as a cookie. Every other request must send it back, so other
    /// web pages and other programs can't use the server.
    token: String,
    state: Mutex<State>,
    /// Held while the app is told of a change, so it hears of them in the order they were made.
    telling: Mutex<()>,
}

struct State {
    running: Option<Running>,
    /// Open tabs, and when each was last heard of.
    clients: HashMap<String, Instant>,
    streams: HashMap<u64, Arc<Stream>>,
    next_stream: u64,
    auto_stop: Option<AutoStop>,
    config: PlayerConfig,
    /// Changes from the page that the app hasn't stored yet. Until it has, what the app sends is
    /// older than what the page asked for.
    pending_patches: u32,
    recents: Vec<RecentVideo>,
    told: ServerStats,
}

struct Running {
    port: u16,
    since: Instant,
    /// Writing to it makes the listening thread look at the state.
    wake: io::PipeWriter,
    /// Ends when the port is free again.
    closed: Receiver<()>,
}

#[derive(Clone, Copy)]
struct AutoStop {
    at: Instant,
    /// Even while a stream is open: the last tab has closed.
    even_streaming: bool,
}

struct Stream {
    ffmpeg: Arc<ProgramRun>,
    socket: TcpStream,
}

impl Stream {
    fn end(&self) {
        self.ffmpeg.kill();
        let _ = self.socket.shutdown(Shutdown::Both);
    }
}

const PAGE: &str = include_str!("video/player.html");
const ICON: &str = include_str!("video/favicon.svg");
const COOKIE: &str = "kitbag_player";
/// Hidden tabs only get to speak about once a minute.
const TAB_SILENCE: Duration = Duration::from_secs(150);
const CHECK_TABS: Duration = Duration::from_secs(25);

#[uniffi::export]
impl VideoServer {
    /// `cache_folder` is for previews and thumbnails.
    #[uniffi::constructor]
    pub fn new(host: Arc<dyn PlayerHost>, cache_folder: String, config: PlayerConfig, recents: Vec<RecentVideo>) -> Arc<Self> {
        let mut token = [0; 24];
        getrandom::fill(&mut token).expect("macOS has random numbers");
        Arc::new(Self {
            host,
            engine: Arc::new(VideoEngine::new(cache_folder.into())),
            token: hex(&token),
            state: Mutex::new(State {
                running: None,
                clients: HashMap::new(),
                streams: HashMap::new(),
                next_stream: 0,
                auto_stop: None,
                config,
                pending_patches: 0,
                recents,
                told: ServerStats::default(),
            }),
            telling: Mutex::default(),
        })
    }

    /// The port it listens on, while it runs.
    pub fn port(&self) -> Option<u16> {
        self.state.lock().unwrap().running.as_ref().map(|r| r.port)
    }

    /// Starts again if it is running. Port 0 takes any free one.
    pub fn start(self: Arc<Self>, port: u16) -> Result<u16, FileError> {
        self.stop();
        let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, port)).map_err(failed)?;
        listener.set_nonblocking(true).map_err(failed)?;
        let port = listener.local_addr().map_err(failed)?.port();
        let (woken, wake) = io::pipe().map_err(failed)?;
        let (open, closed) = mpsc::channel::<()>();
        self.state.lock().unwrap().running = Some(Running { port, since: Instant::now(), wake, closed });
        let server = self.clone();
        thread::spawn(move || {
            server.listen(listener, woken);
            drop(open);
        });
        self.tell_stats();
        Ok(port)
    }

    /// Ends every stream. The port is free when this returns.
    pub fn stop(&self) {
        if let Some(closed) = self.shut_down() {
            let _ = closed.recv_timeout(Duration::from_secs(1));
        }
    }

    /// Stops after this many seconds if no tab is open by then, unless it should always run.
    pub fn stop_when_idle(&self, seconds: f64) {
        self.schedule_stop(Duration::from_secs_f64(seconds), false);
    }

    pub fn set_config(&self, config: PlayerConfig) {
        let mut state = self.state.lock().unwrap();
        if state.pending_patches == 0 {
            state.config = config;
        }
    }

    /// A change from the page is stored; `config` is how the settings are now.
    pub fn patch_applied(&self, config: PlayerConfig) {
        self.state.lock().unwrap().pending_patches -= 1;
        self.set_config(config);
    }

    pub fn set_recents(&self, recents: Vec<RecentVideo>) {
        self.state.lock().unwrap().recents = recents;
    }
}

impl VideoServer {
    fn shut_down(&self) -> Option<Receiver<()>> {
        let (running, streams) = {
            let mut state = self.state.lock().unwrap();
            state.clients.clear();
            state.auto_stop = None;
            (state.running.take()?, std::mem::take(&mut state.streams))
        };
        streams.values().for_each(|s| s.end());
        self.engine.stop_background_work();
        self.tell_stats();
        // Dropping the other end of the pipe wakes the listening thread.
        Some(running.closed)
    }

    fn schedule_stop(&self, wait: Duration, even_streaming: bool) {
        let mut state = self.state.lock().unwrap();
        if state.config.server_mode != "onDemand" {
            return;
        }
        state.auto_stop = Some(AutoStop { at: Instant::now() + wait, even_streaming });
        if let Some(running) = &mut state.running {
            let _ = running.wake.write_all(&[1]);
        }
    }

    fn tell_stats(&self) {
        let _telling = self.telling.lock().unwrap();
        let stats = {
            let mut state = self.state.lock().unwrap();
            let stats = ServerStats {
                is_running: state.running.is_some(),
                port: state.running.as_ref().map_or(0, |r| r.port),
                client_count: state.clients.len() as u32,
                active_streams: state.streams.len() as u32,
            };
            if stats == state.told {
                return;
            }
            state.told = stats;
            stats
        };
        self.host.stats_changed(stats);
    }

    /// Takes connections, and watches the time, until the server stops.
    fn listen(self: Arc<Self>, listener: TcpListener, mut woken: io::PipeReader) {
        let mut next_check = Instant::now() + CHECK_TABS;
        loop {
            let auto_stop = self.state.lock().unwrap().auto_stop.map(|a| a.at);
            let until = auto_stop.map_or(next_check, |a| a.min(next_check));
            let wait = until.saturating_duration_since(Instant::now()).as_millis() as i32 + 1;
            let watch = |fd| libc::pollfd { fd, events: libc::POLLIN, revents: 0 };
            let mut fds = [watch(listener.as_raw_fd()), watch(woken.as_raw_fd())];
            // SAFETY: both descriptors are open, and the array is as long as it says.
            unsafe { libc::poll(fds.as_mut_ptr(), 2, wait) };
            if fds[1].revents != 0 && woken.read(&mut [0; 64]).unwrap_or(0) == 0 {
                return; // stopped
            }
            if fds[0].revents != 0 {
                while let Ok((socket, _)) = listener.accept() {
                    let server = self.clone();
                    thread::spawn(move || server.answer(socket));
                }
            }
            let now = Instant::now();
            let due = {
                let mut state = self.state.lock().unwrap();
                state.auto_stop.take_if(|a| a.at <= now)
            };
            let mut stop = due.is_some_and(|a| self.is_unused(a.even_streaming));
            if now >= next_check {
                next_check = now + CHECK_TABS;
                let young = self.state.lock().unwrap().running.as_ref().is_none_or(|r| r.since.elapsed().as_secs() < 45);
                stop |= self.is_unused(false) && !young;
                self.tell_stats();
            }
            if stop {
                drop(listener);
                self.shut_down();
                return;
            }
        }
    }

    fn is_unused(&self, even_streaming: bool) -> bool {
        let mut state = self.state.lock().unwrap();
        state.clients.retain(|_, heard| heard.elapsed() < TAB_SILENCE);
        state.config.server_mode == "onDemand" && state.clients.is_empty() && (even_streaming || state.streams.is_empty())
    }

    // Requests

    fn answer(self: Arc<Self>, mut socket: TcpStream) {
        let on: libc::c_int = 1;
        // SAFETY: the option takes an int. Writing to a closed connection must be an error, not
        // the end of Kitbag.
        unsafe {
            let size = size_of_val(&on) as libc::socklen_t;
            libc::setsockopt(socket.as_raw_fd(), libc::SOL_SOCKET, libc::SO_NOSIGPIPE, (&raw const on).cast(), size);
        }
        let _ = socket.set_nonblocking(false);
        let _ = socket.set_nodelay(true);
        let _ = socket.set_read_timeout(Some(Duration::from_secs(20)));
        let reply = match Request::read(&mut socket) {
            Ok(request) if request.path == "/stream" && self.is_allowed(&request) => match self.prepare_stream(&request) {
                Ok(job) => return self.stream(socket, job),
                Err(reply) => reply,
            },
            Ok(request) => self.reply(&request),
            Err(Some(reply)) => reply,
            Err(None) => return,
        };
        let _ = socket.write_all(&reply.bytes());
        // Let the browser close first: closing with something unread would cut the answer short.
        let _ = socket.shutdown(Shutdown::Write);
        let _ = socket.set_read_timeout(Some(Duration::from_secs(1)));
        let _ = io::copy(&mut socket.take(1 << 20), &mut io::sink());
    }

    /// Turns away other host names (DNS rebinding), requests that other sites start, and anything
    /// without the token.
    fn is_allowed(&self, r: &Request) -> bool {
        let Some(port) = self.port() else { return false };
        let here = [format!("127.0.0.1:{port}"), format!("localhost:{port}")];
        let header = |name| r.headers.get(name).map(|v: &String| v.to_lowercase());
        if !header("host").is_some_and(|h| here.contains(&h)) {
            return false;
        }
        if header("origin").is_some_and(|o| !here.iter().any(|h| o == format!("http://{h}"))) {
            return false;
        }
        if header("sec-fetch-site").is_some_and(|s| s != "same-origin" && s != "none") {
            return false;
        }
        // The page hands out the token.
        if ["/", "/assets/favicon.svg"].contains(&r.path.as_str()) {
            return true;
        }
        let cookies = r.headers.get("cookie").map_or("", String::as_str);
        cookies.split(';').filter_map(|c| c.split_once('=')).any(|(k, v)| k.trim() == COOKIE && v.trim() == self.token)
    }

    fn reply(self: &Arc<Self>, r: &Request) -> Reply {
        if !self.is_allowed(r) {
            return Reply::error(403, "Forbidden");
        }
        let config = self.state.lock().unwrap().config.clone();
        let custom = &config.custom_ffmpeg_path;
        let arg = |name: &str| r.query.get(name).map(String::as_str).filter(|v| !v.is_empty());
        let file = || expand(arg("file").unwrap_or_default());
        let day = "max-age=86400";
        match r.path.as_str() {
            "/" => {
                let mut page = Reply::new(200, "text/html; charset=utf-8", PAGE).cached("no-cache");
                page.cookie = Some(format!("{COOKIE}={}; Path=/; HttpOnly; SameSite=Strict", self.token));
                page
            }
            "/assets/favicon.svg" => Reply::new(200, "image/svg+xml", ICON).cached("max-age=3600"),
            "/api/config" if r.method == "POST" => match serde_json::from_slice(&r.body) {
                Ok(patch) => Reply::json(&self.take_patch(patch)),
                Err(_) => Reply::error(400, "Invalid config payload"),
            },
            "/api/config" => Reply::json(&config),
            "/api/recents" => Reply::json(&self.state.lock().unwrap().recents),
            "/api/progress" => self.take_progress(&r.body, config.remember_position),
            "/api/ping" => {
                {
                    let mut state = self.state.lock().unwrap();
                    state.clients.insert(arg("id").unwrap_or("?").into(), Instant::now());
                    state.auto_stop = None;
                }
                self.tell_stats();
                Reply::json(&serde_json::json!({"ok": true, "configVersion": config.config_version}))
            }
            "/api/bye" => {
                let last = {
                    let mut state = self.state.lock().unwrap();
                    state.clients.remove(arg("id").unwrap_or("?"));
                    state.clients.is_empty()
                };
                self.tell_stats();
                if last {
                    self.schedule_stop(Duration::from_secs(5), true);
                }
                Reply::empty(204)
            }
            "/api/ls" => match list_folder(arg("dir"), &config.default_folder) {
                Ok(list) => Reply::json(&list),
                Err(e) => Reply::error(404, &e),
            },
            "/api/probe" if !is_video_path(file()) => Reply::error(400, "Not a video file"),
            "/api/probe" => match self.engine.probe(&file(), custom) {
                Ok(probe) => Reply::json(&*probe),
                Err(e) => Reply::error(500, &e),
            },
            "/api/pick" => {
                Reply::json(&serde_json::json!({"path": self.host.pick_file(arg("kind").unwrap_or("video").into())}))
            }
            "/api/wallpaper" => {
                let render = |p: &str, side, quality| self.host.render_image(p.into(), side, quality);
                Reply::jpeg(self.engine.wallpaper(self.host.wallpaper_path(), &render), "no-cache")
            }
            "/api/bgimg" => {
                let render = |p: &str, side, quality| self.host.render_image(p.into(), side, quality);
                Reply::jpeg(self.engine.background(&expand(arg("path").unwrap_or_default()), &render), "max-age=3600")
            }
            "/api/thumb" => Reply::jpeg(self.engine.thumbnail(&file(), custom), day),
            "/api/keyframe" => match parse_seconds(arg("t")) {
                Some(t) => Reply::json(&serde_json::json!({"t": self.engine.keyframe_time(&file(), t, custom)})),
                None => Reply::error(400, "Invalid time"),
            },
            "/api/sprite-info" => match self.engine.sprite_info(&file(), arg("start") == Some("1"), custom) {
                Some(info) => Reply::json(&info),
                None => Reply::error(404, "Can't make previews for this file."),
            },
            "/api/sprite" => match arg("n").and_then(|n| n.parse().ok()).filter(|n| *n < 10_000) {
                Some(n) => Reply::jpeg(self.engine.sprite_sheet(&file(), n), day),
                None => Reply::error(400, "Invalid sheet"),
            },
            "/subs" => {
                let (video, ext) = (arg("file").map(expand), arg("ext").map(expand));
                if video.as_ref().is_some_and(|v| !is_video_path(v.clone())) {
                    return Reply::error(400, "Not a video file");
                }
                if ext.as_ref().is_some_and(|e| !is_subtitle_path(e)) {
                    return Reply::error(400, "Not a subtitle file");
                }
                let track = arg("sid").and_then(|s| s.parse().ok()).unwrap_or(1);
                match self.engine.subtitles(video.as_deref(), track, ext.as_deref(), custom) {
                    Ok(text) => Reply::new(200, "text/vtt; charset=utf-8", text),
                    Err(e) => Reply::error(422, &e),
                }
            }
            _ => Reply::error(404, "Not found"),
        }
    }

    fn take_patch(&self, patch: PlayerPatch) -> PlayerConfig {
        let _telling = self.telling.lock().unwrap();
        let config = {
            let mut state = self.state.lock().unwrap();
            state.config = apply_player_patch(state.config.clone(), patch);
            state.pending_patches += 1;
            state.config.clone()
        };
        self.host.settings_changed(config.clone());
        config
    }

    fn take_progress(&self, body: &[u8], remember: bool) -> Reply {
        #[derive(Deserialize)]
        struct Progress {
            path: String,
            position: f64,
            duration: f64,
        }
        let sane = |p: &Progress| !p.path.is_empty() && [p.position, p.duration].iter().all(|s| (0.0..=MAX_SECONDS).contains(s));
        let Some(p) = serde_json::from_slice(body).ok().filter(sane) else {
            return Reply::error(400, "Invalid progress payload");
        };
        let _telling = self.telling.lock().unwrap();
        let recents = {
            let mut state = self.state.lock().unwrap();
            record_progress(&mut state.recents, &p.path, p.position, p.duration, remember);
            state.recents.clone()
        };
        self.host.recents_changed(recents);
        Reply::json(&serde_json::json!({"ok": true}))
    }

    // Streams

    fn prepare_stream(&self, r: &Request) -> Result<StreamJob, Reply> {
        let config = self.state.lock().unwrap().config.clone();
        let arg = |name: &str| r.query.get(name).map(String::as_str);
        // Only Safari needs byte ranges. Others would ask for later parts of a stream that is made
        // as it plays, which restarts ffmpeg and breaks the picture.
        let browser = r.headers.get("user-agent").map_or("", String::as_str);
        let others = ["Chrome", "Chromium", "CriOS", "Edg", "Firefox"];
        let is_safari = browser.contains("Safari") && !others.iter().any(|o| browser.contains(o));
        let mut skip = None;
        match r.headers.get("range").filter(|_| is_safari).and_then(|v| parse_range(v)) {
            // Safari's first look: the first bytes of an MP4 are always zero.
            Some((0, Some(end))) if end < 4 => return Err(Reply::first_bytes(end)),
            Some((from, _)) if from > 64 << 20 => return Err(Reply::empty(416)),
            Some((from, _)) => skip = Some(from),
            None => {}
        }
        let file = expand(arg("file").unwrap_or_default());
        if !is_video_path(file.clone()) || !Path::new(&file).exists() {
            return Err(Reply::error(400, "Not a video file"));
        }
        let from = parse_seconds(arg("t")).ok_or_else(|| Reply::error(400, "Invalid time"))?;
        let problem = |e: String| Reply::error(500, &e);
        let ffmpeg = find_ffmpeg(&config.custom_ffmpeg_path).0.ok_or_else(|| problem(NO_FFMPEG.into()))?;
        let probe = self.engine.probe(&file, &config.custom_ffmpeg_path).map_err(problem)?;
        let enhance = arg("q") == Some("enhance");
        let request = StreamRequest {
            file: &file,
            audio: arg("aid").and_then(|a| a.parse().ok()).unwrap_or(1),
            from,
            enhance,
            hardware: config.hardware_acceleration,
            plays_hevc: arg("vc") == Some("1"),
        };
        let arguments = stream_arguments(&request, &probe);
        let name = Path::new(&file).file_name().unwrap_or_default().to_string_lossy();
        let quality = if enhance { "enhance" } else { "orig" };
        let range = skip.map_or("-".into(), |s| s.to_string());
        self.host.log(format!("start {name} q={quality} t={} range={range}", from as u64));
        Ok(StreamJob { ffmpeg, arguments, skip })
    }

    fn stream(&self, socket: TcpStream, job: StreamJob) {
        let (Ok(watched), Ok(kept)) = (socket.try_clone(), socket.try_clone()) else { return };
        let stream = Arc::new(Stream { ffmpeg: ProgramRun::new(), socket: kept });
        let id = {
            let mut state = self.state.lock().unwrap();
            if state.running.is_none() {
                return;
            }
            state.auto_stop = None;
            state.next_stream += 1;
            let id = state.next_stream;
            state.streams.insert(id, stream.clone());
            id
        };
        self.tell_stats();
        // The browser says nothing more, so a read that ends means it has gone (another position, a
        // closed tab). Then ffmpeg must stop at once.
        let _ = socket.set_read_timeout(None);
        let watch = stream.clone();
        let watcher = thread::spawn(move || {
            let mut watched = watched;
            while matches!(watched.read(&mut [0; 256]), Ok(1..)) {}
            watch.end();
        });
        let _ = send_stream(&socket, &stream.ffmpeg, &job);
        // Everything sent still arrives; the watcher's read ends.
        let _ = socket.shutdown(Shutdown::Both);
        let _ = watcher.join();
        let idle = {
            let mut state = self.state.lock().unwrap();
            state.streams.remove(&id);
            state.clients.is_empty() && state.streams.is_empty()
        };
        self.tell_stats();
        if idle {
            self.schedule_stop(Duration::from_secs(5), false);
        }
    }
}

struct StreamJob {
    ffmpeg: String,
    arguments: Vec<String>,
    /// For Safari: the bytes before this are left out.
    skip: Option<u64>,
}

/// Nobody knows how long a stream will be; Safari wants a number.
const PRETEND_LENGTH: u64 = 1 << 40;

fn send_stream(mut socket: &TcpStream, ffmpeg: &ProgramRun, job: &StreamJob) -> io::Result<()> {
    let mut command = Command::new(&job.ffmpeg);
    command.args(&job.arguments).stdin(Stdio::null()).stdout(Stdio::piped()).stderr(Stdio::null());
    let mut child = ffmpeg.start(&mut command)?;
    let mut video = child.stdout.take().expect("piped");
    let mut send = || {
        let head = match job.skip {
            Some(from) => format!(
                "HTTP/1.1 206 Partial Content\r\nContent-Type: video/mp4\r\nAccept-Ranges: bytes\r\n\
                 Content-Range: bytes {from}-{}/{PRETEND_LENGTH}\r\nContent-Length: {}\r\n\
                 Cache-Control: no-store\r\nConnection: close\r\n\r\n",
                PRETEND_LENGTH - 1,
                PRETEND_LENGTH - from
            ),
            None => "HTTP/1.1 200 OK\r\nContent-Type: video/mp4\r\nCache-Control: no-store\r\n\
                     Transfer-Encoding: chunked\r\nConnection: close\r\n\r\n"
                .into(),
        };
        socket.write_all(head.as_bytes())?;
        let mut skip = job.skip.unwrap_or(0) as usize;
        let mut buffer = vec![0; 64 * 1024];
        loop {
            let n = match video.read(&mut buffer) {
                Ok(0) => break,
                Ok(n) => n,
                Err(e) if e.kind() == ErrorKind::Interrupted => continue,
                Err(e) => return Err(e),
            };
            if job.skip.is_some() {
                let left_out = skip.min(n);
                skip -= left_out;
                socket.write_all(&buffer[left_out..n])?;
            } else {
                let piece = [format!("{n:x}\r\n").as_bytes(), &buffer[..n], b"\r\n"].concat();
                socket.write_all(&piece)?;
            }
        }
        if job.skip.is_none() { socket.write_all(b"0\r\n\r\n") } else { Ok(()) }
    };
    let sent = send();
    ffmpeg.kill();
    ffmpeg.finish(&mut child)?;
    sent
}

/// "bytes=5-" or "bytes=0-1".
fn parse_range(header: &str) -> Option<(u64, Option<u64>)> {
    let lower = header.to_lowercase();
    let (from, to) = lower.strip_prefix("bytes=")?.split_once('-')?;
    Some((from.trim().parse().ok()?, to.trim().parse().ok()))
}

// HTTP

struct Request {
    method: String,
    path: String,
    query: HashMap<String, String>,
    /// Names in lower case.
    headers: HashMap<String, String>,
    body: Vec<u8>,
}

const MAX_REQUEST: usize = 512 * 1024;

impl Request {
    /// The error is what to answer, if anything.
    fn read(from: &mut impl Read) -> Result<Self, Option<Reply>> {
        let mut data = Vec::new();
        let mut buffer = [0; 8 * 1024];
        let mut more = |data: &mut Vec<u8>| {
            match from.read(&mut buffer) {
                Ok(0) => return Err(None),
                Ok(n) => data.extend(&buffer[..n]),
                Err(e) if e.kind() == ErrorKind::Interrupted => {}
                Err(_) => return Err(None),
            }
            if data.len() > MAX_REQUEST { Err(Some(Reply::error(413, "Request too large"))) } else { Ok(()) }
        };
        let end = loop {
            if let Some(end) = data.windows(4).position(|w| w == b"\r\n\r\n") {
                break end;
            }
            more(&mut data)?;
        };
        let head = String::from_utf8_lossy(&data[..end]).into_owned();
        let mut lines = head.split("\r\n");
        let mut first = lines.next().unwrap_or_default().split(' ').filter(|w| !w.is_empty());
        let (Some(method), Some(target)) = (first.next(), first.next()) else { return Err(None) };
        if !target.starts_with('/') {
            return Err(Some(Reply::error(400, "Invalid URL")));
        }
        let headers: HashMap<_, _> = lines
            .filter_map(|l| l.split_once(':'))
            .map(|(k, v)| (k.trim().to_lowercase(), v.trim().to_string()))
            .collect();
        let length: usize = headers.get("content-length").and_then(|l| l.parse().ok()).unwrap_or(0);
        if length > MAX_REQUEST {
            return Err(Some(Reply::error(413, "Request too large")));
        }
        while data.len() < end + 4 + length {
            more(&mut data)?;
        }
        let decode = |s: &str| percent_decode_str(s).decode_utf8_lossy().into_owned();
        let (path, query) = target.split('#').next().unwrap_or_default().split_once('?').unwrap_or((target, ""));
        let pairs = query.split('&').filter(|p| !p.is_empty()).map(|p| p.split_once('=').unwrap_or((p, "")));
        Ok(Self {
            method: method.into(),
            path: decode(path),
            query: pairs.map(|(k, v)| (decode(k), decode(v))).collect(),
            body: data[end + 4..end + 4 + length].into(),
            headers,
        })
    }
}

#[derive(Debug)]
struct Reply {
    status: u16,
    kind: &'static str,
    cache: &'static str,
    cookie: Option<String>,
    range: Option<String>,
    body: Vec<u8>,
}

impl Reply {
    fn new(status: u16, kind: &'static str, body: impl Into<Vec<u8>>) -> Self {
        Self { status, kind, cache: "no-store", cookie: None, range: None, body: body.into() }
    }

    fn cached(self, cache: &'static str) -> Self {
        Self { cache, ..self }
    }

    fn json(value: &impl Serialize) -> Self {
        match serde_json::to_vec(value) {
            Ok(body) => Self::new(200, "application/json; charset=utf-8", body),
            Err(_) => Self::error(500, "Encoding failed"),
        }
    }

    fn error(status: u16, message: &str) -> Self {
        let body = serde_json::json!({"error": message}).to_string();
        Self::new(status, "application/json; charset=utf-8", body)
    }

    fn empty(status: u16) -> Self {
        Self::new(status, "", "")
    }

    fn jpeg(data: Option<Vec<u8>>, cache: &'static str) -> Self {
        data.map_or_else(|| Self::empty(404), |d| Self::new(200, "image/jpeg", d).cached(cache))
    }

    fn first_bytes(end: u64) -> Self {
        let mut reply = Self::new(206, "video/mp4", vec![0; end as usize + 1]);
        reply.range = Some(format!("bytes 0-{end}/{PRETEND_LENGTH}"));
        reply
    }

    fn bytes(&self) -> Vec<u8> {
        let reason = match self.status {
            200 => "OK",
            204 => "No Content",
            206 => "Partial Content",
            400 => "Bad Request",
            403 => "Forbidden",
            404 => "Not Found",
            413 => "Payload Too Large",
            416 => "Range Not Satisfiable",
            422 => "Unprocessable Entity",
            _ => "Internal Server Error",
        };
        let mut head = format!("HTTP/1.1 {} {reason}\r\n", self.status);
        if !self.kind.is_empty() {
            head += &format!("Content-Type: {}\r\n", self.kind);
        }
        if let Some(cookie) = &self.cookie {
            head += &format!("Set-Cookie: {cookie}\r\n");
        }
        if let Some(range) = &self.range {
            head += &format!("Accept-Ranges: bytes\r\nContent-Range: {range}\r\n");
        }
        head += &format!("Cache-Control: {}\r\nX-Content-Type-Options: nosniff\r\n", self.cache);
        head += &format!("Content-Length: {}\r\nConnection: close\r\n\r\n", self.body.len());
        [head.as_bytes(), &self.body].concat()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[derive(Default)]
    struct Host {
        stats: Mutex<Vec<ServerStats>>,
        changed: Mutex<Vec<PlayerConfig>>,
    }

    impl PlayerHost for Host {
        fn stats_changed(&self, stats: ServerStats) {
            self.stats.lock().unwrap().push(stats);
        }
        fn settings_changed(&self, config: PlayerConfig) {
            self.changed.lock().unwrap().push(config);
        }
        fn recents_changed(&self, _: Vec<RecentVideo>) {}
        fn pick_file(&self, kind: String) -> Option<String> {
            (kind == "image").then(|| "/a b.png".into())
        }
        fn wallpaper_path(&self) -> Option<String> {
            None
        }
        fn render_image(&self, _: String, _: u32, _: f64) -> Option<Vec<u8>> {
            None
        }
        fn log(&self, _: String) {}
    }

    fn config(mode: &str) -> PlayerConfig {
        PlayerConfig {
            config_version: 1,
            default_folder: "/tmp".into(),
            default_quality: "orig".into(),
            default_speed: 1.0,
            skip_seconds: 10,
            preferred_audio_language: "default".into(),
            subtitle_behavior: "auto".into(),
            remember_position: true,
            hardware_acceleration: false,
            theme: "dark".into(),
            glass_style: "clear".into(),
            glass_transparency: 42.0,
            glass_blur: 28.0,
            background_dimming: 42.0,
            background_preset: "aurora".into(),
            custom_background_path: String::new(),
            subtitle_size: "medium".into(),
            subtitle_style: "pill".into(),
            port: 0,
            server_mode: mode.into(),
            custom_ffmpeg_path: String::new(),
        }
    }

    struct Site {
        host: Arc<Host>,
        server: Arc<VideoServer>,
        port: u16,
        _cache: tempfile::TempDir,
    }

    fn site(mode: &str) -> Site {
        let host = Arc::new(Host::default());
        let cache = tempfile::tempdir().unwrap();
        let folder = cache.path().to_string_lossy().into();
        let server = VideoServer::new(host.clone(), folder, config(mode), vec![]);
        let port = server.clone().start(0).unwrap();
        Site { host, server, port, _cache: cache }
    }

    impl Site {
        fn send(&self, text: &str) -> Vec<u8> {
            let mut s = TcpStream::connect((Ipv4Addr::LOCALHOST, self.port)).unwrap();
            s.write_all(text.as_bytes()).unwrap();
            let mut all = Vec::new();
            s.read_to_end(&mut all).unwrap();
            all
        }

        fn ask(&self, first: &str, extra: &str, body: &str) -> (u16, String) {
            let n = body.len();
            let (port, token) = (self.port, &self.server.token);
            let all = self.send(&format!(
                "{first} HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nCookie: a=b; {COOKIE}={token}\r\n\
                 Content-Length: {n}\r\n{extra}\r\n{body}"
            ));
            let text = String::from_utf8_lossy(&all).into_owned();
            let body = text.split_once("\r\n\r\n").map_or("", |t| t.1).to_string();
            (text[9..12].parse().unwrap(), body)
        }
    }

    #[test]
    fn only_answers_its_own_page() {
        let s = site("alwaysOn");
        let (port, token) = (s.port, s.server.token.clone());
        let status = |text: String| String::from_utf8_lossy(&s.send(&text))[9..12].to_string();
        let host = format!("Host: 127.0.0.1:{port}\r\n");
        let cookie = format!("Cookie: {COOKIE}={token}\r\n");
        let get = |path: &str, headers: String| status(format!("GET {path} HTTP/1.1\r\n{headers}\r\n"));
        assert_eq!(get("/", host.clone()), "200");
        assert_eq!(get("/api/config", host.clone()), "403");
        assert_eq!(get("/stream?file=/etc/hosts", host.clone()), "403");
        assert_eq!(get("/api/config", format!("{host}Cookie: {COOKIE}=x\r\n")), "403");
        assert_eq!(get("/api/config", format!("{host}{cookie}")), "200");
        assert_eq!(get("/api/config", format!("Host: evil.example\r\n{cookie}")), "403");
        assert_eq!(get("/", "Host: evil.example\r\n".into()), "403");
        assert_eq!(get("/api/config", format!("{host}{cookie}Origin: http://evil.example\r\n")), "403");
        assert_eq!(get("/api/config", format!("{host}{cookie}Sec-Fetch-Site: cross-site\r\n")), "403");
        assert_eq!(status(format!("GET http://x/ HTTP/1.1\r\n{host}\r\n")), "400");
        assert_eq!(status(format!("POST /api/config HTTP/1.1\r\n{host}Content-Length: 99999999\r\n\r\n")), "413");
        let page = String::from_utf8(s.send(&format!("GET / HTTP/1.1\r\n{host}\r\n"))).unwrap();
        assert!(page.contains(&format!("Set-Cookie: {COOKIE}={token}; Path=/; HttpOnly; SameSite=Strict")));
        assert!(page.ends_with("</html>"));
        s.server.stop();
    }

    #[test]
    fn keeps_settings_recents_and_tabs() {
        let s = site("alwaysOn");
        let (code, body) = s.ask("POST /api/config", "", r#"{"theme":"light","glassBlur":900,"glassStyle":"x","skipSeconds":7}"#);
        assert!(code == 200 && body.contains(r#""theme":"light""#) && body.contains(r#""glassBlur":60.0"#));
        assert!(body.contains(r#""glassStyle":"clear""#) && body.contains(r#""skipSeconds":10"#));
        assert!(body.contains(r#""configVersion":2"#) && body.contains(r#""customFFmpegPath":"""#));
        // Older settings from the app don't undo it, until the app has stored it.
        s.server.set_config(config("alwaysOn"));
        assert!(s.ask("GET /api/config", "", "").1.contains(r#""theme":"light""#));
        s.server.patch_applied(s.host.changed.lock().unwrap()[0].clone());
        s.server.set_config(config("alwaysOn"));
        assert!(s.ask("GET /api/config", "", "").1.contains(r#""theme":"dark""#));
        assert_eq!(s.ask("POST /api/config", "", "[").0, 400);

        assert_eq!(s.ask("POST /api/progress", "", r#"{"path":"/tmp/a.mp4","position":95,"duration":300}"#).0, 200);
        assert_eq!(s.ask("POST /api/progress", "", r#"{"path":"/tmp/a.mp4","position":-5,"duration":300}"#).0, 400);
        assert!(s.ask("GET /api/recents", "", "").1.contains(r#""position":95.0"#));

        assert!(s.ask("GET /api/ping?id=1", "", "").1.contains(r#""configVersion":1"#));
        assert_eq!(s.host.stats.lock().unwrap().last().unwrap().client_count, 1);
        assert_eq!(s.ask("GET /api/bye?id=1", "", "").0, 204);
        assert_eq!(s.host.stats.lock().unwrap().last().unwrap().client_count, 0);
        assert_eq!(s.ask("GET /api/pick?kind=image", "", "").1, r#"{"path":"/a b.png"}"#);
        assert_eq!(s.ask("GET /nope", "", "").0, 404);
        s.server.stop();
        assert_eq!(s.host.stats.lock().unwrap().last(), Some(&ServerStats::default()));
    }

    #[test]
    fn the_port_is_free_again_after_stopping() {
        let s = site("alwaysOn");
        for _ in 0..20 {
            assert_eq!(s.server.clone().start(s.port).unwrap(), s.port);
        }
        let other = site("alwaysOn");
        assert!(other.server.clone().start(s.port).is_err()); // taken
        s.server.stop();
        assert_eq!(s.server.port(), None);
    }

    #[test]
    fn stops_when_no_tab_is_left() {
        let s = site("onDemand");
        s.ask("GET /api/ping?id=1", "", "");
        s.server.stop_when_idle(0.1);
        thread::sleep(Duration::from_millis(300));
        assert!(s.server.port().is_some());
        s.server.state.lock().unwrap().clients.clear();
        s.server.stop_when_idle(0.1);
        thread::sleep(Duration::from_millis(400));
        assert_eq!(s.server.port(), None);
        let always = site("alwaysOn");
        always.server.stop_when_idle(0.0);
        thread::sleep(Duration::from_millis(200));
        assert!(always.server.port().is_some());
        always.server.stop();
    }

    #[test]
    fn safari_looks_at_the_first_bytes() {
        let s = site("alwaysOn");
        let ua = "User-Agent: Version/18 Safari/605\r\n";
        let (code, body) = s.ask("GET /stream?file=/x.mp4", &format!("{ua}Range: bytes=0-1\r\n"), "");
        assert_eq!((code, body.as_bytes()), (206, &[0, 0][..]));
        assert_eq!(s.ask("GET /stream?file=/x.mp4", &format!("{ua}Range: bytes=99999999-\r\n"), "").0, 416);
        assert_eq!(s.ask("GET /stream?file=/etc/hosts", "", "").0, 400);
        assert_eq!(parse_range("bytes=5-"), Some((5, None)));
        assert_eq!(parse_range("items=5-"), None);
        s.server.stop();
    }

    /// With the real FFmpeg, where it is installed.
    #[test]
    fn streams_stop_with_the_browser_and_the_server() {
        let Some(ffmpeg) = find_ffmpeg("").0 else { return };
        let dir = tempfile::tempdir().unwrap();
        let file = dir.path().join("long + clip.mkv");
        let source = "testsrc2=size=1280x720:rate=30:duration=120";
        let made = Command::new(ffmpeg)
            .args(["-v", "error", "-f", "lavfi", "-i", source, "-c:v", "libx264", "-preset", "ultrafast"])
            .arg(&file)
            .stdin(Stdio::null())
            .status();
        assert!(made.unwrap().success());
        let s = site("alwaysOn");
        let path = file.to_string_lossy().replace(' ', "%20");
        let streams = || s.server.state.lock().unwrap().streams.len();
        let open = |from: u32| {
            let mut c = TcpStream::connect((Ipv4Addr::LOCALHOST, s.port)).unwrap();
            let (port, token) = (s.port, &s.server.token);
            let ask = format!("GET /stream?file={path}&t={from} HTTP/1.1\r\nHost: localhost:{port}\r\nCookie: {COOKIE}={token}\r\n\r\n");
            c.write_all(ask.as_bytes()).unwrap();
            let mut start = [0; 4000];
            c.read_exact(&mut start).unwrap();
            assert!(String::from_utf8_lossy(&start).starts_with("HTTP/1.1 200") && start.windows(4).any(|w| w == b"ftyp"));
            c
        };
        let gone = |n: usize| (0..40).any(|_| streams() == n || { thread::sleep(Duration::from_millis(50)); false });
        let browser = open(1); // re-encoded, so ffmpeg is busy for a while
        assert_eq!(streams(), 1);
        drop(browser);
        assert!(gone(0));
        let mut paused = open(1);
        thread::sleep(Duration::from_millis(300)); // full buffers: the server waits to write
        s.server.stop();
        assert!(gone(0));
        let _ = paused.read_to_end(&mut Vec::new()); // ends
    }
}
