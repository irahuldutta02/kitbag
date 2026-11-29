import AppKit
import SwiftTerm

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
    if running {
      terminal.watchForExit()
    } else {
      finished = true
      terminal.feed(text: "\(String(localized: "Couldn't start the script."))\r\n")
    }
    onChange?()
  }

  private var processGroup: pid_t? {
    let pid = terminal.process.shellPid
    return running && pid > 0 ? pid : nil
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

/// SwiftTerm's terminal with a pseudo-terminal behind it, plus file drops.
final class ScriptTerminalView: LocalProcessTerminalView {
  var onExit: (@MainActor (Int32?) -> Void)?
  private var lastOutput = Date.distantPast
  private(set) var hasExited = false

  override init(frame: CGRect) {
    super.init(frame: frame)
    registerForDraggedTypes([.fileURL])
    font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
    nativeBackgroundColor = NSColor(white: 0.09, alpha: 1)
    nativeForegroundColor = NSColor(white: 0.92, alpha: 1)
    caretColor = .controlAccentColor
  }

  required init?(coder: NSCoder) { fatalError() }

  override func dataReceived(slice: ArraySlice<UInt8>) {
    lastOutput = Date()
    super.dataReceived(slice: slice)
  }

  /// SwiftTerm drops its own exit notice when the terminal closes before the process is collected,
  /// so the process is watched here too; whichever notices first reports it. The timer keeps this
  /// view alive until then, so a script is always collected, even after its output is cleared.
  func watchForExit() {
    let pid = process.shellPid
    Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { timer in
      MainActor.assumeIsolated {
        guard !self.hasExited else { return timer.invalidate() }
        var status: Int32 = 0
        if waitpid(pid, &status, WNOHANG) == pid {
          timer.invalidate()
          self.exited(status)
        }
      }
    }
  }

  override func processTerminated(_ source: LocalProcess, exitCode: Int32?) {
    super.processTerminated(source, exitCode: exitCode)
    exited(exitCode)
  }

  private func exited(_ status: Int32?) {
    guard !hasExited else { return }
    hasExited = true
    reportExit(status, since: Date())
  }

  /// The exit can arrive before the last of the output, so wait for it to go quiet (a second at most).
  private func reportExit(_ status: Int32?, since: Date) {
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
      guard let self else { return }
      if Date().timeIntervalSince(self.lastOutput) < 0.1, Date().timeIntervalSince(since) < 1 {
        return self.reportExit(status, since: since)
      }
      MainActor.assumeIsolated { self.onExit?(status) }
    }
  }

  override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation { .copy }

  override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
    let urls = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self]) as? [URL] ?? []
    guard !urls.isEmpty else { return false }
    send(txt: urls.map { ScriptLaunch.escapedForTyping($0.path) }.joined(separator: " "))
    window?.makeFirstResponder(self)
    return true
  }
}
