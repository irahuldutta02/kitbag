import AppKit
import KitbagCore

/// One process listening on a TCP port.
struct ListeningPort: Identifiable, Equatable {
  let port: Int
  let pid: pid_t
  let command: String
  let address: String
  var id: String { "\(port)-\(pid)" }

  init(_ p: OpenPort) { (port, pid, command, address) = (Int(p.port), p.pid, p.command, p.address) }
}

/// A named set of ports you can kill together. Saved by port number, since process ids change.
struct PortGroup: Identifiable, Codable, Equatable {
  var id = UUID()
  var name: String
  var ports: [Int] = []
}

/// What a process is, in words: the app or project name, and the command that started it.
typealias ProcessLabel = PortLabel

@MainActor
final class PortManagerModel: ObservableObject {
  @Published private(set) var listening: [ListeningPort] = []
  @Published private(set) var groups: [PortGroup] = []
  @Published var filter = ""
  @Published var newGroupName = ""
  @Published private(set) var lastError: String?
  /// The card a port is being dragged over (a group's id, or `otherTarget`), to highlight it.
  @Published var dropTarget: String?
  /// Processes being stopped: hidden at once, so a killed port leaves the list right away.
  private var stopping = Set<pid_t>()
  /// Readable names for the listening processes, by pid.
  @Published private(set) var labels: [pid_t: ProcessLabel] = [:]
  static let otherTarget = "other"
  static let dragPrefix = "kitbag-port:"

  static func dragPayload(_ port: Int) -> String { dragPrefix + String(port) }

  /// Handles a dropped row: moves its port into `group`, or out of every group when nil.
  @discardableResult
  func drop(_ items: [String], on group: PortGroup?) -> Bool {
    let ports = items.compactMap { s -> Int? in
      s.hasPrefix(Self.dragPrefix) ? Int(s.dropFirst(Self.dragPrefix.count)) : nil
    }
    guard !ports.isEmpty else { return false }
    for p in ports { assign(port: p, to: group) }
    return true
  }

  private let defaults: UserDefaults
  private static let groupsKey = "kitbag.ports.groups"
  private static let namesKey = "kitbag.ports.names"
  /// Names you gave to ports (by port number), shown instead of the process name.
  @Published private(set) var portNames: [Int: String] = [:]
  private var polling: Task<Void, Never>?
  var confirmKills = true  // tests turn this off

  init(defaults: UserDefaults = .standard) {
    self.defaults = defaults
    if let saved = defaults.dictionary(forKey: Self.namesKey) as? [String: String] {
      portNames = Dictionary(uniqueKeysWithValues: saved.compactMap { k, v in Int(k).map { ($0, v) } })
    }
    if let data = defaults.data(forKey: Self.groupsKey),
      let saved = try? JSONDecoder().decode([PortGroup].self, from: data)
    {
      groups = saved
    }
  }

  // MARK: Reading ports

  func refresh() async {
    guard let open = await Task.detached(operation: { openPorts() }).value else { return }
    let items = open.map(ListeningPort.init).filter { !stopping.contains($0.pid) }
    let pids = Set(items.map(\.pid))
    let missing = Dictionary(
      items.filter { labels[$0.pid] == nil }.map { ($0.pid, $0.command) }, uniquingKeysWith: { first, _ in first })
    if !missing.isEmpty {
      let found = await Task.detached { portLabels(names: missing) }.value
      labels.merge(found) { $1 }
    }
    for pid in labels.keys where !pids.contains(pid) { labels[pid] = nil }
    if items != listening { listening = items }
  }

  func label(for p: ListeningPort) -> ProcessLabel {
    labels[p.pid] ?? ProcessLabel(title: p.command, detail: p.command)
  }

  func startPolling() {
    guard polling == nil else { return }
    polling = Task { [weak self] in
      while !Task.isCancelled {
        await self?.refresh()
        try? await Task.sleep(nanoseconds: 3_000_000_000)
      }
    }
  }

  func stopPolling() {
    polling?.cancel()
    polling = nil
  }

  // MARK: Lists the view shows

