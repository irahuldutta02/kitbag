import KitbagCore
import SwiftUI

/// The launcher: ⌘Space opens one box that finds apps, files and everything Kitbag can do.
@MainActor
public final class QuickSearchTool: KitbagTool {
  public static let descriptor = ToolDescriptor(
    id: "quicksearch", name: "Search", symbol: "magnifyingglass", showsMenuTab: false,
    make: { QuickSearchTool() })

  private var model: QuickSearchModel?
  private var source: (@MainActor () -> SearchSource)?
  private var switches: [ToolSwitch] = []
  public init() {}

  public func receiveSearchSource(_ source: @escaping @MainActor () -> SearchSource) { self.source = source }

  public func receiveToolSwitches(_ switches: [ToolSwitch]) {
    self.switches = switches
    model?.switches = switches
  }

  public func start() throws {
    let m = QuickSearchModel(source: source ?? { SearchSource(items: [], menuTabs: []) })
    m.switches = switches
    m.start()
    model = m
  }

  public func stop() {
    model?.stop()
    model = nil
  }

  public func makeMenuView() -> AnyView { AnyView(EmptyView()) }

  public func makeSettingsView() -> AnyView? { model.map { AnyView(QuickSearchSettings(model: $0)) } }
}
