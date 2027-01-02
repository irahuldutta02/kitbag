import AppKit
import KitbagCore
import SwiftUI

/// Docker Desktop plus MongoDB, PostgreSQL and Valkey, each run from a docker compose file.
@MainActor
final class ServicesModel: ObservableObject {
  struct Service: Identifiable {
    let id: String
    let title: String
    let subtitle: String
    let symbol: String
    let tint: Color
    let endpoint: String  // shown while running
    let connection: String  // what "copy" puts on the clipboard
    var web: String? = nil  // address of its web UI
    var note: String? = nil  // shown in Settings once installed

    /// Its containers, data volume and compose file (Rust/core/src/services.rs).
    var recipe: ServiceRecipe { serviceRecipe(id: id)! }
    var container: String { recipe.container }
  }

  static let services = [
    Service(
      id: "mongo", title: "MongoDB",
      subtitle: "mongo:7 · localhost:27017", symbol: "leaf.fill", tint: .green,
      endpoint: "localhost:27017", connection: "mongodb://admin:admin@localhost:27017",),
    Service(
      id: "postgres", title: "PostgreSQL",
      subtitle: "postgres:16 · localhost:5432", symbol: "cylinder.split.1x2.fill", tint: .indigo,
      endpoint: "localhost:5432", connection: "postgresql://admin:admin@localhost:5432/postgres",),
    Service(
      id: "valkey", title: "Valkey",
      subtitle: "valkey:9 · localhost:6379 · UI on 8085", symbol: "key.fill", tint: .blue,
      endpoint: "localhost:6379", connection: "redis://admin:admin@localhost:6379",
      web: "http://localhost:8085",
      note: String(
        localized:
          "In the web UI, add a connection with host localhost, port 6379, username admin, password admin, and Use TLS turned off."
      )),
  ]

  nonisolated static let dockerBundleID = "com.docker.docker"
  /// The launcher and the window app have different ids; both mean "Docker is up".
  nonisolated static let dockerAppIDs = ["com.docker.docker", "com.electron.dockerdesktop"]
  @Published private(set) var dockerInstalled = false
  @Published private(set) var dockerRunning = false
  @Published private(set) var daemonReady = false
  /// container name -> running
  @Published private(set) var containers: [String: Bool] = [:]
  @Published private(set) var busy: Set<String> = []
  /// What a switch was just flipped to, shown right away; cleared when the real state is known.
  @Published private(set) var desired: [String: Bool] = [:]
  private var observers: [(NotificationCenter, NSObjectProtocol)] = []
  @Published var notice: String?
  private var timer: Timer?

  /// Everything Kitbag runs for Docker is shown in the app-wide terminal.
  func echo(_ text: String) { TerminalModel.shared.echo(text) }

  enum Phase { case installing, uninstalling, starting, stopping }

  /// What is happening to `id` ("docker", "mongo", "postgres", "valkey") right now, if anything.
  func phase(_ id: String) -> Phase? {
    if busy.contains("install-\(id)") { return .installing }
    if busy.contains("uninstall-\(id)") { return .uninstalling }
    if busy.contains(id) { return desired[id] == false ? .stopping : .starting }
    return nil
  }

  private func settled(_ id: String) -> Bool {
    let p = phase(id)
    return p != .installing && p != .uninstalling
  }

  /// Installed and not in the middle of installing/removing: safe to offer a switch for.
  var dockerReady: Bool { dockerInstalled && settled("docker") }

  func serviceReady(_ s: Service) -> Bool { dockerReady && isInstalled(s) && settled(s.id) }

  /// When Docker is stopped we can't ask it, so fall back to what we last saw.
  func isInstalled(_ s: Service) -> Bool {
    daemonReady ? containers[s.container] != nil : UserDefaults.standard.bool(forKey: "kitbag.svc.\(s.id)")
  }

