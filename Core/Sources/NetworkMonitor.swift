import Foundation

extension NetworkConnection: Identifiable {
  public var id: String { "\(pid)|\(proto)|\(local)|\(remote)" }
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
/// of the programs it started (see Rust/core/src/network.rs),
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
        let snap = await Task.detached(priority: .utility) { networkConnections() }.value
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
}
