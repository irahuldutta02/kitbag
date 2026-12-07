import KitbagCore
import SwiftUI

/// Locks the keyboard so it can be wiped without typing anything. Opens from the Apps tab.
@MainActor
public final class KeyboardCleanerTool: KitbagTool {
  public static let descriptor = ToolDescriptor(
    id: "keyboardcleaner", name: "Clean Keyboard", symbol: "keyboard", showsMenuTab: false,
    popsOut: true, make: { KeyboardCleanerTool() })

  private var model: KeyboardLock?
  public init() {}

  public func start() throws { model = KeyboardLock() }

  public func stop() {
    model?.unlock()
    model = nil
  }

  public func makeMenuView() -> AnyView {
    guard let model else { return AnyView(EmptyView()) }
    return AnyView(KeyboardCleanerView(lock: model))
  }
}
