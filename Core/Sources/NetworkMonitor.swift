import Darwin
import Foundation

/// One network connection Kitbag (or a program it started) has open.
public struct NetworkConnection: Identifiable, Hashable, Sendable {
  public var id: String { "\(pid)|\(proto)|\(local)|\(remote)" }
  public let process: String
  public let pid: Int32
  public let proto: String   // TCP / UDP
  public let local: String
  public let remote: String  // "-" for listening or unconnected sockets
  public let state: String   // ESTABLISHED, LISTEN, ...
  public let bytesIn: Int64
  public let bytesOut: Int64
  public var isLocal: Bool {
    remote.hasPrefix("127.") || remote.hasPrefix("[::1]") || remote.hasPrefix("localhost")
  }
}

/// A request Kitbag made on purpose (update check, speed test...), with why.
public struct NetworkRequestRecord: Identifiable, Sendable {
  public let id = UUID()
  public let time: Date
  public let purpose: String
  public let url: String
}

/// Watches what Kitbag talks to while diagnostics is recording: the open connections of the app and
/// of the programs it started (via `lsof`/`nettop`, so nothing is missed whatever API is used),
/// plus a short note for each request the app makes itself. Nothing runs while recording is off.
@MainActor
public final class NetworkMonitor: ObservableObject {
  public static let shared = NetworkMonitor()

  @Published public private(set) var connections: [NetworkConnection] = []
  @Published public private(set) var requests: [NetworkRequestRecord] = []
  @Published public private(set) var totalIn: Int64 = 0
  @Published public private(set) var totalOut: Int64 = 0
  @Published public private(set) var everSeen: Set<String> = []

  private var task: Task<Void, Never>?
  private var seen: Set<String> = []

  func start() {
    guard task == nil else { return }
    connections = []; requests = []; seen = []; everSeen = []; totalIn = 0; totalOut = 0
    NetworkMonitor.recording.set(true)
    task = Task { [weak self] in
      while !Task.isCancelled {
        let snap = await Task.detached(priority: .utility) { Self.snapshot() }.value
        guard let self, !Task.isCancelled else { return }
        self.apply(snap)
        try? await Task.sleep(nanoseconds: 3_000_000_000)
      }
    }
  }

  func stop() {
    task?.cancel(); task = nil
    NetworkMonitor.recording.set(false)
  }

  private func apply(_ snap: [NetworkConnection]) {
    connections = snap
    totalIn = snap.reduce(0) { $0 + $1.bytesIn }
    totalOut = snap.reduce(0) { $0 + $1.bytesOut }
    for c in snap where c.remote != "-" && seen.insert(c.id).inserted {
      everSeen.insert(c.remote)
      Diagnostics.event(
        "net", "\(c.proto) \(c.process)(\(c.pid)) \(c.local) -> \(c.remote) \(c.state)")
    }
  }

  fileprivate func add(_ purpose: String, _ url: String) {
    requests.append(NetworkRequestRecord(time: Date(), purpose: purpose, url: url))
    if requests.count > 500 { requests.removeFirst(requests.count - 500) }
  }

  nonisolated static let recording = DiagnosticsFlag()

  /// Call where Kitbag deliberately contacts a server. Costs nothing unless recording.
  public nonisolated static func note(_ purpose: String, _ url: @autoclosure () -> String) {
    guard recording.value else { return }
    let u = url()
    Diagnostics.event("net", "request: \(purpose) \(u)")
    Task { @MainActor in shared.add(purpose, u) }
  }

  // MARK: Snapshot

  private nonisolated static func pids() -> [Int32] {
    var all: [Int32] = [getpid()]
    var seen: Set<Int32> = [getpid()]
    var i = 0
    while i < all.count && all.count < 64 {
      var buf = [Int32](repeating: 0, count: 64)
      // proc_listchildpids returns how many PIDs it wrote (not a byte count).
      let n = proc_listchildpids(all[i], &buf, Int32(buf.count * MemoryLayout<Int32>.size))
      if n > 0 {
        for pid in buf.prefix(min(Int(n), buf.count)) where pid > 0 && seen.insert(pid).inserted { all.append(pid) }
      }
      i += 1
    }
    return all
  }

