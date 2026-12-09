import Foundation
import IOKit.pwr_mgt
import KitbagCore

/// The keep-awake session and its two choices. Shared so the Apps row can offer them while the app
/// is off. The sleep assertion lives only in this process, so quitting Kitbag always releases it.
@MainActor
final class CaffeinateModel: ObservableObject {
  static let shared = CaffeinateModel()

  /// How long a session can last, in minutes. 0 means until switched off.
  static let durations = [0, 15, 30, 60, 120, 300]

  private static let minutesKey = "kitbag.caffeinate.minutes"
  private static let displayKey = "kitbag.caffeinate.keepDisplayOn"
  /// Present while a session runs: its end as seconds since 1970, or 0 for no end.
  private static let untilKey = "kitbag.caffeinate.until"

  @Published private(set) var minutes: Int
  @Published private(set) var keepDisplayOn: Bool
  @Published private(set) var running = false
  /// When the session ends; nil while off or when it has no end.
  @Published private(set) var endDate: Date?

  private let defaults: UserDefaults
  private var assertion = IOPMAssertionID(kIOPMNullAssertionID)
  private var timer: Timer?

  init(defaults: UserDefaults = .standard) {
    self.defaults = defaults
    minutes = defaults.integer(forKey: Self.minutesKey)
    keepDisplayOn = defaults.object(forKey: Self.displayKey) as? Bool ?? true
  }

  /// Starts a new session with the chosen duration.
  func begin(now: Date = Date()) throws {
    let end = minutes > 0 ? now.addingTimeInterval(Double(minutes) * 60) : nil
    try run(until: end)
    // Remembered only once the session really runs, so a failed start isn't resumed next launch.
    defaults.set(end?.timeIntervalSince1970 ?? 0, forKey: Self.untilKey)
  }

  /// Picks up the session that was running when Kitbag quit. False if there is none left.
  func resume(now: Date = Date()) throws -> Bool {
    guard let until = defaults.object(forKey: Self.untilKey) as? Double else { return false }
    let end = until > 0 ? Date(timeIntervalSince1970: until) : nil
    if let end, end <= now { return false }
    try run(until: end)
    return true
  }

  func end() {
    timer?.invalidate()
    timer = nil
    release()
    running = false
    endDate = nil
    defaults.removeObject(forKey: Self.untilKey)
  }

  /// A new duration restarts a running session from now.
  func setMinutes(_ value: Int) {
    minutes = value
    defaults.set(value, forKey: Self.minutesKey)
    if running { try? begin() }  // a failure ends the session and switches the tool off
  }

  func setKeepDisplayOn(_ on: Bool) {
    keepDisplayOn = on
    defaults.set(on, forKey: Self.displayKey)
    if running { try? run(until: endDate) }
  }

  private func run(until end: Date?) throws {
    let type =
      keepDisplayOn
      ? kIOPMAssertionTypePreventUserIdleDisplaySleep : kIOPMAssertionTypePreventUserIdleSystemSleep
    // The new assertion first: the Mac must not be allowed to sleep in between.
    var fresh = IOPMAssertionID(kIOPMNullAssertionID)
    let result = IOPMAssertionCreateWithName(
      type as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn),
      "Kitbag Caffeinate" as CFString, &fresh)
    guard result == kIOReturnSuccess else {
      // Can't keep the Mac awake any more, so don't claim to: clear everything and switch off.
      self.end()
      NotificationCenter.default.post(name: .kitbagStopTool, object: "caffeinate")
      throw CaffeinateError.refused
    }
    release()
    assertion = fresh
    running = true
    endDate = end
    timer?.invalidate()
    timer = nil
    guard let end else { return }
    let t = Timer(fire: end, interval: 0, repeats: false) { _ in
      MainActor.assumeIsolated {
        NotificationCenter.default.post(name: .kitbagStopTool, object: "caffeinate")
      }
    }
    RunLoop.main.add(t, forMode: .common)
    timer = t
  }

  private func release() {
    guard assertion != IOPMAssertionID(kIOPMNullAssertionID) else { return }
    IOPMAssertionRelease(assertion)
    assertion = IOPMAssertionID(kIOPMNullAssertionID)
  }

  static func label(_ minutes: Int) -> String {
    switch minutes {
    case 0: return String(localized: "Until turned off")
    case ..<60: return String(localized: "\(minutes) minutes")
    case 60: return String(localized: "1 hour")
    default: return String(localized: "\(minutes / 60) hours")
    }
  }

  /// "1h 05m", "42m" or "<1m".
  static func remaining(_ seconds: TimeInterval) -> String {
    let minutes = Int((max(0, seconds) / 60).rounded(.up))
    if seconds < 60 { return "<1m" }
    return minutes >= 60 ? String(format: "%dh %02dm", minutes / 60, minutes % 60) : "\(minutes)m"
  }
}

enum CaffeinateError: LocalizedError {
  case refused
  var errorDescription: String? { String(localized: "macOS refused to keep the Mac awake.") }
}
