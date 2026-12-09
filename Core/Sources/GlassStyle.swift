import SwiftUI

/// How see-through the Liquid Glass surfaces are, for the Kitbag window and the menu popup.
/// 0 is solid and frosted, 1 is nearly clear. Saved between launches.
@MainActor
public final class GlassStyle: ObservableObject {
  public static let shared = GlassStyle()
  private static let key = "kitbag.glassTransparency"
  public static let defaultTransparency = 0.4

  @Published public var transparency: Double {
    didSet { UserDefaults.standard.set(transparency, forKey: Self.key) }
  }

  private init() {
    transparency = (UserDefaults.standard.object(forKey: Self.key) as? Double) ?? Self.defaultTransparency
  }
}

/// The tint laid over a window's blur: nearly solid at 0 translucency, barely there at 1.
public struct GlassTint: View {
  @ObservedObject private var style = GlassStyle.shared
  public init() {}
  public var body: some View {
    Color(nsColor: .windowBackgroundColor).opacity(1 - style.transparency * 0.7)  // never below 30%, so text stays readable
  }
}
