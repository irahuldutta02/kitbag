//! Accounts of the GitHub command line tool (`gh`).

use std::{collections::HashMap, env, sync::LazyLock};

use regex_lite::Regex;
use serde::Deserialize;

use crate::{
    filter::fold,
    shell::{CommandResult, first_program, run},
};

#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct GitHubAccount {
    pub host: String,
    pub login: String,
    pub active: bool,
    /// "success" when its token works.
    pub state: String,
    pub git_protocol: String,
    pub token_source: String,
    pub scopes: String,
}

#[derive(Debug, PartialEq, uniffi::Record)]
pub struct DeviceCode {
    pub code: String,
    pub url: Option<String>,
}

const PATH: &str = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin";
const MAIN_HOST: &str = "github.com";

/// What `gh` needs in its environment.
#[uniffi::export]
pub fn github_environment() -> HashMap<String, String> {
    HashMap::from([("PATH".into(), PATH.into())])
}

#[uniffi::export]
pub fn github_program() -> Option<String> {
    let folders = env::var("PATH").unwrap_or_default();
    let usual = ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin"];
    first_program(usual.into_iter().chain(folders.split(':').filter(|f| !f.is_empty())).map(|f| format!("{f}/gh")))
}

#[uniffi::export]
pub fn github_version(program: String) -> Option<String> {
    let r = run(&program, &["--version"], &github_environment(), 5.0).filter(CommandResult::ok)?;
    version_in(&r.output)
}

fn version_in(text: &str) -> Option<String> {
    static VERSION: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"\d+\.\d+\.\d+").unwrap());
    VERSION.find(text).map(|m| m.as_str().into())
}

/// Every signed-in account, sorted for showing. `None` if `gh` couldn't be asked.
#[uniffi::export]
pub fn github_accounts(program: String) -> Option<Vec<GitHubAccount>> {
    let env = github_environment();
    // Structured answers need gh 2.67 or newer.
    let new = run(&program, &["auth", "status", "--json", "hosts", "--no-refresh"], &env, 10.0);
    let found = new.filter(CommandResult::ok).and_then(|r| read_json(&r.output));
    let found = found.or_else(|| Some(read_text(&run(&program, &["auth", "status"], &env, 10.0)?.output)))?;
    Some(sorted(found))
}

/// github.com first, then other hosts by name; the active account first on each.
fn sorted(mut accounts: Vec<GitHubAccount>) -> Vec<GitHubAccount> {
    accounts.sort_by_cached_key(|a| (a.host != MAIN_HOST, fold(&a.host), !a.active, fold(&a.login)));
    accounts
}

fn read_json(text: &str) -> Option<Vec<GitHubAccount>> {
    #[derive(Deserialize)]
    struct Status {
        hosts: Option<HashMap<String, Vec<Entry>>>,
    }
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Entry {
        state: Option<String>,
        active: Option<bool>,
        host: Option<String>,
        login: Option<String>,
        token_source: Option<String>,
        scopes: Option<String>,
        git_protocol: Option<String>,
    }
    let hosts = serde_json::from_str::<Status>(text).ok()?.hosts.unwrap_or_default();
    let all = hosts.into_iter().flat_map(|(host, entries)| entries.into_iter().map(move |e| (host.clone(), e)));
    let account = |(host, e): (String, Entry)| {
        Some(GitHubAccount {
            host: e.host.unwrap_or(host),
            login: e.login.filter(|l| !l.is_empty())?,
            active: e.active.unwrap_or(false),
            state: e.state.unwrap_or_else(|| "unknown".into()),
            git_protocol: e.git_protocol.unwrap_or_default(),
            token_source: e.token_source.unwrap_or_default(),
            scopes: e.scopes.unwrap_or_default(),
        })
    };
    Some(all.filter_map(account).collect())
}

