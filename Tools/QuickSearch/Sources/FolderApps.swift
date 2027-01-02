import AppKit
import KitbagCore

/// Opens the folder you are looking at in the Finder in a terminal or an editor.
@MainActor
enum FolderApps {
  static let prefix = "here:"
  private static let known: [(id: String, name: String, keywords: String)] = [
    ("com.apple.Terminal", "Terminal", "shell command line folder here"),
    ("com.microsoft.VSCode", "VS Code", "visual studio code editor folder here"),
    ("dev.zed.Zed", "Zed", "code editor folder here"),
  ]

  /// One for each of the apps that is installed.
  static func items(folder: String, report: @escaping @MainActor (String) -> Void) -> [SearchItem] {
    known.compactMap { app in
      guard NSWorkspace.shared.urlForApplication(withBundleIdentifier: app.id) != nil else { return nil }
      return SearchItem(
        id: prefix + app.id, title: String(localized: "Open in \(app.name)"),
        subtitle: (folder as NSString).abbreviatingWithTildeInPath, keywords: app.keywords, kind: .command,
        symbol: "folder.fill"
      ) { open(folder, with: app.id, report: report) }
    }
  }

  /// The app's own file, for its icon.
  static func appPath(_ hitID: String) -> String? {
    guard hitID.hasPrefix(prefix) else { return nil }
    return NSWorkspace.shared.urlForApplication(withBundleIdentifier: String(hitID.dropFirst(prefix.count)))?.path
  }

  private static func open(_ folder: String, with id: String, report: @escaping @MainActor (String) -> Void) {
    guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) else { return }
    NSWorkspace.shared.open(
      [URL(fileURLWithPath: folder, isDirectory: true)], withApplicationAt: app, configuration: .init()
    ) { _, error in
      guard let message = error?.localizedDescription else { return }
      Task { @MainActor in report(message) }
    }
  }
}
