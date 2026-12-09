import AppKit

/// One script run and the terminal showing it: one tab. The output stays after the script ends.
@MainActor
final class RunSession: ObservableObject, Identifiable {
  /// The tab's number among the runs of its script.
  let number: Int
  @Published private(set) var running = false
  /// True once there is nothing left to run, so the tab can be used again.
  @Published private(set) var finished = false
  @Published private(set) var outcome: ScriptLaunch.Outcome?
  let terminal: ScriptTerminalView
  private let plan: ScriptLaunch.Plan
  private var started = false
  private var cancelled = false
  private var stopTask: Task<Void, Never>?
  var onChange: (() -> Void)?

  init(plan: ScriptLaunch.Plan, number: Int = 1) {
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
    terminal.startProcess(
      executable: plan.shell, args: plan.arguments,
      environment: ScriptLaunch.environment(shell: plan.shell), currentDirectory: plan.directory)
    running = terminal.process.running
    if !running {
      finished = true
      terminal.feed(text: "\(String(localized: "Couldn't start the script."))\r\n")
    }
    onChange?()
  }

  private var processGroup: pid_t? {
    let pid = terminal.process.shellPid
    return running && pid > 0 && terminal.process.running && !terminal.hasExited ? pid : nil
  }

  /// Like pressing Control-C, then more firmly if the script ignores it.
  func stop() {
    guard processGroup != nil, stopTask == nil else { return }
    signal(SIGINT)
    stopTask = Task { [weak self] in
      for next in [SIGTERM, SIGKILL] {
        try? await Task.sleep(nanoseconds: 2_000_000_000)
        guard !Task.isCancelled else { return }
        self?.signal(next)
      }
    }
  }

  /// Ends the script when its tab is closed or Script Runner is switched off.
  func kill() {
    cancelled = true  // a tab closed before its script started must not start it
    stopTask?.cancel()
    guard let group = processGroup else { return }
    killpg(group, SIGHUP)
    killpg(group, SIGTERM)
    DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [terminal] in
      MainActor.assumeIsolated { if !terminal.hasExited { _ = killpg(group, SIGKILL) } }
    }
  }

  private func signal(_ value: Int32) {
    if let group = processGroup { killpg(group, value) }
  }

  private func ended(_ status: Int32?) {
    stopTask?.cancel()
    stopTask = nil
    running = false
    finished = true
    let result = status.map(ScriptLaunch.Outcome.init(waitStatus:))
    outcome = result
    let color = result?.succeeded == true ? "32" : "33"
    let text = result?.summary ?? String(localized: "Finished")
    terminal.feed(text: "\r\n\u{1b}[\(color)m[\(text)]\u{1b}[0m\r\n")
    // Hide the cursor: nothing is reading the keyboard any more.
    terminal.feed(text: "\u{1b}[?25l")
    onChange?()
  }
}
