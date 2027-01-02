//! Turning speech into text on this Mac, with whisper.cpp or TinyASR: their downloads, running Whisper,
//! and working out which language is spoken where.

use std::{
    fs, io,
    path::{Path, PathBuf},
    sync::{Arc, mpsc},
    thread,
    time::Duration,
};

use flate2::read::GzDecoder;
use regex_lite::Regex;
use serde::Deserialize;

use crate::{
    files::failed,
    http::{self, Call, CancelFlag, ProgressListener, sha256_of},
    ollama::finished,
    png_palette::FileError,
    shell::{CommandResult, ProgramRun, brew_path, first_program},
    snippets::uuid,
};

// Installing

/// Installs or removes a command line tool with Homebrew.
#[uniffi::export]
pub fn brew_tool(install: bool, name: String) -> Result<(), FileError> {
    let brew = brew_path().ok_or_else(|| failed("Homebrew isn't installed (brew.sh)."))?;
    let args = vec![if install { "install" } else { "uninstall" }.into(), name];
    let env = [("NONINTERACTIVE".to_string(), "1".to_string())].into();
    finished(ProgramRun::new().run(brew, args, env, Default::default(), None, None))
}

#[uniffi::export]
pub fn whisper_path() -> Option<String> {
    first_program(["/opt/homebrew/bin/whisper-cli", "/usr/local/bin/whisper-cli"])
}

fn whisper_file(folder: &str, id: &str) -> PathBuf {
    Path::new(folder).join(format!("ggml-{id}.bin"))
}

/// Where a Whisper model is, if it has been downloaded.
#[uniffi::export]
pub fn whisper_model(folder: String, id: String) -> Option<String> {
    Some(whisper_file(&folder, &id)).filter(|f| f.is_file()).map(|f| f.to_string_lossy().into())
}

#[uniffi::export]
pub fn download_whisper_model(folder: String, id: String, listener: Arc<dyn ProgressListener>) -> Result<(), FileError> {
    let url = format!("https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-{id}.bin");
    fs::create_dir_all(&folder).map_err(failed)?;
    http::download(Call::get(url), &whisper_file(&folder, &id), LARGEST, &CancelFlag::default(), Some(&*listener))?;
    Ok(())
}

#[uniffi::export]
pub fn delete_whisper_model(folder: String, id: String) {
    let _ = fs::remove_file(whisper_file(&folder, &id));
}

const LARGEST: u64 = 20_000_000_000;

// TinyASR's models: huggingface.co/TelegramMessenger/TinyASR (Apache-2.0), pinned to one revision and
// checked against their published SHA-256 when downloaded

const MODELS: &str =
    "https://huggingface.co/TelegramMessenger/TinyASR/resolve/0b8ad96c026b90e3d47e20fa2b3d7b0c87a68239/models";

/// Finds where someone starts and stops speaking; every language needs it.
const VAD: (&str, &str) = ("silero_vad.onnx", "4f4fd094f7d05a852d037c5c190c91fd2c0b87047f4f788da63ad7322e7fbc13");
/// Tells languages apart; needed once there is more than one.
const LID: (&str, &str) = ("tinylid.bin", "40237963d6012b31ac8a62a3efe887f0a1a1a07ed6dd99bf0b3e48b739029876");