  func matches(_ p: ListeningPort) -> Bool {
    let l = label(for: p)
    return !listFilter([p], filter) { [String($0.port), $0.command, displayName(for: $0), l.title, l.detail] }.isEmpty
  }

  func listeners(on port: Int) -> [ListeningPort] { listening.filter { $0.port == port } }

  func group(of port: Int) -> PortGroup? { groups.first { $0.ports.contains(port) } }

  /// Listening ports that belong to no group.
  var ungrouped: [ListeningPort] {
    let grouped = Set(groups.flatMap(\.ports))
    return listening.filter { !grouped.contains($0.port) && matches($0) }
  }

  func runningPIDs(in group: PortGroup) -> [pid_t] {
    var seen = Set<pid_t>()
    return group.ports.flatMap { listeners(on: $0) }.map(\.pid).filter { seen.insert($0).inserted }
  }

  // MARK: Port names

  /// Gives a port your own name; an empty name goes back to the process name.
  func setName(_ name: String, for port: Int) {
    let t = name.trimmingCharacters(in: .whitespacesAndNewlines)
    if t.isEmpty { portNames[port] = nil } else { portNames[port] = t }
    defaults.set(Dictionary(uniqueKeysWithValues: portNames.map { (String($0.key), $0.value) }), forKey: Self.namesKey)
  }

  /// What to call this port: your name for it, or what is running on it.
  func displayName(for p: ListeningPort) -> String { portNames[p.port] ?? label(for: p).title }

  // MARK: Groups

  private func save() {
    if let data = try? JSONEncoder().encode(groups) { defaults.set(data, forKey: Self.groupsKey) }
  }

  @discardableResult
  func addGroup(_ name: String) -> PortGroup? {
    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    let g = PortGroup(name: trimmed)
    groups.append(g)
    save()
    return g
  }

  func createGroupFromField() {
    if addGroup(newGroupName) != nil { newGroupName = "" }
  }

  func deleteGroup(_ g: PortGroup) {
    groups.removeAll { $0.id == g.id }
    save()
  }

  func renameGroup(_ g: PortGroup, to name: String) {
    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, let i = groups.firstIndex(where: { $0.id == g.id }) else { return }
    groups[i].name = trimmed
    save()
  }

  /// A port lives in at most one group.
  func assign(port: Int, to g: PortGroup?) {
    for i in groups.indices { groups[i].ports.removeAll { $0 == port } }
    if let g, let i = groups.firstIndex(where: { $0.id == g.id }) { groups[i].ports.append(port) }
    save()
  }

  func addToNewGroup(port: Int, name: String) {
    guard let g = addGroup(name) else { return }
    assign(port: port, to: g)
  }

  // MARK: Killing

  /// Asks the processes to quit, then forces any that are still there after two seconds.
  func kill(pids: [pid_t]) {
    let asked = askToQuit(pids: pids)
    guard !asked.isEmpty else { return }
    lastError = asked.first(where: \.denied).map { String(localized: "Not allowed to stop process \($0.pid).") }
    let accepted = Set(asked.filter { !$0.denied }.map(\.pid))
    // Take them off the list now instead of waiting for the next refresh.
    stopping.formUnion(accepted)
    listening.removeAll { accepted.contains($0.pid) }
    Task { [weak self] in
      try? await Task.sleep(nanoseconds: 2_000_000_000)
      forceQuit(processes: asked)
      try? await Task.sleep(nanoseconds: 400_000_000)
      self?.stopping.subtract(accepted)
      await self?.refresh()
    }
  }

  func killGroup(_ g: PortGroup) {
    var pids = runningPIDs(in: g)
    guard !pids.isEmpty else { return }
    if confirmKills {
      let ok = Shell.confirm(
        String(localized: "Stop everything in “\(g.name)”?"),
        String(localized: "\(pids.count) process(es) on \(g.ports.count) port(s) will be stopped."),
        action: String(localized: "Stop All"))
      guard ok else { return }
      // The dialog can sit open for a long time: stop what runs in the group now, not what ran then.
      pids = runningPIDs(in: g)
    }
    kill(pids: pids)
  }

  func copy(_ text: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
  }
}
