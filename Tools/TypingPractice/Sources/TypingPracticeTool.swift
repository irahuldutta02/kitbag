import KitbagCore
import SwiftUI

/// A timed typing test that opens in a tab of a Kitbag window.
@MainActor
public final class TypingPracticeTool: KitbagTool {
  public static let descriptor = ToolDescriptor(
    id: "typingpractice", name: "Typing Practice", symbol: "character.cursor.ibeam",
    showsMenuTab: false, standalone: true, make: { TypingPracticeTool() })

  private var tabs: [TypingTab] = []
  public init() {}

  public func start() throws {}

  public func stop() {
    tabs.forEach { $0.closed() }
    tabs = []
  }

  public func makeAppTab() -> (any AppTab)? {
    let tab = TypingTab()
    tab.onClosed = { [weak self, weak tab] in self?.tabs.removeAll { $0 === tab } }
    tabs.append(tab)
    return tab
  }

  public func makeMenuView() -> AnyView { AnyView(EmptyView()) }
}

@MainActor
private final class TypingTab: AppTab {
  private let model = TypingModel()
  let view: NSView
  var onClosed: (() -> Void)?

  init() {
    let host = NSHostingView(
      rootView: TypingView(model: model)
        .frame(width: 690)
        .frame(maxWidth: .infinity, maxHeight: .infinity))
    host.sizingOptions = []
    view = host
  }

  var minimumSize: NSSize { NSSize(width: 730, height: 440) }

  /// A test nobody can see must not keep running. A finished result stays.
  func hidden() {
    if model.started { model.restart() }
  }

  func closed() {
    model.restart()
    onClosed?()
  }
}