/// The languages in each file, its size packed, and its checksum.
const PACKS: &[(&str, i64, &str)] = &[
    ("am", 36730123, "51a75b6df8bdc1b1d220015c5a9849499dfe63b8e1c59b7e9d4fa5777f6bb827"),
    ("ar", 31288180, "ab77dcb6a17fd2b4b0d0ecf1534f6b1147ab28dbabcd6e5a4c4340bdd5eeb4e3"),
    ("be", 36771925, "550c75a2e67f7d9a8f9a294a30d174ea3d4e6823035ce7905581f034c406f744"),
    ("bg-sr-hr-bs-sl-mk", 36792910, "5a0818f88129b4ca15a6e5684901329a056661d9b8b8025d69ac8bb242d9d189"),
    ("bn", 35834382, "acf676cdf33b97072f83224a5af7af105f1a4d86d7e448b6a4afc5d387cba791"),
    ("el", 35845004, "d3f8672c1908d2bcc34c92ee33b32ea89deea0c0e94559b923d5b4a7f3cc2361"),
    ("en-es-it-pt", 32201841, "7f2dcfcf16abd076769291aff538afa48ae08697c1ec69b90c7b9896f28b2e20"),
    ("en-fa", 30111631, "026ec5da9f9eede7619f2c18e1fe2766a389dd6368f998572d2edc7cb9e36411"),
    ("en-km", 30127841, "3c967ecf85208ef859f8610084df306b844f01a82f072aeda1413f960774d590"),
    ("en-ru-uk", 33400935, "5215d4e6c90b9c119f1267862d83833ba5b6ea9c28c5df4ebefe4265e26f2f53"),
    ("fa", 35815690, "88dce8f9af55e337f325834222808017fe5764a35e5a8ac52375b4779808e71f"),
    ("fr-de", 32274593, "bad824503ae2250abab9004e36e863746e540209e01200a2294314e185a6b226"),
    ("gu-bn-pa-si-or-as", 38290793, "5199fb8981ed019731d7baa1b078043607814b9c10ee76f0ef741a4583d9c83d"),
    ("he", 37799563, "dcda824d137c690816796803af6dfccaab82beb3a1d9387e446803b12aa2d365"),
    ("hi-mr-ur", 31845582, "e3e961db0dfb0fc7508b70015280a1e7aae97d5a458840ca08b7d475e59a94ed"),
    ("hu-fi-et", 37774766, "1a9748a89206e1dd0d34111d36e9c26e6ce81118da9258287601adcaaebca353"),
    ("id-ms", 31307736, "5f4dc3a9a59b4ffbac3dfcef3cbd487c1859cb3967f38c1400e7a85230ae7eac"),
    ("ja", 38764152, "a45ae9ceefd835f445129186d305162ee40a2c7603b2c8bd762e4a51cbb303d7"),
    ("ka-hy", 36813389, "28977ea8f4dae34968e1bc8f717dc8c34773fdbad97e5991c4fa369e22e5d73b"),
    ("kk-ky", 37766858, "9af0bc3bb49824d7c5e02a9f81118b19d5d8984af75479a8ab18e8e0ccc7bd12"),
    ("ko", 37771646, "90628502ceb88b0d06f7d47a0d01f2a2c5be7ff5df940050c8a58837396a24f0"),
    ("ku", 36787158, "142e1985f19571e75761fecd7d40d27d67f6c21090e4245cdebbb28205b08ae8"),
    ("lt-lv", 36807639, "908d833e27a77289c20ff114b9567e45836d33eb7b79af037df649906b7d6991"),
    ("mn", 36715471, "4ad0c074a4996f2e7de27a96504b5967fb53dc218b1c701c7c7b34d87f50f295"),
    ("my", 35838550, "d0deec7b8c745e5f66424c3b98e745d300b0c5f881372a040216dfcbdffda7ce"),
    ("nl-sv-no-da-is-af", 38278216, "f3953e13b986071c11fc333ae6d9ca973fc0a67e9364fb5203e4ac7082e8d234"),
    ("pl-cs-sk", 31813763, "66ecf9a7b787e9dc77e8b1eb56357e38f309101ea8c531825b34961f8da891fd"),
    ("ro-sq", 36809390, "3ded1e7a2330cf38ebabbf1521d90f91ab6f3c32fbf01be009910fc190546d91"),
    ("ta-te-kn-ml", 38749394, "650a602c38c3472f0edc7aed79419fa059dc1b8887dc2e49e2333503add04853"),
    ("tg", 36742394, "362f72d70df36b7c7dfeb78b440165d2c3035468dcb39eed0997aa371ebe2f69"),
    ("th-lo", 36804870, "0293cfe94a3a344c308365e348570427d6436f7bcc737da961d69eedc4c2b7d8"),
    ("tk", 36778359, "17c8a03f92f6a80f3d20536fea81b685b8fe801f7b2226c767cf0f27fb27c967"),
    ("tr-az", 31313496, "8c24de3262e4615cb0734a32be7ebf9e48eaddf60d9a9bfd4f95d16bb0691a78"),
    ("tt-ba", 37754681, "3417ec872ce7cd9fff0935534a01d788d05b66d5c3e1b6c84f2b46d020442052"),
    ("uz", 34192838, "28593eb4d94907077162a508c3953913e25ee1ae7e1c49888812e86e4a955546"),
    ("vi", 36794068, "57435cb0ccc03aabd571b15fe550dcb5474f7abc75d4e7f541aaa7d5cf6d25fe"),
    ("yue", 39728127, "8e7cce5aed5c546930259bb7f0eb5073b72194c2a403775b5b30e00c32fec29e"),
    ("zh", 37248428, "533cd1ccf30fc6f4e0308dfa81f80f0323bacc51a927c1850a24e7a8e176bb59"),
];

