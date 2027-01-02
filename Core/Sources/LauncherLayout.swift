import SwiftUI

/// One of Kitbag's small apps as the Apps tab and its Settings page know it.
public struct LauncherEntry: Identifiable {
  public let id: String
  public let title: String
  /// What it does, in a few words: the row's second line.
  public let summary: String
  public let symbol: String
  public let tint: Color
  /// Keeps running after you open it (dictation, the video server, running scripts): its row shows
  /// that it is on and offers a way to stop it.
  public var service = false
  /// A service that can be started without opening anything.
  public var canStart = false
  /// Opening it means switching it on or off; it has no window.
  public var isSwitch = false
  /// Works in the background whenever it is enabled; there is nothing to start or stop.
  public var alwaysOn = false
  /// Has a Settings page of its own.
  public var hasSettings = false
  /// Extra words the search matches.
  public var keywords = ""

  public var name: LocalizedStringKey { LocalizedStringKey(title) }

  /// True if every word of the query appears in the name, description or keywords.
  public func matches(_ query: String) -> Bool {
    !listFilter([self], query, anyOrder: true) { [$0.title, $0.summary, $0.keywords] }.isEmpty
  }
}

/// Which apps the Apps tab shows, and in what order. Shared by the tab and its Settings page.
@MainActor
public final class LauncherLayout: ObservableObject {
  public static let shared = LauncherLayout()

  public static let catalog = [
    LauncherEntry(
      id: "dictation", title: "Dictation & Help Me Write", summary: "Speak to type, or ask for a draft", symbol: "mic.fill",
      tint: .red, service: true, isSwitch: true, hasSettings: true, keywords: "voice speech ai claude reply rewrite"),
    LauncherEntry(
      id: "calculator", title: "Calculator", summary: "Quick sums in a floating window",
      symbol: "plus.forwardslash.minus", tint: .brown, keywords: "math"),
    LauncherEntry(
      id: "speedtest", title: "Speed Test", summary: "Check your internet speed",
      symbol: "arrow.up.arrow.down", tint: .orange, keywords: "network download upload wifi"),
    LauncherEntry(
      id: "videoplayer", title: "Video Player", summary: "Play local videos in your browser",
      symbol: "play.rectangle.fill", tint: Color(red: 0.96, green: 0.35, blue: 0.24), service: true,
      canStart: true, hasSettings: true, keywords: "movie mkv mp4"),
    LauncherEntry(
      id: "mirror", title: "Mirror", summary: "See yourself through the camera",
      symbol: "person.crop.square", tint: .yellow, keywords: "webcam"),
    LauncherEntry(
      id: "scriptrunner", title: "Script Runner", summary: "Run your Python and JavaScript files",
      symbol: "terminal.fill", tint: .indigo, service: true, hasSettings: true, keywords: "code"),
    LauncherEntry(
      id: "caffeinate", title: "Caffeinate", summary: "Keep your Mac awake",
      symbol: "cup.and.saucer.fill", tint: .orange, service: true, isSwitch: true,
      keywords: "sleep coffee display"),
    LauncherEntry(
      id: "typingpractice", title: "Typing Practice", summary: "Test your speed and accuracy",
      symbol: "character.cursor.ibeam", tint: .green, keywords: "wpm keyboard"),
    LauncherEntry(
      id: "keyboardcleaner", title: "Clean Keyboard", summary: "Lock the keys while you wipe",
      symbol: "keyboard", tint: .gray, keywords: "lock cleaning"),
    LauncherEntry(
      id: "uninstaller", title: "Uninstaller", summary: "Remove an app and the files it left",
      symbol: "xmark.bin.fill", tint: .pink, keywords: "uninstall delete remove app cleaner leftover"),
    LauncherEntry(
      id: "snippets", title: "Snippets", summary: "Type :name, get your text",
      symbol: "text.badge.plus", tint: .teal, alwaysOn: true, hasSettings: true,
      keywords: "text expander shortcut keyword replace"),
  ]

  public static var appIDs: Set<String> { Set(catalog.map(\.id)) }

  /// Called when an app is hidden, so its service can be stopped too.
  public var onHide: ((String) -> Void)?
  /// Called when an app is shown again, so one that is always on can start.
  public var onShow: ((String) -> Void)?

  @Published public private(set) var order: [String]
  @Published public private(set) var hidden: Set<String>
  private let defaults: UserDefaults
  private static let orderKey = "kitbag.launcher.order"
  private static let hiddenKey = "kitbag.launcher.hidden"

  public init(defaults: UserDefaults = .standard) {
    self.defaults = defaults
    order = Self.normalized(defaults.stringArray(forKey: Self.orderKey) ?? [])
    hidden = Set(defaults.stringArray(forKey: Self.hiddenKey) ?? []).intersection(Self.appIDs)
  }

  /// Saved order first (ignoring apps that no longer exist), then any app it doesn't mention.
  static func normalized(_ saved: [String]) -> [String] {
    let ids = catalog.map(\.id)
    var seen = Set<String>()
    let kept = saved.filter { ids.contains($0) && seen.insert($0).inserted }
    return kept + ids.filter { !seen.contains($0) }
  }

  /// Every app in the chosen order, shown or not.
  public var all: [LauncherEntry] {
    order.compactMap { id in Self.catalog.first { $0.id == id } }
  }

  /// The apps the Apps tab shows.
  public var visible: [LauncherEntry] { all.filter { !hidden.contains($0.id) } }

  public func isVisible(_ id: String) -> Bool { !hidden.contains(id) }

  public func setVisible(_ id: String, _ on: Bool) {
    if on { hidden.remove(id) } else { hidden.insert(id) }
    defaults.set(Array(hidden), forKey: Self.hiddenKey)
    if on { onShow?(id) } else { onHide?(id) }
  }

  /// Moves an app to a place in the full list; the apps in between shift over.
  public func move(_ id: String, to index: Int) {
    guard let i = order.firstIndex(of: id), order.indices.contains(index), i != index else { return }
    order.remove(at: i)
    order.insert(id, at: index)
    defaults.set(order, forKey: Self.orderKey)
  }

  /// Moves an app one place up (`-1`) or down (`+1`).
  public func move(_ id: String, by step: Int) {
    guard let i = order.firstIndex(of: id) else { return }
    move(id, to: i + step)
  }
}
