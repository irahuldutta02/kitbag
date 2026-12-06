import SwiftUI

/// One of Kitbag's small apps as the Apps tab and its Settings page know it.
public struct LauncherEntry: Identifiable {
  public let id: String
  public let name: LocalizedStringKey
  public let symbol: String
  public let tint: Color
  /// Keeps running after you open it (dictation, the video server, running scripts): its tile shows
  /// a running dot and offers stop and settings buttons.
  public let service: Bool
  /// Has a Settings page of its own.
  public let hasSettings: Bool
}

/// Which apps the Apps tab shows, and in what order. Shared by the tab and its Settings page.
@MainActor
public final class LauncherLayout: ObservableObject {
  public static let shared = LauncherLayout()

  public static let catalog = [
    LauncherEntry(
      id: "dictation", name: "Dictation", symbol: "mic.fill", tint: .red, service: true,
      hasSettings: true),
    LauncherEntry(
      id: "calculator", name: "Calculator", symbol: "plus.forwardslash.minus", tint: .brown,
      service: false, hasSettings: false),
    LauncherEntry(
      id: "speedtest", name: "Speed Test", symbol: "arrow.up.arrow.down", tint: .orange,
      service: false, hasSettings: false),
    LauncherEntry(
      id: "videoplayer", name: "Video Player", symbol: "play.rectangle.fill",
      tint: Color(red: 0.96, green: 0.35, blue: 0.24), service: true, hasSettings: true),
    LauncherEntry(
      id: "mirror", name: "Mirror", symbol: "person.crop.square", tint: .yellow, service: false,
      hasSettings: false),
    LauncherEntry(
      id: "scriptrunner", name: "Script Runner", symbol: "terminal.fill", tint: .indigo,
      service: true, hasSettings: true),
  ]

  public static var appIDs: Set<String> { Set(catalog.map(\.id)) }

  /// Called when an app is hidden, so its service can be stopped too.
  public var onHide: ((String) -> Void)?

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
    if !on { onHide?(id) }
  }

  /// Moves an app one place up (`-1`) or down (`+1`) in the full list.
  public func move(_ id: String, by step: Int) {
    guard let i = order.firstIndex(of: id) else { return }
    let j = i + step
    guard order.indices.contains(j) else { return }
    order.swapAt(i, j)
    defaults.set(order, forKey: Self.orderKey)
  }
}