/// One model file; its ID lists the languages it knows.
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct SpeechPack {
    pub id: String,
    pub size: i64,
    pub languages: Vec<String>,
}

#[uniffi::export]
pub fn speech_packs() -> Vec<SpeechPack> {
    let languages = |id: &str| id.split('-').map(Into::into).collect();
    PACKS.iter().map(|(id, size, _)| SpeechPack { id: (*id).into(), size: *size, languages: languages(id) }).collect()
}

/// English is in several packs; one is chosen for it. Otherwise the pack with the fewest languages.
#[uniffi::export]
pub fn speech_pack(language: String) -> Option<SpeechPack> {
    let packs = speech_packs();
    if language == "en" {
        return packs.into_iter().find(|p| p.id == "en-ru-uk");
    }
    packs.into_iter().filter(|p| p.languages.contains(&language)).min_by_key(|p| p.languages.len())
}

/// Where the pack's file is, or goes.
fn pack_file(folder: &Path, id: &str) -> PathBuf {
    folder.join(format!("{id}.tzf"))
}

/// Everything these languages need, including telling them apart.
#[uniffi::export]
pub fn speech_ready(folder: String, languages: Vec<String>) -> bool {
    let folder = Path::new(&folder);
    let has = |l: &String| speech_pack(l.clone()).is_some_and(|p| pack_file(folder, &p.id).exists());
    !languages.is_empty()
        && folder.join(VAD.0).exists()
        && languages.iter().all(has)
        && (languages.len() < 2 || folder.join(LID.0).exists())
}

/// The languages already on this Mac, for someone who used a version with one at a time. A shared
/// pack doesn't say which of its languages was wanted, except for English.
#[uniffi::export]
pub fn speech_languages_here(folder: String) -> Vec<String> {
    let here = speech_packs().into_iter().filter(|p| pack_file(Path::new(&folder), &p.id).exists());
    here.filter_map(|p| match &p.languages[..] {
        [one] => Some(one.clone()),
        _ => (p.id == "en-ru-uk").then(|| "en".into()),
    })
    .collect()
}

#[uniffi::export]
pub fn download_speech_pack(folder: String, id: String, listener: Arc<dyn ProgressListener>) -> Result<(), FileError> {
    let (_, _, sum) = PACKS.iter().find(|p| p.0 == id).ok_or_else(|| failed("That language isn't available."))?;
    fetch_model(MODELS, &pack_file(Path::new(&folder), &id), sum, Some(&*listener))
}

/// What the languages share, unless it is there already.
#[uniffi::export]
pub fn download_speech_tools(folder: String, several_languages: bool) -> Result<(), FileError> {
    for (name, sum) in if several_languages { vec![VAD, LID] } else { vec![VAD] } {
        let file = Path::new(&folder).join(name);
        if !file.exists() {
            fetch_model(MODELS, &file, sum, None)?;
        }
    }
    Ok(())
}

#[uniffi::export]
pub fn delete_speech_pack(folder: String, id: String) {
    let _ = fs::remove_file(pack_file(Path::new(&folder), &id));
}