/// What older versions print.
fn read_text(text: &str) -> Vec<GitHubAccount> {
    let mut found: Vec<GitHubAccount> = Vec::new();
    let mut host = None;
    // Whether the lines below a host belong to an account already.
    let mut open = false;
    for line in text.lines() {
        let words = line.trim();
        if words.is_empty() {
            continue;
        }
        if !line.starts_with([' ', '\t']) && is_github_host(words.into()) {
            host = Some(words.to_string());
            open = false;
        } else if let Some((_, account)) = words.split_once(" account ").filter(|_| words.contains("Logged in to ")) {
            let (Some(host), Some(login)) = (&host, account.split(' ').next()) else { continue };
            let source = account.split_once('(').and_then(|(_, s)| Some(s.rsplit_once(')')?.0));
            found.push(GitHubAccount {
                host: host.clone(),
                login: login.into(),
                active: false,
                state: if words.contains('✓') { "success" } else { "error" }.into(),
                git_protocol: String::new(),
                token_source: source.unwrap_or_default().into(),
                scopes: String::new(),
            });
            open = true;
        } else if let Some(a) = found.last_mut().filter(|_| open) {
            let value = |name| words.strip_prefix(name).map(str::trim);
            if let Some(v) = value("- Active account:") {
                a.active = v.eq_ignore_ascii_case("true");
            } else if let Some(v) = value("- Git operations protocol:") {
                a.git_protocol = v.into();
            } else if let Some(v) = value("- Token scopes:") {
                a.scopes = v.replace('\'', "");
            }
        }
    }
    found
}

/// The one-time code (like `ABCD-1234`) and the page to enter it on, from `gh auth login --web`.
#[uniffi::export]
pub fn github_device_code(output: String) -> Option<DeviceCode> {
    static CODE: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"\b[A-Z0-9]{4}-[A-Z0-9]{4}\b").unwrap());
    static URL: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"https://[^\s]+").unwrap());
    let code = CODE.find(&output)?.as_str().into();
    Some(DeviceCode { code, url: URL.find(&output).map(|m| m.as_str().trim_end_matches(['.', ',', ')']).into()) })
}

#[uniffi::export]
pub fn is_github_host(host: String) -> bool {
    static HOST: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$").unwrap());
    host.contains('.') && HOST.is_match(&host)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reads_structured_status() {
        let json = r#"{"hosts": {
          "github.company.com": [{"state": "error", "active": true, "login": "corp"}],
          "github.com": [
            {"state": "success", "active": false, "host": "github.com", "login": "work", "gitProtocol": "ssh"},
            {"state": "success", "active": true, "host": "github.com", "login": "me", "tokenSource": "keyring"}]}}"#;
        let all = sorted(read_json(json).unwrap());
        let shown: Vec<_> = all.iter().map(|a| (a.login.as_str(), a.active, a.git_protocol.as_str())).collect();
        assert_eq!(shown, [("me", true, ""), ("work", false, "ssh"), ("corp", true, "")]);
        assert_eq!((all[2].host.as_str(), all[2].state.as_str()), ("github.company.com", "error"));
        assert!(read_json("unknown flag: --json").is_none());
    }

    #[test]
    fn reads_plain_status() {
        let text = "github.com\n  ✓ Logged in to github.com account alice (keyring)\n  - Active account: true\n  \
                    - Git operations protocol: https\n  - Token scopes: 'gist', 'repo'\n\n  \
                    X Failed to log in to github.com account bob (keyring)\n  \
                    X Logged in to github.com account bob (keyring)\n  - Active account: false\n";
        let all = read_text(text);
        assert_eq!(all.len(), 2);
        assert_eq!((all[0].scopes.as_str(), all[0].token_source.as_str(), all[0].active), ("gist, repo", "keyring", true));
        assert_eq!((all[1].login.as_str(), all[1].state.as_str()), ("bob", "error"));
    }

    #[test]
    fn reads_codes_versions_and_hosts() {
        let text = "! First copy your one-time code: A1B2-C3D4\nPress Enter to open https://github.com/login/device.\n";
        let code = github_device_code(text.into()).unwrap();
        assert_eq!((code.code.as_str(), code.url.as_deref()), ("A1B2-C3D4", Some("https://github.com/login/device")));
        assert_eq!(version_in("gh version 2.106.1 (2026-12-03)\n").as_deref(), Some("2.106.1"));
        let good = ["github.com", "ghe.example.internal", "github.com; rm -rf /", "localhost", "a.b\n"];
        assert_eq!(good.map(|h| is_github_host(h.into())), [true, true, false, false, false]);
    }
}
