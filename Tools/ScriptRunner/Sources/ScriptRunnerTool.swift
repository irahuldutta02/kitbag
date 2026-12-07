import KitbagCore
import SwiftUI

/// Runs your own Python and JavaScript files: a window with your scripts, an editor and a real
/// terminal. Opens from the Apps tab or its Settings page.
@MainActor
public final class ScriptRunnerTool: KitbagTool {
  public static let descriptor = ToolDescriptor(
    id: "scriptrunner", name: "Script Runner", symbol: "terminal.fill",
    showsMenuTab: false, listedInApps: true, appsCategory: "utilities", popsOut: true,
    ownsWindow: true,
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

  private var model: ScriptRunnerModel?
  private var controller: ScriptWindowController?
  public init() {}

  public func start() throws {
    let m = ScriptRunnerModel()
    model = m
    let c = ScriptWindowController(model: m)
    // Closing the window closes Script Runner itself: its scripts stop and the app switches off.
    c.onClosedByUser = { NotificationCenter.default.post(name: .kitbagStopTool, object: "scriptrunner") }
    controller = c
  }

  public func stop() {
    controller?.onClosedByUser = nil
    controller?.close()
    model?.shutDown()
    controller = nil
    model = nil
  }

  public func startForSettings() { model = ScriptRunnerModel() }

  public func openWindow() { controller?.show() }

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
    LabeledContent("Window") {
      Button("Open Script Runner") {
        NotificationCenter.default.post(name: .kitbagOpenPopup, object: "scriptrunner")
      }
      .controlSize(.small)
    }
  }
}
