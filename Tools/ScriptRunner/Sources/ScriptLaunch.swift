import Foundation

/// How a script is started: the same way you would type it in Terminal, through your login shell, so
/// nvm, pyenv and Homebrew are found exactly as they are there.
enum ScriptLaunch {
  struct Plan: Equatable {
    let shell: String
    let arguments: [String]
    let directory: String
    /// The command as you would type it, shown at the top of the terminal.
    let display: String
  }

  static func quote(_ s: String) -> String {
    "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
  }

  /// The interpreter named on a script's "#!" line, e.g. ["/usr/bin/env", "python3"].
  static func shebang(_ text: String) -> [String]? {
    guard text.hasPrefix("#!") else { return nil }
    let line = text.dropFirst(2).prefix { !$0.isNewline }
    let parts = line.split(whereSeparator: \.isWhitespace).map(String.init)
    return parts.isEmpty ? nil : parts
  }

  /// zsh and bash are used as they are; other shells don't understand the same command line.
  static func shell(preferred: String?) -> String {
    if let preferred, ["zsh", "bash"].contains((preferred as NSString).lastPathComponent),
      FileManager.default.isExecutableFile(atPath: preferred)
    {
      return preferred
    }
    return "/bin/zsh"
  }

  /// `arguments` is typed text that the shell splits, so quotes work as they do in Terminal.
  static func plan(
    script: URL, language: ScriptLanguage, source: String, arguments: String,
    preferredShell: String? = ProcessInfo.processInfo.environment["SHELL"]
  ) -> Plan {
    let interpreter = shebang(source) ?? [language.interpreter]
    let extra = arguments.trimmingCharacters(in: .whitespacesAndNewlines)
    var command = "exec " + (interpreter + [script.path]).map(quote).joined(separator: " ")
    if !extra.isEmpty { command += " " + extra }
    let name = (interpreter.last.map { ($0 as NSString).lastPathComponent }) ?? language.interpreter
    var display = "\(name) \(script.lastPathComponent)"
    if !extra.isEmpty { display += " " + extra }
    return Plan(
      shell: shell(preferred: preferredShell), arguments: ["-l", "-i", "-c", command],
      directory: script.deletingLastPathComponent().path, display: display)
  }

  /// Apps started from Finder have no terminal settings, so they are filled in here.
  static func environment(
    base: [String: String] = ProcessInfo.processInfo.environment, shell: String
  ) -> [String] {
    var env = base
    env["TERM"] = "xterm-256color"
    env["COLORTERM"] = "truecolor"
    env["TERM_PROGRAM"] = "Kitbag"
    env["SHELL"] = shell
    if env["LANG"] == nil { env["LANG"] = "en_US.UTF-8" }
    return env.map { "\($0.key)=\($0.value)" }
  }

  enum Outcome: Equatable {
    case exited(Int32)
    case signalled(Int32)

    /// Decodes the status word `waitpid` returns.
    init(waitStatus: Int32) {
      let signal = waitStatus & 0x7f
      self = signal == 0 ? .exited((waitStatus >> 8) & 0xff) : .signalled(signal)
    }

    var succeeded: Bool { self == .exited(0) }

    var summary: String {
      switch self {
      case .exited(0): return String(localized: "Finished")
      case .exited(let code): return String(localized: "Exited with code \(Int(code))")
      case .signalled: return String(localized: "Stopped")
      }
    }
  }

  /// A path typed into the terminal when a file is dropped on it, escaped like Terminal does.
  static func escapedForTyping(_ path: String) -> String {
    // A newline or other control character can't be backslash-escaped (it would run the line), so
    // such a name is written in the shell's $'...' form instead.
    if path.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) {
      var out = "$'"
      for u in path.unicodeScalars {
        switch u {
        case "\\": out += "\\\\"
        case "'": out += "\\'"
        case "\n": out += "\\n"
        case "\r": out += "\\r"
        case "\t": out += "\\t"
        default:
          if u.value < 0x20 || u.value == 0x7F { out += String(format: "\\x%02x", u.value) } else { out.unicodeScalars.append(u) }
        }
      }
      return out + "'"
    }
    let special = Set(" \t\\\"'`$&|;<>()[]{}*?!#~^")
    return path.reduce(into: "") { out, c in
      if special.contains(c) { out.append("\\") }
      out.append(c)
    }
  }
}
