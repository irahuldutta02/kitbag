//! What Kitbag and the programs it started are connected to.

use std::collections::HashMap;

use crate::{processes::descendants, shell};

/// One connection that is open.
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct NetworkConnection {
    pub process: String,
    pub pid: i32,
    /// TCP or UDP.
    pub proto: String,
    pub local: String,
    /// "-" when it is listening or not connected.
    pub remote: String,
    /// ESTABLISHED, LISTEN and so on.
    pub state: String,
    pub bytes_in: i64,
    pub bytes_out: i64,
}

/// The connections come from `lsof` and their sizes from `nettop`, so nothing is missed whatever a
/// program uses.
#[uniffi::export]
pub fn network_connections() -> Vec<NetworkConnection> {
    let mut pids = vec![std::process::id() as i32];
    pids.extend(descendants(pids[0], 63));
    let pids: Vec<String> = pids.iter().map(i32::to_string).collect();
    let run = |path: &str, args: &[&str]| {
        shell::run(path, args, &Default::default(), 10.0).map(|r| r.output).unwrap_or_default()
    };
    let list = run("/usr/sbin/lsof", &["-nP", "-w", "-a", "-p", &pids.join(","), "-i", "-F", "pcPnT"]);
    let mut connections = read_lsof(&list);
    if connections.is_empty() {
        return connections;
    }
    let mut args = vec!["-L", "1", "-J", "bytes_in,bytes_out", "-n", "-x"];
    for pid in &pids {
        args.extend(["-p", pid]);
    }
    add_sizes(&mut connections, &run("/usr/bin/nettop", &args));
    connections
}

/// Each line is one field: p = process ID, c = its name, f = a new connection, P = protocol,
/// n = the addresses, TST= its state.
fn read_lsof(text: &str) -> Vec<NetworkConnection> {
    let (mut all, mut pid, mut process) = (Vec::<NetworkConnection>::new(), 0, String::new());
    let mut open = false;
    for line in text.lines().filter(|l| l.is_char_boundary(1)) {
        let (tag, value) = line.split_at(line.len().min(1));
        match tag {
            "p" => pid = value.parse().unwrap_or(0),
            "c" => process = value.into(),
            "f" => open = true,
            _ => {
                if open && matches!(tag, "P" | "n" | "T") {
                    open = false;
                    let (process, none) = (process.clone(), String::new);
                    all.push(NetworkConnection {
                        process, pid, proto: none(), local: none(), remote: "-".into(), state: none(), bytes_in: 0, bytes_out: 0,
                    });
                }
                let Some(c) = all.last_mut() else { continue };
                match tag {
                    "P" => c.proto = value.into(),
                    "n" => match value.split_once("->") {
                        Some((local, remote)) => (c.local, c.remote) = (local.into(), remote.into()),
                        None => c.local = value.into(),
                    },
                    "T" => if let Some(state) = value.strip_prefix("ST=") { c.state = state.into() },
                    _ => {}
                }
            }
        }
    }
    all.retain(|c| !c.local.is_empty());
    for c in all.iter_mut().filter(|c| c.state.is_empty()) {
        c.state = if c.remote == "-" { "LISTEN" } else { "-" }.into();
    }
    all
}

/// Rows look like "tcp4 192.168.1.2:5000<->1.2.3.4:443,123,456,".
fn add_sizes(connections: &mut [NetworkConnection], nettop: &str) {
    let mut exact = HashMap::new();
    let mut by_remote: HashMap<&str, Vec<(i64, i64)>> = HashMap::new();
    for line in nettop.lines() {
        let fields: Vec<&str> = line.split(',').collect();
        let [flow, received, sent, ..] = fields[..] else { continue };
        let (Ok(received), Ok(sent)) = (received.parse(), sent.parse()) else { continue };
        let Some((local, remote)) = flow.split_once("<->") else { continue };
        let local = local.rsplit(' ').next().unwrap_or(local);
        exact.insert((local, remote), (received, sent));
        by_remote.entry(remote).or_default().push((received, sent));
    }
    for c in connections {
        // By the other end alone only when a single connection goes there.
        let only = by_remote.get(c.remote.as_str()).filter(|all| all.len() == 1).map(|all| all[0]);
        if let Some(size) = exact.get(&(c.local.as_str(), c.remote.as_str())).copied().or(only) {
            (c.bytes_in, c.bytes_out) = size;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reads_connections_and_sizes() {
        let lsof = "p12\ncKitbag\nf5\nPTCP\nn10.0.0.2:500->1.2.3.4:443\nTST=ESTABLISHED\nTQR=0\nf6\nPTCP\nn127.0.0.1:8080\nTST=LISTEN\np13\ncffmpeg\nf3\nPUDP\nn*:5353\n";
        let mut all = read_lsof(lsof);
        let seen: Vec<_> = all.iter().map(|c| (c.pid, &*c.process, &*c.proto, &*c.remote, &*c.state)).collect();
        assert_eq!(seen, [(12, "Kitbag", "TCP", "1.2.3.4:443", "ESTABLISHED"), (12, "Kitbag", "TCP", "-", "LISTEN"), (13, "ffmpeg", "UDP", "-", "LISTEN")]);
        add_sizes(&mut all, ",bytes_in,bytes_out,\nKitbag.12,9,9,\ntcp4 10.0.0.2:500<->1.2.3.4:443,120,34,\n");
        assert_eq!((all[0].bytes_in, all[0].bytes_out, all[1].bytes_in), (120, 34, 0));
    }

    #[test]
    fn sees_a_real_connection() {
        let server = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let port = server.local_addr().unwrap().port();
        let _client = std::net::TcpStream::connect(("127.0.0.1", port)).unwrap();
        let end = format!("127.0.0.1:{port}");
        let all = network_connections();
        assert!(all.iter().any(|c| c.local == end && c.state == "LISTEN"), "{all:?}");
        assert!(all.iter().any(|c| c.remote == end && c.state == "ESTABLISHED"), "{all:?}");
    }
}
