import SwiftUI

/// Something a tool offers to the launcher, such as a snippet or a copied text.
public struct SearchItem {
  public let info: LauncherItem
  public let symbol: String
  /// The colour of its icon; each kind of item has its own otherwise.
  public let tint: Color?
  /// Runs after the launcher has closed, with the app you came from in front again.
  public let run: @MainActor () -> Void

  public init(
    id: String, title: String, subtitle: String = "", keywords: String = "", kind: EntryKind,
    symbol: String, tint: Color? = nil,
    run: @escaping @MainActor () -> Void
  ) {
    info = LauncherItem(id: id, title: title, subtitle: subtitle, keywords: keywords, kind: kind)
    self.symbol = symbol
    self.tint = tint
    self.run = run
  }
}

/// What the running tools offer right now.
public struct SearchSource {
  public init(items: [SearchItem], menuTabs: [String]) {
    self.items = items
    self.menuTabs = menuTabs
  }
  public let items: [SearchItem]
  /// The ids of the tools that have a tab in the menu.
  public let menuTabs: [String]
}

/// Asks the Uninstaller to start with a certain app. Post `.kitbagOpenPopup` for "uninstaller" after
/// setting it.
@MainActor
public final class UninstallRequest: ObservableObject {
  public static let shared = UninstallRequest()
  @Published public var appPath: String?
}