  private nonisolated static func run(_ path: String, _ args: [String]) -> String {
    guard FileManager.default.isExecutableFile(atPath: path) else { return "" }
    let p = Process()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = args
    let out = Pipe()
    p.standardOutput = out
    p.standardError = FileHandle.nullDevice
    do { try p.run() } catch { return "" }
    let data = out.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return String(decoding: data, as: UTF8.self)
  }

  /// Bytes per socket come from nettop; connection list from lsof.
  nonisolated static func snapshot() -> [NetworkConnection] {
    let ids = pids()
    let list = ids.map(String.init).joined(separator: ",")
    // -F: machine-readable fields. p=pid c=command P=protocol n=name TST=state
    let text = run("/usr/sbin/lsof", ["-nP", "-a", "-p", list, "-i", "-F", "pcPnT"])
    var result: [NetworkConnection] = []
    var pid: Int32 = 0, cmd = "", proto = "", name = "", state = ""
    func flush() {
      guard !name.isEmpty else { return }
      let parts = name.components(separatedBy: "->")
      let local = parts[0]
      let remote = parts.count > 1 ? parts[1] : "-"
      result.append(
        NetworkConnection(
          process: cmd, pid: pid, proto: proto, local: local, remote: remote,
          state: state.isEmpty ? (remote == "-" ? "LISTEN" : "-") : state, bytesIn: 0, bytesOut: 0))
      name = ""; state = ""; proto = ""
    }
    for line in text.split(separator: "\n") {
      guard let tag = line.first else { continue }
      let v = String(line.dropFirst())
      switch tag {
      case "p": flush(); pid = Int32(v) ?? 0
      case "c": cmd = v
      case "f": flush()
      case "P": proto = v
      case "n": name = v
      case "T": if v.hasPrefix("ST=") { state = String(v.dropFirst(3)) }
      default: break
      }
    }
    flush()
    return attachBytes(result, pids: ids)
  }

  private nonisolated static func attachBytes(_ conns: [NetworkConnection], pids: [Int32]) -> [NetworkConnection] {
    var args = ["-L", "1", "-J", "bytes_in,bytes_out", "-n", "-x"]
    for p in pids { args += ["-p", "\(p)"] }
    let text = run("/usr/bin/nettop", args)
    // Rows look like: "tcp4 192.168.1.2:5000<->1.2.3.4:443,123,456," under a process line.
    // Keyed by the socket's own (local, remote) pair; several sockets can share one remote endpoint.
    var bytes: [String: (Int64, Int64)] = [:]
    var byRemote: [String: (Int64, Int64)] = [:]
    var remoteCount: [String: Int] = [:]
    for line in text.split(separator: "\n") {
      let f = line.split(separator: ",", omittingEmptySubsequences: false)
      guard f.count >= 3, let i = Int64(f[1]), let o = Int64(f[2]) else { continue }
      var flow = String(f[0])
      guard let r = flow.range(of: "<->") else { continue }
      let remote = String(flow[r.upperBound...])
      flow = String(flow[..<r.lowerBound])
      let local = flow.split(separator: " ").last.map(String.init) ?? flow
      bytes["\(local)<->\(remote)"] = (i, o)
      byRemote[remote] = (i, o)
      remoteCount[remote, default: 0] += 1
    }
    return conns.map { c in
      // Fall back to the remote endpoint alone only when exactly one socket talks to it.
      guard let b = bytes["\(c.local)<->\(c.remote)"] ?? (remoteCount[c.remote] == 1 ? byRemote[c.remote] : nil) else { return c }
      return NetworkConnection(
        process: c.process, pid: c.pid, proto: c.proto, local: c.local, remote: c.remote,
        state: c.state, bytesIn: b.0, bytesOut: b.1)
    }
  }
}
