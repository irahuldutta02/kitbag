import Foundation
import Testing

@testable import ScriptRunner

@Suite struct ScriptLibraryTests {
  private func folder() throws -> URL {
    let url = FileManager.default.temporaryDirectory
      .appendingPathComponent("kitbag-scripts-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
  }

  @Test func listsScriptsAndSkipsDependencies() throws {
    let root = try folder()
    defer { try? FileManager.default.removeItem(at: root) }
    for path in ["b.js", "a.py", "tools/c.mjs", "notes.txt", ".hidden.py", "node_modules/x/i.js"] {
      let url = root.appendingPathComponent(path)
      try FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      try Data().write(to: url)
    }
    #expect(ScriptLibrary.scan(root).map(\.relativePath) == ["a.py", "b.js", "tools/c.mjs"])
  }

  @Test func savingKeepsPermissionsAndLinks() throws {
    let root = try folder()
    defer { try? FileManager.default.removeItem(at: root) }
    let real = root.appendingPathComponent("real.py")
    let link = root.appendingPathComponent("link.py")
    try Data("old".utf8).write(to: real)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: real.path)
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
    try ScriptLibrary.write("new", to: link)
    #expect(try ScriptLibrary.read(real) == "new")
    #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path) == real.path)
    let mode = try FileManager.default.attributesOfItem(atPath: real.path)[.posixPermissions]
    #expect((mode as? NSNumber)?.intValue == 0o755)
  }

  @Test func newScriptsNeverOverwrite() throws {
    let root = try folder()
    defer { try? FileManager.default.removeItem(at: root) }
    let url = try ScriptLibrary.create(name: "hello", language: .python, in: root)
    #expect(url.lastPathComponent == "hello.py")
    #expect(throws: (any Error).self) {
      try ScriptLibrary.create(name: "hello.py", language: .python, in: root)
    }
  }

  @Test func fileNames() {
    #expect(ScriptLibrary.fileName(" a ", language: .javascript) == "a.js")
    #expect(ScriptLibrary.fileName("a.mjs", language: .python) == "a.mjs")
    #expect(ScriptLibrary.fileName("v1.2", language: .python) == "v1.2.py")
    #expect(ScriptLibrary.fileName("../a", language: .python) == nil)
    #expect(ScriptLibrary.fileName("  ", language: .python) == nil)
  }
}

@Suite struct ScriptLaunchTests {
  private let script = URL(fileURLWithPath: "/tmp/my scripts/it's.py")

  @Test func runsThroughTheLoginShellInTheScriptsFolder() {
    let plan = ScriptLaunch.plan(
      script: script, language: .python, source: "print(1)", arguments: " --fast ",
      preferredShell: "/bin/zsh")
    #expect(plan.shell == "/bin/zsh")
    #expect(
      plan.arguments
        == ["-l", "-i", "-c", #"exec 'python3' '/tmp/my scripts/it'\''s.py' --fast"#])
    #expect(plan.directory == "/tmp/my scripts")
    #expect(plan.display == "python3 it's.py --fast")
  }

  @Test func shebangChoosesTheInterpreter() {
    #expect(ScriptLaunch.shebang("#!/usr/bin/env python3\r\nx") == ["/usr/bin/env", "python3"])
    #expect(ScriptLaunch.shebang("print()") == nil)
    #expect(ScriptLaunch.shebang("#!\n") == nil)
  }

  @Test func unsupportedShellFallsBackToZsh() {
    #expect(ScriptLaunch.shell(preferred: "/opt/homebrew/bin/fish") == "/bin/zsh")
    #expect(ScriptLaunch.shell(preferred: "/bin/bash") == "/bin/bash")
  }

  @Test func exitStatus() {
    #expect(ScriptLaunch.Outcome(waitStatus: 0) == .exited(0))
    #expect(ScriptLaunch.Outcome(waitStatus: 130 << 8) == .exited(130))
    #expect(ScriptLaunch.Outcome(waitStatus: 9) == .signalled(9))
  }

  @Test func droppedPathsAreEscaped() {
    #expect(ScriptLaunch.escapedForTyping("/a b/(c).mp4") == #"/a\ b/\(c\).mp4"#)
  }
}

@Suite struct EditorTests {
  @Test func autoIndent() {
    #expect(Indenter.indentation(after: "  if x:", unit: "    ") == "      ")
    #expect(Indenter.indentation(after: "    pass", unit: "    ") == "    ")
    #expect(Indenter.outdent("    a\n  b\nc", unit: "    ") == "a\nb\nc")
    #expect(Indenter.indent("a\n\nb", unit: "  ") == "  a\n\n  b")
  }

