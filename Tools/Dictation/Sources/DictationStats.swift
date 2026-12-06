import Foundation

/// One finished dictation.
struct DictationSession: Codable, Identifiable {
  var id = UUID()
  var date: Date
  var speakSeconds: Double
  var rawWords: Int
  var finalWords: Int
  /// The model that cleaned it up; nil when it was pasted as spoken.
  var model: String?
  var inputTokens: Int
  var outputTokens: Int
  /// Cost reported by Claude Code (what the same call would cost on the API).
  var cost: Double
  /// What was pasted. Kept only for the latest dictations (see `DictationStats.historyLimit`).
  var text: String?
}

/// Totals over some sessions.
struct DictationSummary {
  var sessions = 0
  var speakSeconds = 0.0
  var words = 0
  var inputTokens = 0
  var outputTokens = 0
  var cost = 0.0

  init(_ list: [DictationSession] = []) {
    for s in list {
      sessions += 1
      speakSeconds += s.speakSeconds
      words += s.finalWords
      inputTokens += s.inputTokens
      outputTokens += s.outputTokens
      cost += s.cost
    }
  }

  var minutes: Double { speakSeconds / 60 }
  var wordsPerMinute: Double { speakSeconds > 5 ? Double(words) / minutes : 0 }
  var tokens: Int { inputTokens + outputTokens }
  var costPerDictation: Double { sessions > 0 ? cost / Double(sessions) : 0 }
  /// Time saved against typing at 40 words per minute.
  var minutesSaved: Double { max(0, Double(words) / 40 - minutes) }
}

/// Keeps every dictation in a small JSON file so the dashboard survives restarts.
@MainActor
final class DictationStats: ObservableObject {
  static let shared = DictationStats()
  @Published private(set) var sessions: [DictationSession] = []
  private let url: URL

  init(url: URL? = nil) {
    self.url =
      url
      ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
      .appendingPathComponent("Kitbag/dictation-stats.json")
    if let data = try? Data(contentsOf: self.url) {
      let dec = JSONDecoder()
      dec.dateDecodingStrategy = .iso8601
      sessions = (try? dec.decode([DictationSession].self, from: data)) ?? []
    }
  }

  static let defaultHistoryLimit = 50
  static let historyLimitKey = "dictation.historyLimit"

  /// How many dictations keep their text; 0 keeps none. Set in Dictation settings.
  static var historyLimit: Int {
    UserDefaults.standard.object(forKey: historyLimitKey) as? Int ?? defaultHistoryLimit
  }

  /// The latest dictations that still have their text, newest first.
  var history: [DictationSession] {
    Array(sessions.reversed().filter { !($0.text ?? "").isEmpty }.prefix(Self.historyLimit))
  }

  func add(_ s: DictationSession) {
    sessions.append(s)
    applyLimit()
    save()
  }

  /// Only the latest dictations keep their text; older entries keep just their numbers.
  func applyLimit() {
    var kept = 0
    for i in sessions.indices.reversed() where sessions[i].text != nil {
      kept += 1
      if kept > Self.historyLimit { sessions[i].text = nil }
    }
  }

  /// Settings changed the limit: drop the text that no longer fits.
  func limitChanged() {
    applyLimit()
    save()
  }

  /// Everything as JSON, for the app-wide backup.
  func exportData() throws -> Data {
    let enc = JSONEncoder()
    enc.dateEncodingStrategy = .iso8601
    return try enc.encode(sessions)
  }

  /// Adds the dictations from a backup that aren't here yet. Returns how many were new.
  func merge(_ data: Data) throws -> Int {
    let dec = JSONDecoder()
    dec.dateDecodingStrategy = .iso8601
    let incoming = try dec.decode([DictationSession].self, from: data)
    let have = Set(sessions.map(\.id))
    let fresh = incoming.filter { !have.contains($0.id) }
    sessions = (sessions + fresh).sorted { $0.date < $1.date }
    applyLimit()
    save()
    return fresh.count
  }

  /// Forgets what was said but keeps the totals on the dashboard.
  func clearHistory() {
    for i in sessions.indices { sessions[i].text = nil }
    save()
  }

  func reset() {
    sessions = []
    save()
  }

  func sessions(since date: Date?) -> [DictationSession] {
    guard let date else { return sessions }
    return sessions.filter { $0.date >= date }
  }

  static func words(_ text: String) -> Int {
    text.split(whereSeparator: \.isWhitespace).count
  }

  private func save() {
    let enc = JSONEncoder()
    enc.dateEncodingStrategy = .iso8601
    try? FileManager.default.createDirectory(
      at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    if let data = try? enc.encode(sessions) { try? data.write(to: url, options: .atomic) }
  }
}
