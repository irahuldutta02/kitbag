import KitbagCore
import SwiftUI

/// The "Apps" tab: Kitbag's own small apps. Clicking one opens it (or switches it on).
@MainActor
public final class AppLauncherTool: KitbagTool {
  public static let descriptor = ToolDescriptor(
    id: "launcher", name: "Apps", symbol: "square.grid.2x2", defaultEnabled: true,
    make: { AppLauncherTool() })

  private let state = LauncherState()
  public init() {}
  public func start() throws {}
  public func stop() {}

  public func receiveToolSwitches(_ switches: [ToolSwitch]) {
    state.switches = Dictionary(switches.map { ($0.id, $0) }, uniquingKeysWith: { $1 })
  }

  public func makeMenuView() -> AnyView { AnyView(AppLauncherView(state: state)) }
}

/// The on/off state of the tools behind the grid, as published by the tool manager.
@MainActor
final class LauncherState: ObservableObject {
  @Published var switches: [String: ToolSwitch] = [:]
}

/// Home-screen style grid: a big rounded icon with its name underneath. Which apps show, and in what
/// order, is set on the Apps page in Settings.
private struct AppLauncherView: View {
  @ObservedObject var state: LauncherState
  @ObservedObject private var layout = LauncherLayout.shared

  private let columns = Array(repeating: GridItem(.flexible(), spacing: 6), count: 4)

  var body: some View {
    if layout.visible.isEmpty {
      VStack(spacing: 6) {
        Text("No apps shown").font(.callout.weight(.semibold))
        Text("Choose which apps appear here in Settings ▸ Apps.")
          .font(.caption)
          .foregroundStyle(.secondary)
          .multilineTextAlignment(.center)
      }
      .frame(maxWidth: .infinity)
      .padding(.vertical, 18)
      .card()
    } else {
      LazyVGrid(columns: columns, spacing: 10) {
        ForEach(layout.visible) { app in
          LauncherTile(app: app, toggle: state.switches[app.id])
        }
      }
      .padding(.vertical, 4)
      .card(padding: 10)
    }
  }
}

private struct LauncherTile: View {
  let app: LauncherEntry
  let toggle: ToolSwitch?
  @StateObject private var hover = UIBox(false)
  private var hovering: Bool { hover.value }

  private var running: Bool { app.service && toggle?.isOn == true }

  var body: some View {
    VStack(spacing: 6) {
      icon
      // The name, which turns into a small toolbar while the pointer is over a running-type app.
      ZStack {
        if app.service && hovering {
          toolbar.transition(.opacity)
        } else {
          Text(app.name)
            .font(.caption.weight(.medium))
            .lineLimit(1)
            .minimumScaleFactor(0.85)
            .foregroundStyle(.primary)
            .transition(.opacity)
        }
      }
      .frame(height: 22)
      .animation(.easeOut(duration: 0.12), value: hovering)
    }
    .frame(maxWidth: .infinity)
    .padding(.vertical, 8)
    .contentShape(Rectangle())
    .hoverHighlight(cornerRadius: 12)
    .onHover { hover.value = $0 }
    .onTapGesture(perform: open)
    .accessibilityElement(children: .combine)
    .accessibilityAddTraits(.isButton)
    .help(toggle?.error ?? "")
  }

  private var icon: some View {
    Image(systemName: app.symbol)
      .font(.system(size: 23, weight: .medium))
      .foregroundStyle(.white)
      .frame(width: 54, height: 54)
      .background(
        LinearGradient(
          colors: [app.tint.opacity(0.95), app.tint.opacity(0.7)], startPoint: .top, endPoint: .bottom),
        in: RoundedRectangle(cornerRadius: 14, style: .continuous)
      )
      .overlay(
        RoundedRectangle(cornerRadius: 14, style: .continuous)
          .strokeBorder(Color.white.opacity(0.22), lineWidth: 0.75)
      )
      .shadow(color: app.tint.opacity(0.35), radius: 5, y: 2)
      .overlay(alignment: .topTrailing) { badge.offset(x: 4, y: -4) }
  }

  /// A small dot on the icon: green while the app's service is running, red if it couldn't start.
  @ViewBuilder private var badge: some View {
    if app.service, running || toggle?.error != nil {
      Circle()
        .fill(toggle?.error != nil ? KitbagUI.danger : KitbagUI.success)
        .frame(width: 12, height: 12)
        .overlay(Circle().strokeBorder(Color(nsColor: .windowBackgroundColor), lineWidth: 2))
        .shadow(color: .black.opacity(0.2), radius: 1.5, y: 1)
    }
  }

  private var toolbar: some View {
    HStack(spacing: 2) {
      if running {
        tool("stop.fill", tint: KitbagUI.danger, help: "Stop", action: stop)
      }
      if app.id == "dictation" {
        tool("clock.arrow.circlepath", tint: .secondary, help: "History", action: openHistory)
      }
      tool("gearshape.fill", tint: .secondary, help: "Settings", action: openSettings)
    }
    .padding(.horizontal, 3)
    .frame(height: 22)
    .background(.regularMaterial, in: Capsule())
    .overlay(Capsule().strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5))
  }

  private func tool(
    _ symbol: String, tint: Color, help: LocalizedStringKey, action: @escaping () -> Void
  ) -> some View {
    Button(action: action) {
      Image(systemName: symbol)
        .font(.system(size: 10.5, weight: .semibold))
        .foregroundStyle(tint)
        .frame(width: 24, height: 20)
        .contentShape(Capsule())
    }
    .buttonStyle(PressableStyle())
    .hoverHighlight(cornerRadius: 10, tint: tint)
    .help(help)
  }

  /// Dictation is a switch (click to turn on or off); the rest open straight away, starting
  /// themselves first if they weren't running.
  private func open() {
    if app.id == "dictation", let toggle {
      toggle.set(!toggle.isOn)
    } else {
      NotificationCenter.default.post(name: .kitbagOpenPopup, object: app.id)
    }
  }

  private func stop() { toggle?.set(false) }

  private func openHistory() {
    NotificationCenter.default.post(name: .kitbagOpenHistory, object: app.id)
  }

  private func openSettings() {
    NotificationCenter.default.post(name: .kitbagOpenSettings, object: app.id)
  }
}
