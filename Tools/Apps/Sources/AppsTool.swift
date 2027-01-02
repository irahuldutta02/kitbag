import KitbagCore
import SwiftUI

/// Quick on/off switches for other apps, so you don't have to open them. To add an app, add it to
/// `AppsModel.catalog`.
@MainActor
public final class AppsTool: KitbagTool {
  public static let descriptor = ToolDescriptor(
    id: "apps", name: "Quick Toggle", symbol: "power", make: { AppsTool() })

  private var model: AppsModel?
  public init() {}

  public func start() throws {
    let m = AppsModel()
    m.observe()
    model = m
  }

  public func stop() {
    model?.stopObserving()
    model = nil
  }

  public func menuVisibilityChanged(_ visible: Bool) { if visible { model?.refresh() } }

  /// A switch for each app in the list, named for what it does now.
  public var searchItems: [SearchItem] {
    guard let model else { return [] }
    model.refresh()
    return model.visible.map { app in
      let on = model.running.contains(app.id)
      return SearchItem(
        id: "toggle:\(app.id)",
        title: on ? String(localized: "Turn Off \(app.name)") : String(localized: "Turn On \(app.name)"),
        subtitle: on ? String(localized: "Running") : "",
        keywords: "quick toggle start stop quit open \(app.category.name)", kind: .command, symbol: "power",
        tint: on ? .green : .gray
      ) { model.set(app, on: !on) }
    }
  }

  public func makeMenuView() -> AnyView {
    guard let model else { return AnyView(EmptyView()) }
    return AnyView(AppsView(model: model))
  }

  public func makeSettingsView() -> AnyView? {
    guard let model else { return nil }
    return AnyView(AppsSettingsView(model: model))
  }
}
