import AppKit
import KitbagCore

/// Only one dictation service can be on at a time. When Kitbag's own Dictation is switched on, the
/// other dictation apps (Wispr Flow, OpenWhispr) are quit; switching one of those on from Quick
/// Toggle switches Kitbag's Dictation off (see `AppsModel.set`).
@MainActor
public enum DictationRivals {
  private static var observer: NSObjectProtocol?

  public static func install() {
    guard observer == nil else { return }
    observer = NotificationCenter.default.addObserver(forName: .kitbagToolStarted, object: nil, queue: .main) { note in
      guard note.object as? String == "dictation" else { return }
      MainActor.assumeIsolated { quitOthers() }
    }
  }

  private static func quitOthers() {
    for app in AppsModel.catalog where app.category == .dictation {
      NSRunningApplication.runningApplications(withBundleIdentifier: app.bundleID).forEach { $0.terminate() }
    }
  }
}
