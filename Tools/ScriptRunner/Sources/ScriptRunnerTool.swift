import KitbagCore
import SwiftUI

/// Runs your own Python and JavaScript files: your scripts, an editor and a real terminal, in a tab
/// of a Kitbag window. Opens from the Apps tab or its Settings page.
@MainActor
public final class ScriptRunnerTool: KitbagTool {
  public static let descriptor = ToolDescriptor(
    id: "scriptrunner", name: "Script Runner", symbol: "terminal.fill",
    showsMenuTab: false, listedInApps: true, appsCategory: "utilities", standalone: true,
    make: { ScriptRunnerTool() })

  /// Your script files in the app-wide backup.
  public static var dataBackup: BackupSection {
    BackupSection(
      id: "scripts", title: String(localized: "Scripts"),
      export: { _ in try ScriptLibrary.export(ScriptRunnerModel.savedFolder()) },
      restore: { data in
        let added = try ScriptLibrary.restore(data, to: ScriptRunnerModel.savedFolder())
        return String(localized: "added \(added).")
      })
  }

  /// The one behind the Settings page. Each tab has its own.
  private var model: ScriptRunnerModel?
  private var tabs: [ScriptRunnerTab] = []
  public init() {}

  public func start() throws { model = ScriptRunnerModel() }

  public func stop() {
    tabs.forEach { $0.closed() }
    tabs = []
    model = nil
  }

  public func startForSettings() { model = ScriptRunnerModel() }

  public func makeAppTab() -> (any AppTab)? {
    let tab = ScriptRunnerTab()
    tab.onClosed = { [weak self, weak tab] in self?.tabs.removeAll { $0 === tab } }
    tabs.append(tab)
    return tab
  }

  public func makeMenuView() -> AnyView { AnyView(EmptyView()) }

  public func makeSettingsView() -> AnyView? {
    guard let model else { return nil }
    return AnyView(ScriptRunnerSettingsView(model: model))
  }
}

private struct ScriptRunnerSettingsView: View {
  @ObservedObject var model: ScriptRunnerModel

  var body: some View {
    LabeledContent("Scripts folder") {
      HStack {
        Text((model.folder.path as NSString).abbreviatingWithTildeInPath)
          .lineLimit(1)
          .truncationMode(.middle)
        Button("Change…") { model.chooseFolder() }.controlSize(.small)
        Button("Show in Finder") { model.revealFolder() }.controlSize(.small)
      }
    }
    LabeledContent("Tab") {
      Button("Open Script Runner") {
        NotificationCenter.default.post(name: .kitbagOpenPopup, object: "scriptrunner")
      }
      .controlSize(.small)
    }
  }
}
