import AppKit
import KitbagCore

/// One script run and the terminal showing it: one tab. The output stays after the script ends.
@MainActor
final class RunSession: ObservableObject, Identifiable {
  /// The tab's number among the runs of its script.
  let number: Int
  @Published private(set) var running = false
  /// True once there is nothing left to run, so the tab can be used again.
  @Published private(set) var finished = false
  @Published private(set) var outcome: ScriptOutcome?
  let terminal: ScriptTerminalView
  private let plan: ScriptPlan
  private var started = false
  private var cancelled = false
  var onChange: (() -> Void)?

  init(plan: ScriptPlan, number: Int = 1) {
    self.number = number
    self.plan = plan
    terminal = ScriptTerminalView(frame: NSRect(x: 0, y: 0, width: 640, height: 280))
    terminal.onExit = { [weak self] status in self?.ended(status) }
  }

  /// Called once the terminal is on screen, so the script sees the real window width.
  func startIfNeeded() {
    guard !started, !cancelled else { return }
    started = true
    terminal.feed(text: "\u{1b}[2m$ \(plan.display)\u{1b}[0m\r\n")
    running = terminal.terminal.start(plan: plan)
    if !running {
      finished = true
      terminal.feed(text: "\(String(localized: "Couldn't start the script."))\r\n")
    }
    onChange?()
  }

  /// Like pressing Control-C, then more firmly if the script ignores it.
  func stop() { terminal.terminal.interrupt() }

  /// Ends the script when its tab is closed or Script Runner is switched off.
  func kill() {
    cancelled = true  // a tab closed before its script started must not start it
    terminal.terminal.close()
  }

  private func ended(_ result: ScriptOutcome) {
    running = false
    finished = true
    outcome = result
    terminal.feed(text: "\r\n\u{1b}[\(result.succeeded ? "32" : "33")m[\(result.summary)]\u{1b}[0m\r\n")
    // Hide the cursor: nothing is reading the keyboard any more.
    terminal.feed(text: "\u{1b}[?25l")
    onChange?()
  }
}

extension ScriptOutcome {
  var succeeded: Bool { self == .exited(code: 0) }

  var summary: String {
    switch self {
    case .exited(0): return String(localized: "Finished")
    case .exited(let code): return String(localized: "Exited with code \(Int(code))")
    case .signalled: return String(localized: "Stopped")
    }
  }
}