/// Downloads a gzipped model, checks that it is exactly the published one, and unpacks it.
fn fetch_model(from: &str, to: &Path, sum: &str, listener: Option<&dyn ProgressListener>) -> Result<(), FileError> {
    fs::create_dir_all(to.parent().unwrap_or(Path::new("/"))).map_err(failed)?;
    let (packed, partial) = (to.with_added_extension("gz"), to.with_added_extension("unpacking"));
    let name = packed.file_name().unwrap_or_default().to_string_lossy();
    let work = || -> Result<(), FileError> {
        http::download(Call::get(format!("{from}/{name}")), &packed, LARGEST, &CancelFlag::default(), listener)?;
        if sha256_of(&packed).map_err(failed)? != sum {
            return Err(failed("The downloaded model doesn't match the published one."));
        }
        let mut model = GzDecoder::new(io::BufReader::new(fs::File::open(&packed).map_err(failed)?));
        let unpack = fs::File::create(&partial).and_then(|mut out| io::copy(&mut model, &mut out));
        unpack.and_then(|_| fs::rename(&partial, to)).map_err(|e| failed(format!("Couldn't unpack the model. {e}")))
    };
    let result = work();
    let _ = (fs::remove_file(&packed), fs::remove_file(&partial));
    result
}

// Whisper

#[derive(Clone, uniffi::Record)]
pub struct WhisperJob {
    pub program: String,
    pub model: String,
    /// A 16 kHz WAV file.
    pub recording: String,
    /// A language code, or "auto".
    pub language: String,
    /// Languages the person speaks, which steer a guess.
    pub allowed: Vec<String>,
}

/// What was said; empty if nothing was understood, or when cancelled.
#[uniffi::export]
pub fn whisper_transcribe(job: WhisperJob, cancel: Arc<CancelFlag>) -> String {
    let cores = thread::available_parallelism().map_or(4, |n| n.get());
    let threads = cores.saturating_sub(2).clamp(2, 8).to_string();
    let run = |extra: &[&str]| {
        let args = ["-m", &job.model, "-f", &job.recording, "-t", &threads].into_iter().chain(extra.iter().copied());
        run_until(&cancel, &job.program, args.map(|a| a.to_string()).collect())
    };
    let mut language = job.language.clone();
    if language == "auto" && !job.allowed.is_empty() {
        let heard = run(&["-dl"]).and_then(|r| detected_language(&r.output));
        language = heard.map_or(language, |l| steer(l, &job.allowed));
    }
    if cancel.is_cancelled() {
        return String::new();
    }
    let base = std::env::temp_dir().join(format!("kitbag-{}", uuid()));
    run(&["-l", &language, "-nt", "-np", "-otxt", "-of", &base.to_string_lossy()]);
    let answer = base.with_added_extension("txt");
    let text = fs::read(&answer).unwrap_or_default();
    let _ = fs::remove_file(answer);
    if cancel.is_cancelled() { String::new() } else { tidy(&String::from_utf8_lossy(&text)) }
}

/// Runs a program, and stops it when the flag is raised.
fn run_until(cancel: &Arc<CancelFlag>, program: &str, args: Vec<String>) -> Option<CommandResult> {
    let (run, (finished, running)) = (ProgramRun::new(), mpsc::channel::<()>());
    let (flag, stop) = (cancel.clone(), run.clone());
    thread::spawn(move || {
        while running.recv_timeout(Duration::from_millis(50)) == Err(mpsc::RecvTimeoutError::Timeout) {
            if flag.is_cancelled() {
                return stop.stop();
            }
        }
    });
    let result = run.run(program.into(), args, Default::default(), Default::default(), None, None);
    drop(finished);
    result
}

/// For example "xx" in "auto-detected language: xx (p = 0.93)".
fn detected_language(output: &str) -> Option<String> {
    let (_, rest) = output.split_once("auto-detected language: ")?;
    Some(rest.chars().take_while(|c| c.is_alphabetic()).collect()).filter(|c: &String| !c.is_empty())
}

/// A guess outside the languages you picked is corrected when you picked just one.
fn steer(heard: String, allowed: &[String]) -> String {
    match allowed {
        [only] => only.clone(),
        _ => heard,
    }
}

/// Joins lines and drops what Whisper prints for silence or noise, like [BLANK_AUDIO].
fn tidy(text: &str) -> String {
    let text = Regex::new(r"\[[A-Za-z_ ]+\]").map_or(text.into(), |r| r.replace_all(text, " "));
    text.split_whitespace().collect::<Vec<_>>().join(" ")
}

