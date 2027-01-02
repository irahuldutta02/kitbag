//! Talking to web servers.

use std::{
    fs,
    io::{self, Read, Write},
    path::Path,
    sync::{
        Arc,
        atomic::{AtomicBool, AtomicU64, Ordering::Relaxed},
        mpsc::{self, RecvTimeoutError},
    },
    thread,
    time::{Duration, Instant},
};

use sha2::{Digest, Sha256};
use ureq::{
    Agent, Body, Proxy, SendBody,
    http::{Request, Response, Uri},
    tls::{RootCerts, TlsConfig},
};

use crate::{clipboard::hex, files::failed, png_palette::FileError, shell};

/// Lets another thread call off work that is under way.
#[derive(Default, uniffi::Object)]
pub struct CancelFlag(AtomicBool);

#[uniffi::export]
impl CancelFlag {
    #[uniffi::constructor]
    pub fn new() -> Arc<Self> {
        Arc::default()
    }

    pub fn cancel(&self) {
        self.0.store(true, Relaxed);
    }

    pub fn is_cancelled(&self) -> bool {
        self.0.load(Relaxed)
    }
}

/// Hears a number change while work is under way.
#[uniffi::export(with_foreign)]
pub trait ProgressListener: Send + Sync {
    fn progress(&self, value: f64);
}

#[derive(Debug, PartialEq)]
pub enum HttpError {
    Cancelled,
    /// A redirect or address leads to this host, which the caller doesn't trust.
    Untrusted(String),
    Failed(String),
}

impl From<ureq::Error> for HttpError {
    fn from(e: ureq::Error) -> Self {
        Self::Failed(match e {
            ureq::Error::Timeout(_) => "The server took too long to answer.".into(),
            ureq::Error::HostNotFound => "The server couldn't be found. Are you online?".into(),
            e => e.to_string(),
        })
    }
}

impl From<HttpError> for FileError {
    fn from(e: HttpError) -> Self {
        failed(match e {
            HttpError::Cancelled => "Cancelled.".into(),
            HttpError::Untrusted(host) => format!("The download points to a place Kitbag doesn't trust ({host})."),
            HttpError::Failed(m) => m,
        })
    }
}

#[derive(Clone)]
pub struct Call {
    pub url: String,
    pub headers: Vec<(&'static str, String)>,
    /// Sent with POST; without one it is a GET.
    pub body: Option<Vec<u8>>,
    /// The longest silence, and the longest wait for the answer to begin.
    pub patience: Duration,
    /// Which addresses may be contacted, redirects included.
    pub trusted: Option<fn(&str) -> bool>,
}

impl Call {
    pub fn get(url: impl Into<String>) -> Self {
        Self { url: url.into(), headers: vec![], body: None, patience: Duration::from_secs(60), trusted: None }
    }

    pub fn post_json(url: impl Into<String>, body: &serde_json::Value) -> Self {
        let headers = vec![("Content-Type", "application/json".into())];
        Self { headers, body: Some(body.to_string().into_bytes()), ..Self::get(url) }
    }

    pub fn patience(mut self, seconds: f64) -> Self {
        self.patience = Duration::from_secs_f64(seconds);
        self
    }

