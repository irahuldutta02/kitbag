import KitbagCore
import SwiftUI

/// A timed typing test that opens as a popup window from the Apps tab.
@MainActor
public final class TypingPracticeTool: KitbagTool {
  public static let descriptor = ToolDescriptor(
    id: "typingpractice", name: "Typing Practice", symbol: "character.cursor.ibeam",
    showsMenuTab: false, popsOut: true, make: { TypingPracticeTool() })

  private var model: TypingModel?
  public init() {}

  public func start() throws { model = TypingModel() }

  public func stop() {
    model?.restart()
    model = nil
  }

  public func makeMenuView() -> AnyView {
    guard let model else { return AnyView(EmptyView()) }
    return AnyView(TypingView(model: model))
  }
}
