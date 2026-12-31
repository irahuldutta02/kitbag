import Foundation

/// A model Claude Code offers.
struct ClaudeModel: Codable, Equatable, Identifiable {
  var id: String
  var name: String
  /// Effort levels it accepts, lowest first. Empty when it has none.
  var efforts: [String]

  /// Shown until Claude Code has answered for the first time.
  static let builtIn: [ClaudeModel] = {
    let all = ["low", "medium", "high", "xhigh", "max"]
    return [
      .init(id: "claude-opus-5-6", name: "Opus 5.6", efforts: all),
      .init(id: "claude-sonnet-5-6", name: "Sonnet 5.6", efforts: all),
      .init(id: "claude-haiku-5-5", name: "Haiku 5.5", efforts: all),
    ]
  }()

  /// The models in Claude Code's answer to `initialize`. The same model can be listed twice, once as
  /// the default; the first with a name of its own is kept.
  static func parse(_ line: Data) -> [ClaudeModel]? {
    guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
      obj["type"] as? String == "control_response", let outer = obj["response"] as? [String: Any],
      let list = (outer["response"] as? [String: Any])?["models"] as? [[String: Any]]
    else { return nil }
    var found: [ClaudeModel] = []
    for m in list where m["value"] as? String != "default" {
      guard let value = m["value"] as? String, let name = m["displayName"] as? String else { continue }
      let id = m["resolvedModel"] as? String ?? value
      guard !found.contains(where: { $0.id == id }) else { continue }
      found.append(.init(id: id, name: name, efforts: m["supportedEffortLevels"] as? [String] ?? []))
    }
    return found
  }

  /// The listed model for a saved id. Claude Code may add a date to it ("claude-haiku-4-5-20251001").
  static func find(_ id: String, in models: [ClaudeModel]) -> ClaudeModel? {
    models.first { $0.id == id } ?? models.first { $0.id.hasPrefix(id + "-20") }
  }

  /// The saved effort, or "" (the model's own default) when this model doesn't have it.
  static func effort(_ saved: String, for id: String, in models: [ClaudeModel]) -> String {
    guard let model = find(id, in: models) else { return saved }
    return model.efforts.contains(saved) ? saved : ""
  }

  /// Asks Claude Code which models it has. Nothing is sent to a model.
  static func fetch(cli: String) async -> [ClaudeModel]? {
    await withCheckedContinuation { done in
      DispatchQueue.global(qos: .utility).async {
        let p = Process(), input = Pipe(), output = Pipe()
        p.executableURL = URL(fileURLWithPath: cli)
        p.arguments = [
          "-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
          "--strict-mcp-config", "--setting-sources", "", "--no-session-persistence",
        ]
        p.currentDirectoryURL = FileManager.default.temporaryDirectory
        p.environment = ProcessInfo.processInfo.environment.merging(ClaudeCLI.environment) { $1 }
        p.standardInput = input
        p.standardOutput = output
        p.standardError = FileHandle.nullDevice
        signal(SIGPIPE, SIG_IGN)
        guard (try? p.run()) != nil else { return done.resume(returning: nil) }
        let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 10, execute: killer)
        let ask = #"{"type":"control_request","request_id":"models","request":{"subtype":"initialize"}}"# + "\n"
        try? input.fileHandleForWriting.write(contentsOf: Data(ask.utf8))
        try? input.fileHandleForWriting.close()  // it answers, then ends
        let all = output.fileHandleForReading.readDataToEndOfFile()
        killer.cancel()
        let models = all.split(separator: 0x0A).lazy.compactMap { parse(Data($0)) }.first
        done.resume(returning: models?.isEmpty == false ? models : nil)
      }
    }
  }
}