// TinyASR

/// The model's own code for a language: it may name variants, such as "uz-Latn" for "uz".
#[uniffi::export]
pub fn speech_code(language: String, codes: Vec<String>) -> String {
    let wanted = language.to_lowercase();
    let same = codes.iter().find(|c| c.to_lowercase() == wanted);
    same.or_else(|| codes.iter().find(|c| c.to_lowercase().starts_with(&format!("{wanted}-")))).cloned().unwrap_or(language)
}

#[derive(Deserialize)]
struct Word {
    #[serde(default)]
    text: String,
    /// It belongs to the word before it.
    #[serde(default)]
    join: bool,
}

/// Makes text of the lists of words that TinyASR returns as JSON.
#[uniffi::export]
pub fn speech_text(answers: Vec<String>) -> String {
    let mut out = String::new();
    for word in answers.iter().flat_map(|a| serde_json::from_str::<Vec<Word>>(a).unwrap_or_default()) {
        if !out.is_empty() && !word.join && !out.ends_with('\n') && !word.text.starts_with('\n') {
            out.push(' ');
        }
        out += &word.text;
    }
    // "..." on the last word is the model's sign that the sentence sounded unfinished, not something said.
    if let Some(said) = out.strip_suffix("...") {
        out = format!("{said}.");
    }
    out.trim().into()
}

/// Samples from one to just before another.
#[derive(Clone, Copy, Debug, PartialEq, uniffi::Record)]
pub struct SpeechPiece {
    pub start: u64,
    pub end: u64,
}

#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct LanguageGuess {
    pub language: String,
    pub share: f32,
}

#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct LanguageRun {
    pub piece: SpeechPiece,
    /// Languages to try, likeliest first.
    pub languages: Vec<String>,
}

/// Cuts a recording in the middle of every pause of 0.4 s or more. Together the pieces are the whole
/// of it. `samples` are 16 kHz 32-bit floats.
#[uniffi::export]
pub fn split_at_pauses(samples: Vec<u8>) -> Vec<SpeechPiece> {
    const FRAME: usize = 320; // 20 ms
    let count = samples.len() / 4;
    let levels: Vec<f32> = samples[..count * 4]
        .chunks(FRAME * 4)
        .map(|frame| {
            let energy: f32 = frame.as_chunks().0.iter().map(|b| f32::from_le_bytes(*b).powi(2)).sum();
            (energy / (frame.len() / 4) as f32).sqrt()
        })
        .collect();
    let mut sorted = levels.clone();
    sorted.sort_by(f32::total_cmp);
    let mut cuts = vec![0];
    if sorted.last().is_some_and(|l| *l > 0.0) {
        // Well above the room's noise, but never so high that quiet speech counts as a pause.
        let quiet = (sorted[sorted.len() / 10] * 3.0).max(0.002).min(sorted[sorted.len() * 9 / 10] * 0.15);
        let (mut silent_since, mut spoken) = (None, false);
        for (i, level) in levels.iter().enumerate() {
            if *level <= quiet {
                silent_since.get_or_insert(i);
            } else {
                if let Some(since) = silent_since.take().filter(|s| spoken && i - s >= 20) {
                    cuts.push((since + i) / 2 * FRAME);
                }
                spoken = true;
            }
        }
    }
    if count > 0 {
        cuts.push(count);
    }
    cuts.windows(2).map(|w| SpeechPiece { start: w[0] as u64, end: w[1] as u64 }).collect()
}