    fn send(&self, agent: &Agent) -> Result<Response<Body>, HttpError> {
        let mut url = self.url.clone();
        for _ in 0..10 {
            if self.trusted.is_some_and(|ok| !ok(&url)) {
                return Err(HttpError::Untrusted(host(&url)));
            }
            let mut request = Request::builder().uri(&url);
            for (name, value) in &self.headers {
                request = request.header(*name, value);
            }
            let bad = |e: ureq::http::Error| HttpError::Failed(e.to_string());
            let answer = match &self.body {
                None => agent.run(request.body(()).map_err(bad)?),
                Some(b) => agent.run(request.method("POST").body(&b[..]).map_err(bad)?),
            }?;
            let next = answer.headers().get("location").and_then(|l| l.to_str().ok());
            match next {
                Some(next) if answer.status().is_redirection() && self.body.is_none() => url = follow(&url, next)?,
                _ => return Ok(answer),
            }
        }
        Err(HttpError::Failed("The server keeps redirecting.".into()))
    }
}

fn host(url: &str) -> String {
    url.parse::<Uri>().ok().and_then(|u| u.host().map(str::to_string)).unwrap_or_else(|| "unknown".into())
}

/// Where a redirect from `url` leads.
fn follow(url: &str, location: &str) -> Result<String, HttpError> {
    let lost = || HttpError::Failed("The server redirects to an address that can't be read.".into());
    let from: Uri = url.parse().map_err(|_| lost())?;
    let (scheme, place) = (from.scheme_str().ok_or_else(lost)?, from.authority().ok_or_else(lost)?);
    let to = if location.starts_with("//") {
        format!("{scheme}:{location}")
    } else if location.starts_with('/') {
        format!("{scheme}://{place}{location}")
    } else {
        location.to_string()
    };
    let parsed: Uri = to.parse().map_err(|_| lost())?;
    match parsed.scheme_str() {
        Some("https") => Ok(to),
        Some("http") if scheme == "http" => Ok(to), // never from https down to http
        _ => Err(lost()),
    }
}

/// Uses macOS's list of trusted certificates and its proxy, like every other app.
pub fn agent(url: &str, patience: Duration) -> Agent {
    // Deprecated only for lacking post-quantum key exchange; the alternative is several times larger.
    #[allow(deprecated)]
    let crypto = rustls::crypto::ring::default_provider();
    let tls = TlsConfig::builder()
        .unversioned_rustls_crypto_provider(Arc::new(crypto))
        .root_certs(RootCerts::PlatformVerifier)
        .build();
    let local = ["127.0.0.1", "localhost"].contains(&host(url).as_str());
    Agent::config_builder()
        .tls_config(tls)
        .proxy(if local { None } else { system_proxy() })
        .user_agent("Kitbag") // nothing about you
        .http_status_as_error(false)
        .max_redirects(0)
        .max_redirects_will_error(false)
        .timeout_connect(Some(patience.min(Duration::from_secs(30))))
        .timeout_recv_response(Some(patience))
        .timeout_per_read(Some(patience))
        .timeout_per_write(Some(patience))
        .build()
        .new_agent()
}

fn system_proxy() -> Option<Proxy> {
    let settings = shell::run("/usr/sbin/scutil", &["--proxy"], &Default::default(), 3.0)?;
    Proxy::new(&read_proxy(&settings.output)?).ok()
}

/// The proxy for https in what `scutil --proxy` prints.
fn read_proxy(settings: &str) -> Option<String> {
    let value = |key: &str| {
        settings.lines().find_map(|l| l.trim().strip_prefix(key)?.trim().strip_prefix(": ").map(str::to_string))
    };
    if value("HTTPSEnable")? != "1" {
        return None;
    }
    Some(format!("http://{}:{}", value("HTTPSProxy")?, value("HTTPSPort").unwrap_or_else(|| "8080".into())))
}

enum Piece {
    Head(u16, Option<u64>),
    Data(Vec<u8>),
}

/// How a transfer that wasn't an error came to its end.
#[derive(Debug, PartialEq)]
pub enum Ending {
    Complete,
    /// `until` came first.
    TimeUp,
}

/// Makes a call and passes on the answer as it arrives: first the status and length, then the data.
/// An error from either ends it. The connection has a thread of its own, so cancelling takes effect
/// at once even if the server says nothing.
pub fn fetch<E: From<HttpError>>(
    call: Call,
    cancel: &CancelFlag,
    until: Option<Instant>,
    mut head: impl FnMut(u16, Option<u64>) -> Result<(), E>,
    mut data: impl FnMut(&[u8]) -> Result<(), E>,
) -> Result<Ending, E> {
    let (out, pieces) = mpsc::sync_channel::<Result<Piece, HttpError>>(8);
    thread::spawn(move || {
        let transfer = || -> Result<(), HttpError> {
            let answer = call.send(&agent(&call.url, call.patience))?;
            let length = answer.body().content_length();
            // Sending fails once nobody is listening any more.
            if out.send(Ok(Piece::Head(answer.status().as_u16(), length))).is_err() {
                return Ok(());
            }
            let mut body = answer.into_body().into_with_config().limit(u64::MAX).reader();
            let mut buffer = vec![0; 64 * 1024];
            loop {
                match body.read(&mut buffer) {
                    Ok(0) => return Ok(()),
                    Ok(n) if out.send(Ok(Piece::Data(buffer[..n].to_vec()))).is_err() => return Ok(()),
                    Ok(_) => {}
                    Err(e) if e.kind() == io::ErrorKind::Interrupted => {}
                    Err(e) => return Err(HttpError::Failed(format!("The connection was lost. {e}"))),
                }
            }
        };
        if let Err(e) = transfer() {
            let _ = out.send(Err(e));
        }
    });
    loop {
        if cancel.is_cancelled() {
            return Err(HttpError::Cancelled.into());
        }
        if until.is_some_and(|t| Instant::now() >= t) {
            return Ok(Ending::TimeUp);
        }
        match pieces.recv_timeout(Duration::from_millis(50)) {
            Ok(Ok(Piece::Head(status, length))) => head(status, length)?,
            Ok(Ok(Piece::Data(d))) => data(&d)?,
            Ok(Err(e)) => return Err(e.into()),
            Err(RecvTimeoutError::Timeout) => {}
            Err(RecvTimeoutError::Disconnected) => return Ok(Ending::Complete),
        }
    }
}

/// A short answer as a whole: its status and up to `limit` bytes.
pub fn read(call: Call, cancel: &CancelFlag, limit: usize) -> Result<(u16, Vec<u8>), HttpError> {
    let (mut status, mut all) = (0, Vec::new());
    fetch(call, cancel, None, |s, _| { status = s; Ok(()) }, |d| {
        all.extend(d);
        if all.len() > limit { Err(HttpError::Failed("The answer is far larger than expected.".into())) } else { Ok(()) }
    })?;
    Ok((status, all))
}

/// Downloads a file. It only appears at `to` once it is complete.
pub fn download(
    call: Call,
    to: &Path,
    limit: u64,
    cancel: &CancelFlag,
    progress: Option<&dyn ProgressListener>,
) -> Result<(), HttpError> {
    let partial = to.with_added_extension("part");
    let disk = |e: io::Error| HttpError::Failed(e.to_string());
    let result = (|| {
        let mut file = fs::File::create(&partial).map_err(disk)?;
        let (mut total, mut done, mut told) = (None, 0u64, 0.0);
        let too_large = || HttpError::Failed("The download is far larger than expected.".into());
        // Both closures need the total.
        let total_cell = std::cell::Cell::new(None);
        fetch(
            call,
            cancel,
            None,
            |status, length| match status {
                200 => { total_cell.set(length); Ok(()) }
                s => Err(HttpError::Failed(format!("The server answered {s}."))),
            },
            |data| {
                total = total.or(total_cell.get());
                done += data.len() as u64;
                if done > limit {
                    return Err(too_large());
                }
                if let (Some(listener), Some(total)) = (progress, total.filter(|t| *t > 0)) {
                    let share = (done as f64 / total as f64).min(1.0);
                    if share - told >= 0.002 || share == 1.0 {
                        told = share;
                        listener.progress(share);
                    }
                }
                file.write_all(data).map_err(disk)
            },
        )?;
        if total.is_some_and(|t| t != done) {
            return Err(HttpError::Failed("The connection was lost before the download was complete.".into()));
        }
        fs::rename(&partial, to).map_err(disk)
    })();
    result.inspect_err(|_| drop(fs::remove_file(&partial)))
}

/// Counts what is sent, and can be told to stop.
struct Zeros {
    left: u64,
    sent: Arc<AtomicU64>,
    stop: Arc<AtomicBool>,
}

impl Read for Zeros {
    fn read(&mut self, buffer: &mut [u8]) -> io::Result<usize> {
        if self.stop.load(Relaxed) {
            return Err(io::Error::other("stopped"));
        }
        let n = self.left.min(buffer.len() as u64);
        buffer[..n as usize].fill(0);
        self.left -= n;
        self.sent.fetch_add(n, Relaxed);
        Ok(n as usize)
    }
}

/// Sends `size` zeros, calling `sent` with the number so far about ten times a second.
pub fn upload_zeros(
    url: &str,
    size: u64,
    cancel: &CancelFlag,
    until: Instant,
    mut sent: impl FnMut(u64),
) -> Result<Ending, HttpError> {
    let (count, stop) = (Arc::new(AtomicU64::new(0)), Arc::new(AtomicBool::new(false)));
    let zeros = Zeros { left: size, sent: count.clone(), stop: stop.clone() };
    let (out, ended) = mpsc::channel();
    let url = url.to_string();
    thread::spawn(move || {
        let request = Request::post(&url).header("Content-Length", size).body(SendBody::from_owned_reader(zeros));
        let answer = match request {
            Ok(r) => agent(&url, Duration::from_secs(20)).run(r).map_err(HttpError::from),
            Err(e) => Err(HttpError::Failed(e.to_string())),
        };
        let _ = out.send(answer.and_then(|a| match a.status() {
            s if s.is_success() => Ok(()),
            s => Err(HttpError::Failed(format!("The server answered {}.", s.as_u16()))),
        }));
    });
    let ending = loop {
        if cancel.is_cancelled() {
            break Err(HttpError::Cancelled);
        }
        let left = until.saturating_duration_since(Instant::now());
        if left.is_zero() {
            break Ok(Ending::TimeUp);
        }
        match ended.recv_timeout(left.min(Duration::from_millis(100))) {
            Ok(r) => break r.map(|()| Ending::Complete),
            Err(RecvTimeoutError::Timeout) => sent(count.load(Relaxed)),
            Err(RecvTimeoutError::Disconnected) => break Err(HttpError::Failed("The connection was lost.".into())),
        }
    };
    stop.store(true, Relaxed);
    sent(count.load(Relaxed));
    ending
}

/// The SHA-256 of a file, read in pieces so a large one never sits in memory.
pub fn sha256_of(path: &Path) -> io::Result<String> {
    let mut hasher = Sha256::new();
    let mut file = fs::File::open(path)?;
    let mut buffer = vec![0; 1 << 20];
    loop {
        match file.read(&mut buffer)? {
            0 => return Ok(hex(&hasher.finalize())),
            n => hasher.update(&buffer[..n]),
        }
    }
}

#[cfg(test)]
pub mod tests {
    use super::*;
    use std::{
        io::{BufRead, BufReader},
        net::{TcpListener, TcpStream},
        sync::Mutex,
    };

