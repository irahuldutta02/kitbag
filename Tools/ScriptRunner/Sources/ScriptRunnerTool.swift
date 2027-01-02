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
      export: { _ in try backend { try exportScripts(folder: ScriptRunnerModel.savedFolder().path) } },
      restore: { data in
        let added = try backend {
          try restoreScripts(
            data: data, folder: ScriptRunnerModel.savedFolder().path, fallback: ScriptRunnerModel.defaultFolder.path)
        }
        return String(localized: "added \(Int(added)).")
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

  public var activity: ToolActivity {
    let n = tabs.reduce(0) { $0 + $1.runningCount }
    return ToolActivity(isRunning: n > 0, detail: n > 1 ? String(localized: "\(n) running") : nil)
  }

  /// Ends the scripts but leaves their tabs and output open.
  public func stopService() -> Bool {
    tabs.forEach { $0.stopScripts() }
    return true
  }

  public func startForSettings() { model = ScriptRunnerModel() }

  public func makeAppTab() -> (any AppTab)? {
    let tab = ScriptRunnerTab()
    tab.onClosed = { [weak self, weak tab] in self?.tabs.removeAll { $0 === tab } }
    tabs.append(tab)
    return tab
  }

  public var searchItems: [SearchItem] {
    ScriptLibrary.scan(ScriptRunnerModel.savedFolder()).map { script in
      SearchItem(
        id: "script:\(script.id)", title: script.name, subtitle: script.subfolder, keywords: "script",
        kind: .script, symbol: "terminal.fill",
        run: { [weak self] in
          ScriptRunnerModel.requested = script.id
          NotificationCenter.default.post(name: .kitbagOpenPopup, object: "scriptrunner")
          self?.tabs.first?.shown()
        })
    }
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
