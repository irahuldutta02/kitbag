//! How fast the internet connection is. Nothing is contacted unless asked.

use std::{
    cell::Cell,
    io::Read,
    sync::{Arc, mpsc},
    thread,
    time::{Duration, Instant},
};

use crate::http::{Call, CancelFlag, Ending, HttpError, ProgressListener, agent, fetch, upload_zeros};

/// Cloudflare's public speed test; no account or personal data is sent.
const SERVER: &str = "https://speed.cloudflare.com";
const SECONDS: f64 = 6.0;

#[derive(uniffi::Object)]
pub struct SpeedTest {
    server: String,
    seconds: f64,
    cancel: Arc<CancelFlag>,
}

/// Each step returns nothing when it failed or was stopped. Speeds are in megabits per second.
#[uniffi::export]
impl SpeedTest {
    #[uniffi::constructor]
    pub fn new() -> Arc<Self> {
        Arc::new(Self { server: SERVER.into(), seconds: SECONDS, cancel: CancelFlag::new() })
    }

    pub fn stop(&self) {
        self.cancel.cancel();
    }

    /// The addresses it contacts: for the response time, the download and the upload.
    pub fn addresses(&self) -> Vec<String> {
        vec![self.down(0), self.down(50_000_000), self.up()]
    }

    /// Milliseconds: the middle of three small requests, after one that sets up the connection.
    pub fn ping(&self) -> Option<f64> {
        let (url, (out, times)) = (self.down(0), mpsc::channel());
        thread::spawn(move || {
            let agent = agent(&url, Duration::from_secs(15));
            for _ in 0..4 {
                let start = Instant::now();
                let answer = agent.get(&url).call().ok().filter(|a| a.status().is_success());
                // Read to the end, so the connection is used again.
                let read = answer.and_then(|mut a| a.body_mut().as_reader().read_to_end(&mut vec![]).ok());
                if read.is_none() || out.send(start.elapsed().as_secs_f64() * 1000.0).is_err() {
                    return;
                }
            }
        });
        let mut all = Vec::new();
        while all.len() < 4 {
            match times.recv_timeout(Duration::from_millis(50)) {
                _ if self.cancel.is_cancelled() => return None,
                Ok(t) => all.push(t),
                Err(mpsc::RecvTimeoutError::Timeout) => {}
                Err(mpsc::RecvTimeoutError::Disconnected) => return None,
            }
        }
        all.remove(0);
        all.sort_by(f64::total_cmp);
        Some(all[1])
    }

    pub fn download(&self, listener: Arc<dyn ProgressListener>) -> Option<f64> {
        // Timed from the first data, so setting up the connection doesn't count.
        let first: Cell<Option<(Instant, u64)>> = Cell::new(None);
        let (mut bytes, mut told) = (0u64, Instant::now());
        let speed = |bytes: u64| first.get().map_or(0.0, |(t, n)| mbps(bytes - n, t.elapsed()));
        let until = Instant::now() + Duration::from_secs_f64(self.seconds);
        let good = |status: u16, _| {
            // A "too many requests" page, a hotel's sign-in page or an error is not a measurement.
            if (200..300).contains(&status) { Ok(()) } else { Err(HttpError::Failed(status.to_string())) }
        };
        fetch(Call::get(self.down(50_000_000)).patience(20.0), &self.cancel, Some(until), good, |data| {
            bytes += data.len() as u64;
            if first.get().is_none() {
                first.set(Some((Instant::now(), bytes)));
            } else if told.elapsed() > Duration::from_millis(100) {
                told = Instant::now();
                listener.progress(speed(bytes));
            }
            Ok(())
        })
        .ok()?;
        Some(speed(bytes)).filter(|s| *s > 0.0)
    }

    pub fn upload(&self, listener: Arc<dyn ProgressListener>) -> Option<f64> {
        let start = Instant::now();
        let until = start + Duration::from_secs_f64(self.seconds);
        let mut speed = 0.0;
        let ending = upload_zeros(&self.up(), 25_000_000, &self.cancel, until, |bytes| {
            speed = mbps(bytes, start.elapsed());
            listener.progress(speed);
        });
        matches!(ending, Ok(Ending::Complete | Ending::TimeUp)).then_some(speed).filter(|s| *s > 0.0)
    }
}

impl SpeedTest {
    fn down(&self, bytes: u32) -> String {
        format!("{}/__down?bytes={bytes}", self.server)
    }

    fn up(&self) -> String {
        format!("{}/__up", self.server)
    }
}

fn mbps(bytes: u64, time: Duration) -> f64 {
    let seconds = time.as_secs_f64();
    if seconds > 0.0 { bytes as f64 * 8.0 / seconds / 1e6 } else { 0.0 }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::http::tests::{Heard, reply, serve};
    use std::io::Write;

    fn test(server: String, seconds: f64) -> SpeedTest {
        SpeedTest { server, seconds, cancel: CancelFlag::new() }
    }

    #[test]
    fn measures() {
        let t = test(
            serve(|head, _, s| {
                if head.contains("bytes=50000000") {
                    // 100 kB every 20 ms: 40 Mbps, for longer than the test lasts.
                    let _ = s.write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 50000000\r\n\r\n");
                    while s.write_all(&[0; 100_000]).is_ok() {
                        thread::sleep(Duration::from_millis(20));
                    }
                } else {
                    reply(s, "200 OK", "", b"");
                }
            }),
            0.8,
        );
        assert!(t.ping().unwrap() < 200.0);
        let heard = Arc::new(Heard::default());
        let down = t.download(heard.clone()).unwrap();
        assert!((5.0..60.0).contains(&down), "{down}");
        assert!(heard.0.lock().unwrap().len() > 2);
        assert!(t.upload(heard).unwrap() > 10.0);
    }

    #[test]
    fn errors_and_stopping_give_nothing() {
        let heard = Arc::new(Heard::default());
        let busy = test(serve(|_, _, s| reply(s, "429 Too Many Requests", "", b"slow down")), 2.0);
        assert_eq!((busy.ping(), busy.download(heard.clone()), busy.upload(heard.clone())), (None, None, None));
        let silent = test(serve(|_, _, _| thread::sleep(Duration::from_secs(10))), 5.0);
        let start = Instant::now();
        silent.stop();
        assert_eq!((silent.ping(), silent.download(heard.clone()), silent.upload(heard)), (None, None, None));
        assert!(start.elapsed() < Duration::from_secs(1));
    }
}