    /// A small web server that answers each request with `answer(request line and headers, body)`.
    pub fn serve(answer: impl Fn(&str, &[u8], &mut TcpStream) + Send + Sync + 'static) -> String {
        let server = TcpListener::bind("127.0.0.1:0").unwrap();
        let address = format!("http://{}", server.local_addr().unwrap());
        let answer = Arc::new(answer);
        thread::spawn(move || {
            for stream in server.incoming().flatten() {
                let answer = answer.clone();
                thread::spawn(move || {
                    let mut reader = BufReader::new(stream.try_clone().unwrap());
                    let mut stream = stream;
                    loop {
                        let mut head = String::new();
                        while !head.ends_with("\r\n\r\n") {
                            if reader.read_line(&mut head).unwrap_or(0) == 0 {
                                return;
                            }
                        }
                        let length = head.to_lowercase().lines().find_map(|l| l.strip_prefix("content-length: ")?.parse().ok());
                        let mut body = vec![0; length.unwrap_or(0)];
                        if reader.read_exact(&mut body).is_err() {
                            return;
                        }
                        answer(&head, &body, &mut stream);
                    }
                });
            }
        });
        address
    }

    pub fn reply(stream: &mut TcpStream, status: &str, headers: &str, body: &[u8]) {
        let _ = write!(stream, "HTTP/1.1 {status}\r\nContent-Length: {}\r\n{headers}\r\n", body.len());
        let _ = stream.write_all(body);
    }

