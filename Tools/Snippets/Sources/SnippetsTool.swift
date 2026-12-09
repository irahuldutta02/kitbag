import ApplicationServices
import KitbagCore
import SwiftUI

/// Text expansion: type a trigger such as `:name` in any app and it turns into your text.
@MainActor
public final class SnippetsTool: KitbagTool {
  public static let descriptor = ToolDescriptor(
    id: "snippets", name: "Snippets", symbol: "text.badge.plus", showsMenuTab: false,
    listedInApps: true, appsCategory: "utilities", popsOut: true, make: { SnippetsTool() })

  /// Snippets in the app-wide backup, whether or not expanding is on.
  public static var dataBackup: BackupSection {
    BackupSection(
      id: "snippets", title: String(localized: "Snippets"),
      export: { _ in try SnippetStore.shared.json() },
      restore: { data in
        if SnippetStore.shared.isDamaged {
          throw BackupError.failed(String(localized: "Your saved snippets couldn't be read, so nothing was restored."))
        }
        let added = SnippetStore.shared.merge(try Snippet.read(data), replacing: false).added
        return String(localized: "added \(added).")
      })
  }

  private var watcher: TypingWatcher?
  private let editor = SnippetEditor()
  private let guide = AccessibilityGuide()
  public init() {}

  public func start() throws {
    let w = TypingWatcher(store: .shared)
    w.start()
    watcher = w
  }

  public func stop() {
    watcher?.stop()
    watcher = nil
    guide.close()
  }

  public func switchedOnByUser() {
    if !AXIsProcessTrusted() { allow() }
  }

  private func allow() {
    guide.begin(onGranted: { [weak self] in self?.watcher?.start() })
  }

  public func makeMenuView() -> AnyView {
    guard let watcher else { return AnyView(EmptyView()) }
    return AnyView(
      SnippetsView(
        store: .shared, watcher: watcher, editor: editor, allow: { [weak self] in self?.allow() }))
  }

  public func makeSettingsView() -> AnyView? {
    AnyView(SnippetsSettingsView(store: .shared))
  }
}
