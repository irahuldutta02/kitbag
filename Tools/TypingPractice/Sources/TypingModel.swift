import Foundation
import KitbagCore

struct TypingResult: Equatable {
  let wpm: Int
  let raw: Int
  let accuracy: Int
  let seconds: Int
  let isBest: Bool
}

/// Runs timed typing tests and remembers the best speed for each length.
@MainActor
final class TypingModel: ObservableObject {
  static let durations = [15, 30, 60]
  /// Characters per line in the text area (monospaced, so a count is a width).
  static let lineWidth = 42

  private static let durationKey = "kitbag.typing.seconds"
  private static func bestKey(_ seconds: Int) -> String { "kitbag.typing.best.\(seconds)" }

  @Published private(set) var duration: Int
  @Published private(set) var test: TypingTest
  @Published private(set) var lines: [Range<Int>]
  @Published private(set) var elapsed: Double = 0
  @Published private(set) var result: TypingResult?

  private let defaults: UserDefaults
  private var startDate: Date?
  private var timer: Timer?

  init(defaults: UserDefaults = .standard) {
    self.defaults = defaults
    let saved = defaults.integer(forKey: Self.durationKey)
    duration = Self.durations.contains(saved) ? saved : 30
    let test = Self.freshTest()
    self.test = test
    lines = TypingTest.lines(test.words, width: Self.lineWidth)
  }

  /// Far more words than anyone types in a minute.
  private static func freshTest() -> TypingTest { TypingTest(words: typingWords(count: 300)) }

  var started: Bool { startDate != nil }
  var secondsLeft: Int { max(0, duration - Int(elapsed)) }
  var best: Int { defaults.integer(forKey: Self.bestKey(duration)) }

  func setDuration(_ seconds: Int) {
    duration = seconds
    defaults.set(seconds, forKey: Self.durationKey)
    restart()
  }

  func restart() {
    stopClock()
    test = Self.freshTest()
    lines = TypingTest.lines(test.words, width: Self.lineWidth)
    elapsed = 0
    result = nil
  }

  func type(_ character: Character) {
    guard result == nil else { return }
    if startDate == nil {
      guard character != " " else { return }
      startClock()
    }
    test.type(character)
    if test.finished {
      // The clock only ticks every 0.2 s: measure the time itself, not the last tick.
      finish(after: startDate.map { Date().timeIntervalSince($0) } ?? elapsed)
    }
  }

  func deleteBackward() {
    guard result == nil else { return }
    test.deleteBackward()
  }

  func deleteWord() {
    guard result == nil else { return }
    test.deleteWord()
  }

  private func startClock() {
    startDate = Date()
    let t = Timer(timeInterval: 0.2, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated { self?.tick() }
    }
    RunLoop.main.add(t, forMode: .common)
    timer = t
  }

  private func stopClock() {
    timer?.invalidate()
    timer = nil
    startDate = nil
  }

  private func tick() {
    guard let startDate else { return }
    elapsed = Date().timeIntervalSince(startDate)
    if elapsed >= Double(duration) { finish(after: Double(duration)) }
  }

  func finish(after seconds: Double) {
    stopClock()
    let wpm = test.wpm(seconds: seconds)
    let isBest = wpm > best
    if isBest { defaults.set(wpm, forKey: Self.bestKey(duration)) }
    result = TypingResult(
      wpm: wpm, raw: test.rawWPM(seconds: seconds), accuracy: test.accuracy, seconds: duration,
      isBest: isBest)
  }
}
