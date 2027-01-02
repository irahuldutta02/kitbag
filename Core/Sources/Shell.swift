import AppKit
import Foundation

/// Runs other programs off the main thread, optionally streaming their output as it arrives. The work
/// is done in Rust/core/src/shell.rs.
public enum Shell {
  public typealias Result = CommandResult
  public typealias OutputHandler = @MainActor @Sendable (String) -> Void

  /// Passes on what a program or model writes, on the main thread and in order.
  public final class Listener: OutputListener {
    private let hear: OutputHandler
    public init(_ hear: @escaping OutputHandler) { self.hear = hear }
    public func output(text: String) {
      DispatchQueue.main.async { [hear] in MainActor.assumeIsolated { hear(text) } }
    }
  }

  /// Runs Rust work that takes a while on a background thread. Its output goes to `onOutput`.
  public static func work<T: Sendable>(
    _ label: String, onOutput: OutputHandler? = nil, _ body: @escaping @Sendable (OutputListener?) -> T
  ) async -> T {
    Diagnostics.event("shell.start", label)
    let began = Date()
    defer { Diagnostics.event("shell.end", "\(label) (\(String(format: "%.1f", Date().timeIntervalSince(began)))s)") }
    let listener = onOutput.map(Listener.init)
    return await withCheckedContinuation { cont in
      DispatchQueue.global().async { cont.resume(returning: body(listener)) }
    }
  }

  /// nil if the program couldn't be started. `cancellable: true` ends it when the calling task is
  /// cancelled; pass a `handle` to stop it yourself.
  public static func run(
    _ path: String, _ args: [String], env: [String: String] = [:], input: CommandInput = .nothing,
    timeout: TimeInterval? = nil, cancellable: Bool = false, handle: ProgramRun = ProgramRun(),
    onOutput: OutputHandler? = nil
  ) async -> Result? {
    let label = (path as NSString).lastPathComponent + " " + args.prefix(3).joined(separator: " ")
    return await withTaskCancellationHandler {
      await work(label, onOutput: onOutput) {
        handle.run(path: path, args: args, env: env, input: input, timeout: timeout, listener: $0)
      }
    } onCancel: { if cancellable { handle.stop() } }
  }

  public static var brewPath: String? { KitbagRust.brewPath() }

  /// `brew install|uninstall --cask <cask>`. Returns an error message, or nil on success.
  private static func brewCask(install: Bool, _ cask: String, onOutput: OutputHandler?) async -> String? {
    let outcome = await work("brew cask \(cask)", onOutput: onOutput) {
      KitbagRust.brewCask(install: install, cask: cask, listener: $0)
    }
    switch outcome {
    case .done: return nil
    case .noBrew: return String(localized: "Homebrew isn't installed (brew.sh).")
    case .blocked:
      let pane = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AppBundles")!
      await MainActor.run { _ = NSWorkspace.shared.open(pane) }
      return String(localized: "macOS blocked the install. Turn on Kitbag in the App Management list that just opened (System Settings ▸ Privacy & Security), then try again.")
    case .failed(let message): return message
    }
  }

  public static func brewInstallCask(_ cask: String, onOutput: OutputHandler? = nil) async -> String? {
    await brewCask(install: true, cask, onOutput: onOutput)
  }

  public static func brewUninstallCask(_ cask: String, onOutput: OutputHandler? = nil) async -> String? {
    await brewCask(install: false, cask, onOutput: onOutput)
  }

  /// Asks before something destructive. Returns true if the person chose the action.
  @MainActor public static func confirm(_ title: String, _ message: String, action: String) -> Bool {
    let a = NSAlert()
    a.messageText = title
    a.informativeText = message
    a.alertStyle = .warning
    a.addButton(withTitle: action)
    a.addButton(withTitle: String(localized: "Cancel"))
    a.window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]  // opens where you are
    NSApp.activate(ignoringOtherApps: true)
    return a.runModal() == .alertFirstButtonReturn
  }
}

extension CommandResult {
  public var ok: Bool { status == 0 }
}