  func isOn(_ id: String) -> Bool {
    if let d = desired[id] { return d }
    if id == "docker" { return daemonReady }
    return Self.services.first { $0.id == id }.map { containers[$0.container] == true } ?? false
  }

  /// Docker and every container exist, so there is nothing left to install.
  var fullyInstalled: Bool {
    dockerInstalled && Self.services.allSatisfy { containers[$0.container] != nil }
  }

  // MARK: State

  /// Re-sync on Docker launching/quitting, on wake from sleep and when Kitbag regains focus.
  func startObserving() {
    guard observers.isEmpty else { return }
    let ws = NSWorkspace.shared.notificationCenter
    let sync: @Sendable () -> Void = { [weak self] in Task { @MainActor in await self?.refresh() } }
    for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
      observers.append((ws, ws.addObserver(forName: name, object: nil, queue: .main) { note in
        let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
        if let id = app?.bundleIdentifier, ServicesModel.dockerAppIDs.contains(id) { sync() }
      }))
    }
    observers.append((ws, ws.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in sync() }))
    let nc = NotificationCenter.default
    observers.append((nc, nc.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in sync() }))
    sync()
  }

  func stopObserving() {
    observers.forEach { $0.0.removeObserver($0.1) }
    observers = []
  }

  func setPolling(_ on: Bool) {
    timer?.invalidate()
    timer = nil
    guard on else { return }
    Task { await refresh() }
    let t = Timer(timeInterval: 5, repeats: true) { [weak self] _ in
      Task { @MainActor in await self?.refresh() }
    }
    t.tolerance = 1.5
    RunLoop.main.add(t, forMode: .common)
    timer = t
  }

  private var dockerAppRunning: Bool {
    Self.dockerAppIDs.contains { !NSRunningApplication.runningApplications(withBundleIdentifier: $0).isEmpty }
  }

  /// The engine answering is the truth for "Docker is on"; the app process alone isn't enough.
  func refresh() async {
    let status = await Shell.work("docker status") { _ in dockerStatus() }
    dockerInstalled = status.installed
    daemonReady = status.containers != nil
    dockerRunning = daemonReady || dockerAppRunning
    containers = status.containers ?? [:]
    if daemonReady || !dockerInstalled {
      for s in Self.services {
        UserDefaults.standard.set(containers[s.container] != nil, forKey: "kitbag.svc.\(s.id)")
      }
    }
  }

  // MARK: Actions

  /// Opens the Docker Desktop window (the normal app), so Docker's own menu bar icon isn't needed.
  /// A running Docker is a menu bar agent that ignores a plain relaunch, so ask for its dashboard.
  func openDocker() {
    guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: Self.dockerBundleID),
      let dashboard = URL(string: "docker-desktop://dashboard/open")
    else { return }
    NSWorkspace.shared.open([dashboard], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration()) {
      [weak self] _, error in
      guard let message = error?.localizedDescription else { return }
      Task { @MainActor in self?.notice = message }
    }
  }

  func toggleDocker(_ on: Bool) {
    run("docker", desired: on) {
      if on {
        _ = await self.startDocker()
      } else {
        let stopped = await Shell.work("docker desktop stop", onOutput: { self.echo($0) }) {
          (try? runDocker(args: ["desktop", "stop"], listener: $0)) != nil
        }
        if stopped { return }
        Self.dockerAppIDs.forEach {
          NSRunningApplication.runningApplications(withBundleIdentifier: $0).forEach { $0.terminate() }
        }
      }
    }
  }

  func toggle(_ s: Service, _ on: Bool) {
    run(s.id, desired: on) {
      guard await self.startDocker() else { return }
      await self.service(s, on ? .start : .stop)
    }
  }

  var isBusy: Bool { !busy.isEmpty }

  func installDocker() {
    run("install-docker") { _ = await self.ensureDockerInstalled() }
  }

  func install(_ s: Service) {
    run("install-\(s.id)") {
      guard await self.ensureDockerInstalled(), await self.startDocker() else { return }
      await self.service(s, .install)
    }
  }

  func uninstall(_ s: Service) {
    let a = NSAlert()
    a.messageText = String(localized: "Remove \(s.title)?")
    a.informativeText = String(localized: "The container is removed. You can keep or delete its data.")
    a.alertStyle = .warning
    a.addButton(withTitle: String(localized: "Remove, keep data"))
    a.addButton(withTitle: String(localized: "Remove and delete data"))
    a.addButton(withTitle: String(localized: "Cancel"))
    NSApp.activate(ignoringOtherApps: true)
    let choice = a.runModal()
    guard choice != .alertThirdButtonReturn else { return }
    let deleteData = choice == .alertSecondButtonReturn
    run("uninstall-\(s.id)") {
      guard await self.startDocker() else { return }
      await self.service(s, .remove(withData: deleteData))
    }
  }

  func uninstallDocker() {
    guard Shell.confirm(
      String(localized: "Uninstall Docker Desktop?"),
      String(localized: "Docker Desktop is removed. Containers, images and volumes inside it, including MongoDB, PostgreSQL and Valkey data, may be lost."),
      action: String(localized: "Uninstall"))
    else { return }
    run("uninstall-docker") {
      Self.dockerAppIDs.forEach {
        NSRunningApplication.runningApplications(withBundleIdentifier: $0).forEach { $0.terminate() }
      }
      try? await Task.sleep(nanoseconds: 3_000_000_000)
      if let err = await Shell.brewUninstallCask("docker-desktop", onOutput: { self.echo($0) }) {
        self.notice = err
      } else {
        for s in Self.services { UserDefaults.standard.set(false, forKey: "kitbag.svc.\(s.id)") }
        self.dockerInstalled = false
        self.containers = [:]
        self.daemonReady = false
      }
    }
  }

  private func ensureDockerInstalled() async -> Bool {
    await refresh()
    if dockerInstalled { return true }
    if let err = await Shell.brewInstallCask("docker-desktop", onOutput: { [weak self] in self?.echo($0) }) {
      notice = err
      return false
    }
    await refresh()
    return dockerInstalled
  }

  private func run(_ key: String, desired want: Bool? = nil, _ work: @escaping () async -> Void) {
    guard busy.isEmpty else { return }  // one action at a time
    busy.insert(key)
    if let want { desired[key] = want }
    notice = nil
    Task {
      await work()
      await refresh()
      desired[key] = nil  // the real state is known now; a failed switch flips back
      busy.remove(key)
    }
  }

  /// Launches Docker Desktop, if needed, and waits for its engine. False if it never came up.
  /// It is opened like any other app, just without taking focus: Kitbag never hides its windows,
  /// so Docker's dashboard and menu bar icon behave the way Docker's own settings say.
  private func startDocker() async -> Bool {
    await refresh()
    if daemonReady { return true }
    guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: Self.dockerBundleID) else {
      notice = String(localized: "Docker isn't installed. Install it in Settings.")
      return false
    }
    if !dockerRunning {
      let c = NSWorkspace.OpenConfiguration()
      c.activates = false
      _ = try? await NSWorkspace.shared.openApplication(at: url, configuration: c)
    }
    for _ in 0..<60 {
      try? await Task.sleep(nanoseconds: 2_000_000_000)
      await refresh()
      if daemonReady { return true }
    }
    notice = String(localized: "Docker didn't start in time.")
    return false
  }

  /// Does it with Docker, showing what happens in the terminal and the reason if it can't.
  private func service(_ s: Service, _ action: ServiceAction) async {
    let folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
      .appendingPathComponent("Kitbag/docker", isDirectory: true).path
    let id = s.id
    notice = await Shell.work("docker \(id)", onOutput: { [weak self] in self?.echo($0) }) { listener in
      do {
        try backend { try runService(id: id, action: action, folder: folder, listener: listener) }
        return nil
      } catch { return error.localizedDescription }
    }
  }
}
