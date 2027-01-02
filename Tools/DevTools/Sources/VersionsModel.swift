import AppKit
import KitbagCore
import SwiftUI

/// nvm (Node.js) and pyenv (Python): install the manager, install/remove versions, pick the default.
@MainActor
final class VersionsModel: ObservableObject {
  enum Kind: String, CaseIterable, Identifiable {
    case node, python
    var id: String { rawValue }
    var title: String { self == .node ? "Node.js" : "Python" }
    var manager: String { self == .node ? "nvm" : "pyenv" }
    var symbol: String { self == .node ? "hexagon.fill" : "curlybraces" }
    var tint: Color { self == .node ? .green : .blue }
    var runtime: Runtime { self == .node ? .node : .python }
  }

  struct State {
    var installed = false
    var versions: [String] = []
    var defaultVersion: String?
    var available: [String] = []
  }

  @Published private(set) var states: [Kind: State] = [.node: State(), .python: State()]
  /// The thing happening right now ("node", "node:v20.1.0", …); one action at a time.
  @Published private(set) var busy: String?
  /// What's typed in each runtime's "install a version" field.
  @Published var drafts: [Kind: String] = [:]

  var isBusy: Bool { busy != nil }
  func state(_ k: Kind) -> State { states[k] ?? State() }

  private func echo(_ t: String) { TerminalModel.shared.echo(t) }
  private func fail(_ message: String) { Toast.shared.show(message, error: true) }
  private func succeed(_ message: String) { Toast.shared.show(message) }

  /// Runs nvm or pyenv (Rust/core/src/runtimes.rs); the output is mirrored to the terminal.
  private func manage(_ k: Kind, _ action: RuntimeAction) async -> Shell.Result? {
    let runtime = k.runtime
    return await Shell.work(k.manager, onOutput: { [weak self] in self?.echo($0) }) {
      runRuntimeAction(runtime: runtime, action: action, listener: $0)
    }
  }

  // MARK: State

  func refresh() async {
    for k in Kind.allCases {
      let runtime = k.runtime
      let now = await Shell.work("\(k.manager) versions") { _ in runtimeState(runtime: runtime) }
      guard now.installed else { states[k] = State(); continue }
      // Only these fields: `available` may have been loaded while the commands above ran.
      var s = state(k)
      s.installed = true
      if let versions = now.versions { s.versions = versions }
      if now.defaultKnown { s.defaultVersion = now.defaultVersion }
      states[k] = s
    }
  }

  /// Fetches the list of versions that can be installed (a network call, so only on demand).
  func loadAvailable(_ k: Kind) {
    guard state(k).installed, state(k).available.isEmpty, busy == nil else { return }
    let runtime = k.runtime
    Task {
      guard let found = await Shell.work("\(k.manager) list", { _ in availableRuntimes(runtime: runtime) }) else { return }
      states[k]?.available = found
    }
  }

  // MARK: Actions
  // Progress and output go to the terminal; the outcome is a toast.

  func installManager(_ k: Kind) {
    run(k.rawValue) {
      if await self.manage(k, .installManager)?.ok == true {
        self.succeed(String(localized: "\(k.manager) installed and set up in ~/.zshrc. Open a new terminal to use it."))
      } else {
        self.fail(String(localized: "Couldn't install \(k.manager). See the terminal for details."))
      }
    }
  }

  func uninstallManager(_ k: Kind) {
    guard Shell.confirm(
      String(localized: "Uninstall \(k.manager)?"),
      String(localized: "\(k.manager) and every \(k.title) version it installed are removed."),
      action: String(localized: "Uninstall"))
    else { return }
    run(k.rawValue) {
      if await self.manage(k, .removeManager)?.ok == true {
        self.succeed(String(localized: "\(k.manager) uninstalled"))
      } else {
        self.fail(String(localized: "Couldn't remove all of \(k.manager). See the terminal for details."))
      }
    }
  }

  /// Installs `version` (typed or picked) and, if asked or if nothing is the default yet, makes it
  /// the default. A malformed or non-existent version is reported as an error.
  func install(_ k: Kind, version raw: String, makeDefault: Bool = false) {
    var version = raw.trimmingCharacters(in: .whitespaces)
    if k == .node, version.lowercased() == "latest" { version = "node" }
    // "node" and a leading "v" are nvm's; pyenv would fail on them after a long wait.
    let valid = k == .node
      ? version == "node" || isRuntimeVersion(text: version) : isRuntimeVersion(text: version) && !version.hasPrefix("v")
    guard valid else {
      fail(String(localized: "\"\(version)\" isn't a valid version. Use a number like 20.11.0 or 3.12.4."))
      return
    }
    if hasRuntime(installed: state(k).versions, version: version) {
      fail(String(localized: "\(k.title) \(version) is already installed."))
      return
    }
    run("\(k.rawValue):\(version)") {
      let r = await self.manage(k, .install(version: version))
      guard r?.ok == true else {
        self.fail(Self.failureReason(r?.output, k: k, version: version))
        return
      }
      await self.refresh()
      var wasDefault = false
      if makeDefault || self.state(k).defaultVersion == nil {
        wasDefault = await self.applyDefault(
          k, matchingRuntime(installed: self.state(k).versions, typed: version) ?? version)
      }
      let name = version == "node" ? String(localized: "the latest release") : version
      self.succeed(String(localized: "\(k.title) \(name) installed") + (wasDefault ? String(localized: " and set as default") : ""))
    }
  }

  /// A readable reason from the manager's output, e.g. "version not found".
  static func failureReason(_ output: String?, k: Kind, version: String) -> String {
    if isUnknownRuntime(output: output ?? "") {
      return String(localized: "\(k.title) \(version) doesn't exist. Check the version number.")
    }
    return String(localized: "Couldn't install \(k.title) \(version). See the terminal for details.")
  }

  func setDefault(_ k: Kind, _ version: String) {
    guard isRuntimeVersion(text: version) else { return }
    run("\(k.rawValue):\(version)") {
      if await self.applyDefault(k, version) {
        self.succeed(String(localized: "\(k.title) \(version) is now the default"))
      }
    }
  }

  func remove(_ k: Kind, _ version: String) {
    guard isRuntimeVersion(text: version) else { return }
    guard Shell.confirm(
      String(localized: "Remove \(k.title) \(version)?"), String(localized: "This version is deleted."),
      action: String(localized: "Remove"))
    else { return }
    run("\(k.rawValue):\(version)") {
      if await self.manage(k, .remove(version: version))?.ok == true {
        self.succeed(String(localized: "\(k.title) \(version) removed"))
      } else {
        self.fail(String(localized: "Couldn't remove \(version). See the terminal for details."))
      }
    }
  }

  @discardableResult
  private func applyDefault(_ k: Kind, _ version: String) async -> Bool {
    let ok = await manage(k, .makeDefault(version: version))?.ok == true
    if !ok { fail(String(localized: "Couldn't set the default. See the terminal for details.")) }
    return ok
  }

  private func run(_ key: String, _ work: @escaping () async -> Void) {
    guard busy == nil else { return }
    busy = key
    Task {
      await work()
      await refresh()
      busy = nil
    }
  }

}
