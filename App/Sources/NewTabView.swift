import KitbagCore
import SwiftUI

/// The page of a new tab: pick the app to open in it.
struct NewTabView: View {
  let open: (TabPage) -> Void
  @ObservedObject private var layout = LauncherLayout.shared

  private var apps: [LauncherEntry] {
    let standalone = Set(AllTools.descriptors.filter(\.standalone).map(\.id))
    return layout.visible.filter { standalone.contains($0.id) }
  }

  var body: some View {
    VStack(spacing: 22) {
      Text("Open an app").font(.title2.weight(.semibold))
      LazyVGrid(columns: Array(repeating: GridItem(.fixed(140), spacing: 14), count: 4), spacing: 14) {
        ForEach(apps) { app in
          tile(app.name, symbol: app.symbol, tint: app.tint) { open(.app(app.id)) }
        }
        tile("Settings", symbol: "gearshape.fill", tint: .gray) { open(.settings) }
      }
      Text("⌘T new tab · ⌘N new window · right-click a tab to move it to its own window")
        .font(.caption)
        .foregroundStyle(.secondary)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
  }

  private func tile(
    _ title: LocalizedStringKey, symbol: String, tint: Color, action: @escaping () -> Void
  ) -> some View {
    Button(action: action) {
      VStack(spacing: 10) {
        Look.tile(Image(systemName: symbol).font(.system(size: 22, weight: .medium)), tint, size: 48)
        Text(title).font(.callout.weight(.medium)).lineLimit(1)
      }
      .frame(width: 140, height: 108)
      .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
      .hoverHighlight(cornerRadius: 14, tint: Color.primary)
      .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
    .buttonStyle(.plain)
  }
}