/// Joins neighbouring pieces of the same language. A piece that is short or unclear goes with the
/// language of the recording as a whole, as a word or two is not enough to tell.
#[uniffi::export]
pub fn language_runs(pieces: Vec<SpeechPiece>, guesses: Vec<Vec<LanguageGuess>>, overall: Vec<LanguageGuess>) -> Vec<LanguageRun> {
    let mut runs: Vec<LanguageRun> = vec![];
    for (piece, guess) in pieces.into_iter().zip(guesses) {
        let silent = guess.is_empty();
        let clear = piece.end - piece.start >= 16_000 && guess.first().is_some_and(|g| g.share >= 0.65);
        let languages: Vec<String> = if clear { &guess } else { &overall }.iter().map(|g| g.language.clone()).collect();
        match runs.last_mut() {
            // Silence belongs to whatever is around it.
            Some(last) if silent || last.languages.first() == languages.first() => last.piece.end = piece.end,
            _ => runs.push(LanguageRun { piece, languages }),
        }
    }
    runs
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::http::tests::{Heard, reply, serve};
    use std::{io::Write, os::unix::fs::PermissionsExt, time::Instant};

    #[test]
    fn packs() {
        let id = |l: &str| speech_pack(l.into()).map(|p| p.id);
        assert_eq!((id("en").as_deref(), id("hi").as_deref(), id("xx")), (Some("en-ru-uk"), Some("hi-mr-ur"), None));
        assert_eq!(id("bn").as_deref(), Some("bn")); // its own pack over the six-language one
        let dir = tempfile::tempdir().unwrap();
        let folder = dir.path().to_string_lossy().to_string();
        let ready = |l: &[&str]| speech_ready(folder.clone(), l.iter().map(|l| l.to_string()).collect());
        for f in ["en-ru-uk.tzf", "bn.tzf", "hi-mr-ur.tzf"] {
            fs::write(dir.path().join(f), "x").unwrap();
        }
        assert!(!ready(&["en"]));
        fs::write(dir.path().join(VAD.0), "x").unwrap();
        assert!(ready(&["en"]) && !ready(&["en", "bn"]) && !ready(&[]) && !ready(&["xx"]));
        fs::write(dir.path().join(LID.0), "x").unwrap();
        assert!(ready(&["en", "bn"]));
        assert_eq!(speech_languages_here(folder), ["bn", "en"]);
    }

    #[test]
    fn downloads_are_checked_and_unpacked() {
        let mut gz = flate2::write::GzEncoder::new(Vec::new(), Default::default());
        gz.write_all(&[5; 100_000]).unwrap();
        let data = gz.finish().unwrap();
        let dir = tempfile::tempdir().unwrap();
        fs::write(dir.path().join("sum"), &data).unwrap();
        let sum = sha256_of(&dir.path().join("sum")).unwrap();
        let server = serve(move |head, _, s| match head.split(' ').nth(1).unwrap() {
            "/en.tzf.gz" => reply(s, "200 OK", "", &data),
            _ => reply(s, "404 Not Found", "", b""),
        });
        let (to, heard) = (dir.path().join("new/en.tzf"), Heard::default());
        let wrong = fetch_model(&server, &to, "00", Some(&heard)).unwrap_err().to_string();
        assert!(wrong.contains("doesn't match") && fs::read_dir(to.parent().unwrap()).unwrap().count() == 0);
        fetch_model(&server, &to, &sum, Some(&heard)).unwrap();
        assert_eq!((fs::read(&to).unwrap(), fs::read_dir(to.parent().unwrap()).unwrap().count()), (vec![5; 100_000], 1));
        assert!(fetch_model(&server, &dir.path().join("no.tzf"), &sum, None).is_err());
    }

    #[test]
    fn whisper_words() {
        assert_eq!(detected_language("x\nfull: auto-detected language: xx (p = 0.93)\n").as_deref(), Some("xx"));
        assert_eq!(detected_language("nothing here"), None);
        let steer = |h: &str, a: &[&str]| steer(h.into(), &a.iter().map(|a| a.to_string()).collect::<Vec<_>>());
        assert_eq!((steer("xx", &["aa"]), steer("cc", &["aa", "bb"]), steer("cc", &[])), ("aa".into(), "cc".into(), "cc".into()));
        assert_eq!((tidy(" [BLANK_AUDIO]\n").as_str(), tidy("Hello there.\n [MUSIC] How are  you?").as_str()), ("", "Hello there. How are you?"));
    }

    #[test]
    fn whisper_runs_and_stops() {
        let dir = tempfile::tempdir().unwrap();
        let program = dir.path().join("whisper-cli");
        fs::write(&program, r#"#!/bin/bash
args="$*"
[[ "$args" == *slow.wav* ]] && exec sleep 60
[[ "$args" == *-dl* ]] && { echo "auto-detected language: fr (p = 0.5)"; exit; }
out="${args##*-of }"; l="${args##*-l }"
echo " [MUSIC] in ${l%% *}" > "$out.txt"
"#).unwrap();
        fs::set_permissions(&program, fs::Permissions::from_mode(0o755)).unwrap();
        let job = |recording: &str, language: &str, allowed: &[&str]| WhisperJob {
            program: program.to_string_lossy().into(),
            model: "m".into(),
            recording: recording.into(),
            language: language.into(),
            allowed: allowed.iter().map(|a| a.to_string()).collect(),
        };
        let cancel = CancelFlag::new();
        assert_eq!(whisper_transcribe(job("a.wav", "auto", &["de", "fr"]), cancel.clone()), "in fr");
        assert_eq!(whisper_transcribe(job("a.wav", "auto", &["de"]), cancel.clone()), "in de");
        assert_eq!(whisper_transcribe(job("a.wav", "hi", &[]), cancel.clone()), "in hi");
        let (later, start) = (cancel.clone(), Instant::now());
        thread::spawn(move || { thread::sleep(Duration::from_millis(300)); later.cancel() });
        assert_eq!(whisper_transcribe(job("slow.wav", "hi", &[]), cancel), "");
        assert!(start.elapsed() < Duration::from_secs(5));
    }

    #[test]
    fn tiny_words() {
        let codes = |c: &[&str]| c.iter().map(|c| c.to_string()).collect::<Vec<_>>();
        assert_eq!(speech_code("uz".into(), codes(&["uz-Latn", "uz-Cyrl"])), "uz-Latn");
        assert_eq!((speech_code("EN".into(), codes(&["ru", "en"])), speech_code("xx".into(), vec![])), ("en".into(), "xx".into()));
        let text = |a: &[&str]| speech_text(codes(a));
        assert_eq!(text(&[r#"[{"text":"Hello"},{"text":"there."}]"#]), "Hello there.");
        assert_eq!(text(&[r#"[{"text":"你"}]"#, r#"[{"text":"好","join":true}]"#, "?"]), "你好");
        assert_eq!(text(&[r#"[{"text":"Not","join":false},{"text":"yet..."}]"#]), "Not yet.");
    }

    #[test]
    fn cuts_in_pauses_only() {
        let voice: Vec<f32> = (0..16_000).map(|i| (i as f32 * 0.1).sin() * 0.3).collect();
        let (pause, breath) = (vec![0f32; 9_600], vec![0f32; 3_200]);
        let split = |audio: &[f32]| split_at_pauses(audio.iter().flat_map(|s| s.to_le_bytes()).collect());
        let pieces = split(&[&voice[..], &breath, &voice, &pause, &voice].concat());
        assert_eq!((pieces.len(), pieces[0].start, pieces[1].end), (2, 0, 60_800));
        assert!(pieces[0].end == pieces[1].start && (35_200..=44_800).contains(&pieces[0].end));
        assert_eq!((split(&pause), split(&[])), (vec![SpeechPiece { start: 0, end: 9_600 }], vec![]));
    }

    #[test]
    fn runs_of_a_language() {
        let guess = |a: &str, x: f32, b: &str| vec![LanguageGuess { language: a.into(), share: x }, LanguageGuess { language: b.into(), share: 1.0 - x }];
        let (bn, en, unsure) = (guess("bn", 0.9, "en"), guess("en", 0.9, "bn"), guess("en", 0.5, "bn"));
        let piece = |start, end| SpeechPiece { start, end };
        let pieces = vec![piece(0, 20_000), piece(20_000, 40_000), piece(40_000, 45_000), piece(45_000, 70_000), piece(70_000, 90_000)];
        let runs = language_runs(pieces, vec![bn.clone(), unsure, en.clone(), en, vec![]], bn);
        let seen: Vec<_> = runs.iter().map(|r| (r.piece, &*r.languages[0])).collect();
        assert_eq!(seen, [(piece(0, 45_000), "bn"), (piece(45_000, 90_000), "en")]); // short and unclear pieces stay
    }
}
