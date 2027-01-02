import Foundation
import KitbagCore

extension DictationSession: Identifiable {}

/// Totals over some dictations.
extension DictationSummary {
  init(_ list: [DictationSession] = []) { self = summarizeDictations(sessions: list) }

  var minutes: Double { speakSeconds / 60 }
  var tokens: Int64 { inputTokens + outputTokens }
}

/// Shows the record of past dictations, which Rust keeps in a small JSON file.
@MainActor
final class DictationStats: ObservableObject {
  static let shared = DictationStats()

  @Published private(set) var sessions: [DictationSession]
  private let log: DictationLog

  init(url: URL? = nil) {
    let url =
      url
      ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
      .appendingPathComponent("Kitbag/dictation-stats.json")
    log = DictationLog.open(path: url.path)
    sessions = log.sessions()
  }

  static let defaultHistoryLimit = 50
  static let historyLimitKey = "dictation.historyLimit"

  /// How many dictations keep their text; 0 keeps none. Set in Dictation settings.
  static var historyLimit: Int {
    UserDefaults.standard.object(forKey: historyLimitKey) as? Int ?? defaultHistoryLimit
  }

  private var keep: UInt32 { UInt32(max(0, Self.historyLimit)) }

  /// The latest dictations that still have their text, newest first.
  var history: [DictationSession] {
    Array(sessions.reversed().filter { !($0.text ?? "").isEmpty }.prefix(Self.historyLimit))
  }

  func add(_ finished: FinishedDictation) {
    log.add(finished: finished, keep: keep)
    sessions = log.sessions()
  }

  /// Settings changed the limit: drop the text that no longer fits.
  func limitChanged() {
    log.limit(keep: keep)
    sessions = log.sessions()
  }

  /// Everything as JSON, for the app-wide backup.
  func exportData() throws -> Data { try backend { try log.export() } }

  /// Adds the dictations from a backup that aren't here yet. Returns how many were new.
  func merge(_ data: Data) throws -> Int {
    let added = try backend { try log.merge(data: data, keep: keep) }
    sessions = log.sessions()
    return Int(added)
  }

  /// Forgets what was said but keeps the totals on the dashboard.
  func clearHistory() {
    log.limit(keep: 0)
    sessions = log.sessions()
  }

  func reset() {
    log.reset()
    sessions = log.sessions()
  }

  func sessions(since date: Date?) -> [DictationSession] {
    guard let date else { return sessions }
    return sessions.filter { $0.date >= date }
  }
}
