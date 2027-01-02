import AppKit
import Carbon.HIToolbox
import KitbagCore
import SwiftUI

/// The launcher's own commands: windows, the system, and Kitbag's apps and tabs.
@MainActor
enum Commands {
  static func all(
    menuTabs: [String], switches: [ToolSwitch], move: @escaping @MainActor (WindowPlace) -> Void,
    run: @escaping @MainActor (SystemAction) -> Void
  ) -> [SearchItem] {
    apps(switches) + tabs(menuTabs) + windows(move) + system(run)
  }

  private static func apps(_ switches: [ToolSwitch]) -> [SearchItem] {
    LauncherLayout.shared.visible.map { app in
      SearchItem(
        id: "kitbag:\(app.id)", title: app.title, subtitle: app.summary, keywords: "kitbag " + app.keywords,
        kind: .command, symbol: app.symbol, tint: app.tint
      ) {
        if app.isSwitch {
          if let toggle = switches.first(where: { $0.id == app.id }) { toggle.set(!toggle.isOn) }
        } else {
          NotificationCenter.default.post(name: .kitbagOpenPopup, object: app.id)
        }
      }
    }
  }

  private static func tabs(_ ids: [String]) -> [SearchItem] {
    let known: [(id: String, title: String, symbol: String, tint: Color, keywords: String)] = [
      ("fileshelf", String(localized: "File Shelf"), "tray.full.fill", .blue, "convert compress files"),
      ("authenticator", String(localized: "Authenticator"), "lock.shield.fill", .green, "2fa otp codes"),
      ("systemmonitor", String(localized: "System Monitor"), "gauge.with.dots.needle.50percent", .teal, "cpu memory battery"),
      ("devtools", String(localized: "Dev Tools"), "hammer.fill", .purple, "color ruler ports docker"),
      ("audio", String(localized: "Audio"), "speaker.wave.2.fill", .pink, "sound output input"),
    ]
    let open = known.filter { ids.contains($0.id) }.map { tab in
      SearchItem(
        id: "kitbag:\(tab.id)", title: tab.title, keywords: "kitbag " + tab.keywords,
        kind: .command, symbol: tab.symbol, tint: tab.tint
      ) { NotificationCenter.default.post(name: .kitbagOpenTab, object: tab.id) }
    }
    let settings = SearchItem(
      id: "kitbag:settings", title: String(localized: "Kitbag Settings"), keywords: "preferences", kind: .command,
      symbol: "gearshape.fill", tint: .gray
    ) { NotificationCenter.default.post(name: .kitbagOpenSettings, object: "quicksearch") }
    return open + [settings]
  }

  private static func windows(_ move: @escaping @MainActor (WindowPlace) -> Void) -> [SearchItem] {
    let places: [(WindowPlace, String, String)] = [
      (.leftHalf, String(localized: "Left Half"), "rectangle.lefthalf.filled"),
      (.rightHalf, String(localized: "Right Half"), "rectangle.righthalf.filled"),
      (.topHalf, String(localized: "Top Half"), "rectangle.tophalf.filled"),
      (.bottomHalf, String(localized: "Bottom Half"), "rectangle.bottomhalf.filled"),
      (.maximize, String(localized: "Maximize Window"), "rectangle.fill"),
      (.center, String(localized: "Center Window"), "rectangle.center.inset.filled"),
      (.leftThird, String(localized: "Left Third"), "rectangle.leadingthird.inset.filled"),
      (.centerThird, String(localized: "Center Third"), "rectangle.split.3x1"),
      (.rightThird, String(localized: "Right Third"), "rectangle.trailingthird.inset.filled"),
      (.topLeft, String(localized: "Top Left Quarter"), "rectangle.inset.topleft.filled"),
      (.topRight, String(localized: "Top Right Quarter"), "rectangle.inset.topright.filled"),
      (.bottomLeft, String(localized: "Bottom Left Quarter"), "rectangle.inset.bottomleft.filled"),
      (.bottomRight, String(localized: "Bottom Right Quarter"), "rectangle.inset.bottomright.filled"),
    ]
    return places.map { place, title, symbol in
      SearchItem(
        id: "window:\(place)", title: title, subtitle: String(localized: "Move the window in front"),
        keywords: "window tile snap resize", kind: .command, symbol: symbol, tint: .blue
      ) { move(place) }
    }
  }

  private static func system(_ run: @escaping @MainActor (SystemAction) -> Void) -> [SearchItem] {
    func item(
      _ id: String, _ title: String, _ symbol: String, _ keywords: String = "",
      _ action: @escaping @MainActor () -> Void
    ) -> SearchItem {
      SearchItem(
        id: "system:\(id)", title: title, keywords: keywords, kind: .command, symbol: symbol, tint: .gray, run: action)
    }
    return [
      item("lock", String(localized: "Lock Screen"), "lock", "") { lockScreen() },
      item("sleep", String(localized: "Sleep"), "moon", "suspend") { run(.sleep) },
      item("displays", String(localized: "Turn Off Displays"), "display", "sleep screen") { run(.sleepDisplays) },
      item("saver", String(localized: "Start Screen Saver"), "sparkles.tv") { run(.screenSaver) },
      item("dark", String(localized: "Toggle Dark Mode"), "circle.lefthalf.filled", "light appearance theme") {
        run(.toggleDarkMode)
      },
      item("mute", String(localized: "Toggle Mute"), "speaker.slash", "sound volume") { run(.toggleMute) },
      item("trash", String(localized: "Empty Trash"), "trash", "bin delete") {
        if Shell.confirm(
          String(localized: "Empty the Trash?"), String(localized: "Everything in it is deleted for good."),
          action: String(localized: "Empty Trash"))
        {
          run(.emptyTrash)
        }
      },
      item("restart", String(localized: "Restart…"), "arrow.clockwise", "reboot") { run(.restart) },
      item("shutdown", String(localized: "Shut Down…"), "power", "turn off") { run(.shutDown) },
      item("logout", String(localized: "Log Out…"), "rectangle.portrait.and.arrow.right", "sign out") { run(.logOut) },
    ]
  }

  /// Presses macOS's own ⌃⌘Q. Without Accessibility access the displays go off instead, which
  /// locks the Mac when it is set to ask for a password.
  private static func lockScreen() {
    guard AXIsProcessTrusted() else {
      Task.detached { try? runSystemAction(action: .sleepDisplays) }
      return
    }
    for down in [true, false] {
      let e = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_ANSI_Q), keyDown: down)
      e?.flags = [.maskCommand, .maskControl]
      e?.post(tap: .cghidEventTap)
    }
  }
}
