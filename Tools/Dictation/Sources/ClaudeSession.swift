import Foundation

/// One question to Claude Code. The program is started first and asked later: it needs a second or so
/// to get going, which can pass while the person is still talking or typing.
final class ClaudeSession: @unchecked Sendable {
  struct Setup: Equatable {
    var cli: String
    var model: String
    var effort: String
    var prompt: String

    var arguments: [String] {
      (effort.isEmpty ? [] : ["--effort", effort]) + [
        "-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
        "--include-partial-messages", "--model", model,
        // No tools of any kind: what is on screen must never be able to make something happen.
        "--tools", "", "--strict-mcp-config", "--disable-slash-commands", "--setting-sources", "",
        "--no-session-persistence", "--system-prompt", prompt,
      ]
    }
  }

  let setup: Setup
  private let process = Process()
  private let input = Pipe()
  private let output = Pipe()

  init(_ setup: Setup) throws {
    self.setup = setup
    process.executableURL = URL(fileURLWithPath: setup.cli)
    process.arguments = setup.arguments
    process.currentDirectoryURL = FileManager.default.temporaryDirectory  // no project files or CLAUDE.md
    process.environment = ProcessInfo.processInfo.environment.merging(ClaudeCLI.environment) { $1 }
    process.standardInput = input
    process.standardOutput = output
    process.standardError = FileHandle.nullDevice
    signal(SIGPIPE, SIG_IGN)  // if claude exits early, that must be an error here and not a signal
    do { try process.run() } catch {
      throw ClaudeCLI.RefineError.failed(String(localized: "Couldn't start Claude Code."))
    }
  }

  deinit { stop() }

  var isRunning: Bool { process.isRunning }

  func stop() {
    if process.isRunning { process.terminate() }
  }

  /// One line of stream-json input.
  static func message(_ content: [[String: Any]]) throws -> Data {
    var data = try JSONSerialization.data(withJSONObject: [
      "type": "user", "message": ["role": "user", "content": content],
    ])
    data.append(0x0A)
    return data
  }

  enum Event: Equatable {
    case delta(String)
    case result
  }

  /// Reads one line of `--output-format stream-json`; most lines are of no interest.
  static func parse(_ line: Data) -> Event? {
    guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { return nil }
    if obj["type"] as? String == "result" { return .result }
    guard obj["type"] as? String == "stream_event", let event = obj["event"] as? [String: Any],
      let delta = event["delta"] as? [String: Any], delta["type"] as? String == "text_delta",
      let text = delta["text"] as? String
    else { return nil }
    return .delta(text)
  }

  /// Asks, and returns the final line, which holds the answer and what it cost. Nil when Claude Code
  /// ended without one. Can be used once.
  func ask(
    _ message: Data, timeout: TimeInterval, onDelta: (@MainActor (String) -> Void)? = nil
  ) async throws -> Data? {
    let killer = DispatchWorkItem { [weak self] in self?.stop() }
    DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)
    defer {
      killer.cancel()
      stop()
    }
    return try await withTaskCancellationHandler {
      // A screenshot is bigger than the pipe's buffer, so it is written off this task.
      DispatchQueue.global().async { [input] in
        try? input.fileHandleForWriting.write(contentsOf: message)
        try? input.fileHandleForWriting.close()
      }
      var result: Data?
      for try await line in output.fileHandleForReading.bytes.lines {
        let data = Data(line.utf8)
        switch Self.parse(data) {
        case .delta(let text): await onDelta?(text)
        case .result: result = data
        case nil: break
        }
        if result != nil { break }  // don't wait for the program to close down
      }
      try Task.checkCancellation()
      return result
    } onCancel: {
      stop()
    }
  }
}

/// Keeps one Claude Code started and waiting while a question is on its way.
@MainActor
final class ClaudeStarter {
  private var waiting: ClaudeSession?

  func prepare(_ setup: ClaudeSession.Setup) {
    if let waiting, waiting.setup == setup, waiting.isRunning { return }
    drop()
    waiting = try? ClaudeSession(setup)
  }

  func drop() {
    waiting?.stop()
    waiting = nil
  }

  /// Asks the one that is waiting, or a new one if that doesn't fit or has died.
  func ask(
    _ setup: ClaudeSession.Setup, _ message: Data, timeout: TimeInterval,
    onDelta: (@MainActor (String) -> Void)? = nil
  ) async throws -> Data {
    prepare(setup)
    let early = waiting
    waiting = nil
    if let early, let result = try await early.ask(message, timeout: timeout, onDelta: onDelta) { return result }
    try Task.checkCancellation()
    throw ClaudeCLI.RefineError.failed(String(localized: "Claude Code didn't answer."))
  }
}
