import KitbagCore
import SwiftUI

/// A mirror: shows the camera in a small pop-up window or in a tab of a Kitbag window. The camera
/// runs only while it can be seen.
@MainActor
public final class MirrorTool: KitbagTool {
  public static let descriptor = ToolDescriptor(
    id: "mirror", name: "Mirror", symbol: "person.crop.square", showsMenuTab: false,
    popsOut: true, standalone: true, make: { MirrorTool() })

  private var tabs: [MirrorTab] = []
  private var popupModel: MirrorModel?
  public init() {}

  public func start() throws {}

  public func stop() {
    popupModel?.stop()
    popupModel = nil
    tabs.forEach { $0.closed() }
    tabs = []
  }

  public func makeAppTab() -> (any AppTab)? {
    let tab = MirrorTab()
    tab.onClosed = { [weak self, weak tab] in self?.tabs.removeAll { $0 === tab } }
    tabs.append(tab)
    return tab
  }

  /// The small pop-up.
  public func makeMenuView() -> AnyView {
    let model = popupModel ?? MirrorModel()
    popupModel = model
    return AnyView(MirrorView(model: model))
  }
}

@MainActor
private final class MirrorTab: AppTab {
  private let model = MirrorModel()
  let view: NSView
  var onClosed: (() -> Void)?

  init() {
    let host = NSHostingView(
      rootView: MirrorView(model: model, fillsSpace: true).frame(maxWidth: .infinity, maxHeight: .infinity))
    host.sizingOptions = []
    view = host
  }

  func shown() { model.start() }
  func hidden() { model.stop() }

  func closed() {
    model.stop()
    onClosed?()
  }
}
