import KitbagCore
import SwiftUI

/// Removes an app together with what it left around the Mac. Opens from the Apps tab, or from an app
/// found in Search. Finding the files and moving them to the Trash is Rust/core/src/uninstall.rs.
@MainActor
public final class UninstallerTool: KitbagTool {
  public static let descriptor = ToolDescriptor(
    id: "uninstaller", name: "Uninstaller", symbol: "xmark.bin.fill", showsMenuTab: false,
    popsOut: true, make: { UninstallerTool() })

  private var model: UninstallerModel?
  public init() {}

  public func start() throws {}
  public func stop() { model = nil }

  /// The list of apps is only kept while the window is open.
  public func menuVisibilityChanged(_ visible: Bool) { if !visible { model = nil } }

  public func makeMenuView() -> AnyView {
    let model = model ?? UninstallerModel()
    self.model = model
    return AnyView(UninstallerView(model: model))
  }
}