  @Test func commentMarkInsideStringIsNotAComment() {
    let kinds = Syntax.tokens(##"x = "#no" # yes"##, language: .python).map(\.1)
    #expect(kinds == [.string, .comment])
  }
}

/// Starts real processes in the terminal, as the window does.
@MainActor @Suite(.serialized) struct RunSessionTests {
  private func session(_ source: String, name: String = "s.py") throws -> RunSession {
    let dir = FileManager.default.temporaryDirectory
      .appendingPathComponent("kitbag-run-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let url = dir.appendingPathComponent(name)
    try source.write(to: url, atomically: true, encoding: .utf8)
    let language = ScriptLanguage(fileExtension: url.pathExtension)!
    return RunSession(
      plan: ScriptLaunch.plan(script: url, language: language, source: source, arguments: ""))
  }

  private func output(_ s: RunSession) -> String {
    String(decoding: s.terminal.getTerminal().getBufferAsData(), as: UTF8.self)
  }

  private func wait(_ what: () -> Bool) async -> Bool {
    for _ in 0..<300 {
      if what() { return true }
      try? await Task.sleep(nanoseconds: 50_000_000)
    }
    return false
  }

  @Test func answersAPromptAndReportsSuccess() async throws {
    let s = try session(
      """
      import sys, termios
      name = input("Name? ")
      termios.tcgetattr(sys.stdin.fileno())
      print("hello", name, sys.stdout.isatty())
      """)
    s.startIfNeeded()
    #expect(await wait { output(s).contains("Name?") })
    s.terminal.send(txt: "kit\r")
    #expect(await wait { s.outcome != nil })
    #expect(output(s).contains("hello kit True"))
    #expect(s.outcome == .exited(0))
    #expect(!s.running)
  }

  @Test func stopInterruptsTheScript() async throws {
    let s = try session(
      """
      import time, sys
      try:
          print("ready", flush=True)
          time.sleep(60)
      except KeyboardInterrupt:
          print("cancelled")
          sys.exit(130)
      """)
    s.startIfNeeded()
    #expect(await wait { output(s).contains("ready") })
    s.stop()
    #expect(await wait { s.outcome != nil })
    #expect(output(s).contains("cancelled"))
    #expect(s.outcome == .exited(130))
  }

  @Test func keepsAllOutputOfAQuickScript() async throws {
    let s = try session("for i in range(2000): print('line', i)\nprint('the end')")
    s.startIfNeeded()
    #expect(await wait { s.outcome != nil })
    #expect(output(s).contains("the end"))
  }

  @Test func runsOneScriptInSeveralTabs() async throws {
    let dir = FileManager.default.temporaryDirectory
      .appendingPathComponent("kitbag-tabs-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    try "print('got', input('Name? '))".write(
      to: dir.appendingPathComponent("ask.py"), atomically: true, encoding: .utf8)
    let suite = "kitbag-tabs-\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set(dir.path, forKey: "kitbag.scripts.folder")
    let model = ScriptRunnerModel(defaults: defaults)
    defer { model.shutDown() }
    model.refresh()
    let script = try #require(model.selected)

    model.run()
    let first = try #require(model.session)
    model.run()  // the tab is busy, so nothing changes
    #expect(model.session === first)
    first.startIfNeeded()
    model.runInNewTab()
    let second = try #require(model.session)
    second.startIfNeeded()
    #expect(model.currentTabs.sessions.map(\.number) == [1, 2])
    #expect(model.runningCount(script) == 2)

    // Each tab has its own input and ends on its own.
    #expect(await wait { output(second).contains("Name?") })
    second.terminal.send(txt: "two\r")
    #expect(await wait { second.finished })
    #expect(output(second).contains("got two"))
    #expect(first.running)
    #expect(!output(first).contains("got"))

    // Run reuses a finished tab.
    model.run()
    #expect(model.session !== second)
    #expect(model.currentTabs.sessions.map(\.number) == [1, 2])

    // A tab closed before its script started never starts it.
    let unstarted = try #require(model.session)
    model.closeTab(unstarted)
    unstarted.startIfNeeded()
    #expect(!unstarted.running)
    #expect(model.session === first)
  }

  @Test func showingATabAgainKeepsItsText() async throws {
    let s = try session("input()")
    defer { s.kill() }
    func show() -> TerminalContainer {
      let container = TerminalContainer(session: s)
      // As SwiftUI does it: empty first, then the real size.
      #expect(s.terminal.frame.width >= 100)
      container.setFrameSize(NSSize(width: 600, height: 260))
      return container
    }
    let first = show()
    s.terminal.feed(text: "File name [video.mp4]: \r\n")
    let columns = s.terminal.getTerminal().cols
    let second = show()
    first.setFrameSize(.zero)
    #expect(s.terminal.superview === second)
    #expect(s.terminal.getTerminal().cols == columns)
    #expect(output(s).contains("File name [video.mp4]:"))
  }

  @Test func closingATabSelectsItsNeighbour() {
    let plan = ScriptLaunch.plan(
      script: URL(fileURLWithPath: "/tmp/a.py"), language: .python, source: "", arguments: "")
    var tabs = ScriptTabs()
    for n in 1...3 { tabs.add(RunSession(plan: plan, number: n)) }
    tabs.selected = 1
    tabs.remove(at: 0)
    #expect(tabs.current?.number == 2)
    tabs.remove(at: 1)
    #expect(tabs.current?.number == 2)
    tabs.remove(at: 0)
    #expect(tabs.current == nil)
    #expect(tabs.nextNumber == 1)
  }

  @Test func runsJavaScript() async throws {
    let s = try session("console.log('js', process.stdout.isTTY)", name: "s.js")
    s.startIfNeeded()
    #expect(await wait { s.outcome != nil })
    #expect(output(s).contains("js true"))
  }
}