    #[derive(Default)]
    pub struct Heard(pub Mutex<Vec<f64>>);
    impl ProgressListener for Heard {
        fn progress(&self, value: f64) {
            self.0.lock().unwrap().push(value);
        }
    }

    #[test]
    fn downloads_through_redirects() {
        let url = serve(|head, _, s| match head.split(' ').nth(1).unwrap() {
            "/start" => reply(s, "302 Found", "Location: /file\r\n", b""),
            "/file" => reply(s, "200 OK", "", &vec![7; 300_000]),
            "/short" => {
                let _ = s.write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 100\r\n\r\nabc");
                let _ = s.shutdown(std::net::Shutdown::Both);
            }
            _ => reply(s, "404 Not Found", "", b"no"),
        });
        let dir = tempfile::tempdir().unwrap();
        let to = dir.path().join("file.bin");
        let heard = Heard::default();
        let get = |path: &str, limit, to: &Path| {
            download(Call::get(format!("{url}{path}")), to, limit, &CancelFlag::default(), Some(&heard))
        };
        get("/start", 1 << 20, &to).unwrap();
        assert_eq!(fs::read(&to).unwrap(), vec![7; 300_000]);
        assert_eq!(heard.0.lock().unwrap().last(), Some(&1.0));
        assert_eq!(sha256_of(&to).unwrap().len(), 64);
        let other = dir.path().join("other");
        assert!(get("/start", 1000, &other).is_err()); // too large
        assert!(get("/short", 1000, &other).is_err());
        assert_eq!(get("/missing", 1000, &other), Err(HttpError::Failed("The server answered 404.".into())));
        assert_eq!(fs::read_dir(dir.path()).unwrap().count(), 1); // nothing half-finished stays
    }

