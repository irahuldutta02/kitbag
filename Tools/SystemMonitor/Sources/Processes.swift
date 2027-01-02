import Darwin
import KitbagCore

/// An app and all its helpers (or processes of one name) shown as a single row; `ProcessMeter` in
/// Rust reads them.
typealias ProcessGroup = ProcessFamily
typealias ProcessEntry = RunningProcess

extension RunningProcess: Identifiable {
  public var id: pid_t { pid }
}

extension ProcessFamily: Identifiable {
  var pids: [pid_t] { members.map(\.pid) }
  var isSelf: Bool { pids.contains(getpid()) }
  var cpu: Double { members.reduce(0) { $0 + $1.cpu } }
  var memory: UInt64 { members.reduce(0) { $0 &+ $1.memory } }
}
