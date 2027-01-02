import Foundation
import KitbagCore

/// Whether Claude Code is installed and signed in, and the actions that fix it. Command output goes to
/// the terminal in Settings (⌘J).
@MainActor
final class ClaudeSetup: ObservableObject {
  @Published private(set) var checked = false
  @Published private(set) var installed = false
  @Published private(set) var version: String?
  @Published private(set) var auth: ClaudeAccount?
  @Published private(set) var busy: String?
  @Published var error: String?
  /// What Claude Code offers; remembered so the list is there at once next time.
  @Published private(set) var models = savedClaudeModels(saved: UserDefaults.standard.data(forKey: modelsKey))
  private static let modelsKey = "dictation.claudeModels"
  static let installCommand = "curl -fsSL https://claude.ai/install.sh | bash"

  var ready: Bool { installed && auth?.signedIn == true }

  /// How to start Claude Code for a chosen model, or nil when it isn't installed.
  func setup(model: String, effort: String, prompt: String) -> ClaudeLaunch? {
    claudePath().map {
      .init(
        cli: $0, model: findClaudeModel(models: models, id: model)?.id ?? model,
        effort: claudeEffort(models: models, id: model, saved: effort), prompt: prompt)
    }
  }

  func refresh() {
    Task { await check() }
  }

  private func check() async {
    let path = claudePath()
    installed = path != nil
    if let path {
      async let v = Shell.run(path, ["--version"], env: claudeEnvironment(), timeout: 6)
      async let m = Shell.work("claude models") { _ in fetchClaudeModels(cli: path) }
      async let a = Shell.run(path, ["auth", "status"], env: claudeEnvironment(), timeout: 8)
      let (versionResult, authResult, latest) = await (v, a, m)
      if let latest, latest != models {
        models = latest
        UserDefaults.standard.set(encodeClaudeModels(models: latest), forKey: Self.modelsKey)
      }
      version = versionResult.flatMap { $0.ok ? claudeVersion(output: $0.output) : nil }
      auth = authResult.map { claudeAccount(output: $0.output) }
    } else {
      version = nil
      auth = nil
    }
    checked = true
  }

  func install() {
    guard
      Shell.confirm(
        String(localized: "Install Claude Code?"),
        String(localized: "Kitbag will run:\n\(Self.installCommand)"),
        action: String(localized: "Install"))
    else { return }
    perform(String(localized: "Installing…"), command: Self.installCommand) {
      await Shell.run(
        "/bin/bash", ["-c", Self.installCommand], env: ["NONINTERACTIVE": "1"], timeout: 600,
        onOutput: $0)
    }
  }

  func update() { run(["update"], label: String(localized: "Updating…")) }

  func signIn() { run(["auth", "login"], label: String(localized: "Signing in…")) }

  private func run(_ args: [String], label: String) {
    guard let path = claudePath() else { return refresh() }
    perform(label, command: "claude " + args.joined(separator: " ")) {
      await Shell.run(path, args, env: claudeEnvironment(), timeout: 300, onOutput: $0)
    }
  }

  private func perform(
    _ label: String, command: String,
    _ work: @escaping (@escaping @MainActor @Sendable (String) -> Void) async -> Shell.Result?
  ) {
    guard busy == nil else { return }
    busy = label
    error = nil
    let terminal = TerminalModel.shared
    terminal.echo("$ \(command)\n")
    Task {
      let result = await work { terminal.echo($0) }
      if result?.ok != true {
        error = result?.output.split(whereSeparator: \.isNewline).last.map(String.init)
          ?? String(localized: "Couldn't run Claude Code.")
      }
      await check()
      busy = nil
    }
  }
}

extension ClaudeModel: Identifiable {}