    #[test]
    fn only_goes_where_it_may() {
        let url = serve(|_, _, s| reply(s, "302 Found", "Location: http://127.0.0.2:1/elsewhere\r\n", b""));
        let call = Call { trusted: Some(|u| u.contains("127.0.0.1")), ..Call::get(url) };
        assert_eq!(read(call, &CancelFlag::default(), 100), Err(HttpError::Untrusted("127.0.0.2".into())));
        assert_eq!(follow("https://a.b/c?d", "/e").unwrap(), "https://a.b/e");
        assert_eq!(follow("https://a.b/c", "//x.y/e").unwrap(), "https://x.y/e");
        assert!(follow("https://a.b/c", "http://a.b/e").is_err() && follow("https://a.b/c", "file:///etc").is_err());
    }

    #[test]
    fn cancelling_does_not_wait_for_the_server() {
        let url = serve(|_, _, _| thread::sleep(Duration::from_secs(10)));
        let cancel = CancelFlag::new();
        let other = cancel.clone();
        thread::spawn(move || { thread::sleep(Duration::from_millis(100)); other.cancel() });
        let start = Instant::now();
        assert_eq!(read(Call::get(url.clone()), &cancel, 10), Err(HttpError::Cancelled));
        assert!(start.elapsed() < Duration::from_secs(1));
        assert!(matches!(read(Call::get(url).patience(0.2), &CancelFlag::default(), 10), Err(HttpError::Failed(_))));
    }

    #[test]
    fn reads_the_proxy_setting() {
        let on = "<dictionary> {\n  HTTPSEnable : 1\n  HTTPSPort : 3128\n  HTTPSProxy : proxy.test\n}";
        assert_eq!(read_proxy(on), Some("http://proxy.test:3128".into()));
        assert_eq!(read_proxy(&on.replace("Enable : 1", "Enable : 0")), None);
        assert_eq!(read_proxy("<dictionary> {\n  FTPPassive : 1\n}"), None);
    }
}
