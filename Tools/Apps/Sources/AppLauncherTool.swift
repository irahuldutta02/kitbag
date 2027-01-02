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

/// The on/off state of the tools behind the list, as published by the tool manager.
@MainActor
final class LauncherState: ObservableObject {
  @Published var switches: [String: ToolSwitch] = [:]
}

/// A searchable list: type to filter, ↑↓ to pick, Return to open. Each row has its options on the
/// right. Which apps show, and in what order, is set on the Apps page in Settings.
private struct AppLauncherView: View {
  @ObservedObject var state: LauncherState
  @ObservedObject private var layout = LauncherLayout.shared
  @StateObject private var search = LauncherSearch()

  private static let rowHeight: CGFloat = 44
  private static let rowSpacing: CGFloat = 2
  private static let maxVisibleRows = 9.5  // past this, the half row shows there is more to scroll to

  private var results: [LauncherEntry] { layout.visible.filter { $0.matches(search.query) } }

  var body: some View {
    if layout.visible.isEmpty {
      empty("No apps shown", "Choose which apps appear here in Settings ▸ Apps.")
    } else {
      VStack(spacing: 8) {
        SearchFieldBar(
          "Search apps", text: $search.query, autoFocus: true, plainPlaceholder: "Search apps",
          onSubmit: openSelected, onMove: move)
        if results.isEmpty {
          empty("No matches", "Try another name.")
        } else {
          list
        }
      }
      .onChange(of: search.query) { _, _ in search.selection = results.first?.id }
    }
  }

  /// The highlighted row: the one picked with the arrows or the pointer, else the first.
  private var selectedID: String? {
    results.contains { $0.id == search.selection } ? search.selection : results.first?.id
  }

  private var list: some View {
    let rows = min(Double(results.count), Self.maxVisibleRows)
    let height = CGFloat(rows) * (Self.rowHeight + Self.rowSpacing) - Self.rowSpacing
    return ScrollViewReader { proxy in
      ScrollView {
        VStack(spacing: Self.rowSpacing) {
          ForEach(results) { app in
            LauncherRow(
              app: app, toggle: state.switches[app.id], selected: app.id == selectedID,
              open: { open(app) }
            )
            .frame(height: Self.rowHeight)
            .onHover { if $0 { search.selection = app.id } }
            .id(app.id)
          }
        }
      }
      .scrollIndicators(.never)
      .frame(height: height)
      .onChange(of: search.keyboardMoves) { _, _ in
        if let id = search.selection { proxy.scrollTo(id) }
      }
    }
    .card(padding: 5)
  }

  private func empty(_ title: LocalizedStringKey, _ hint: LocalizedStringKey) -> some View {
    VStack(spacing: 6) {
      Text(title).font(.callout.weight(.semibold))
      Text(hint)
        .font(.caption)
        .foregroundStyle(.secondary)
        .multilineTextAlignment(.center)
    }
    .frame(maxWidth: .infinity)
    .padding(.vertical, 18)
    .card()
  }

  private func move(_ step: Int) {
    let ids = results.map(\.id)
    guard let current = selectedID, let i = ids.firstIndex(of: current) else { return }
    search.selection = ids[(i + step + ids.count) % ids.count]
    search.keyboardMoves += 1
  }

  private func openSelected() {
    if let app = results.first(where: { $0.id == selectedID }) { open(app) }
  }

  /// Switch-type apps flip on or off; the rest open their window, starting first if needed.
  private func open(_ app: LauncherEntry) {
    if app.isSwitch {
      if let toggle = state.switches[app.id] { toggle.set(!toggle.isOn) }
    } else {
      NotificationCenter.default.post(name: .kitbagOpenPopup, object: app.id)
    }
  }
}

@MainActor private final class LauncherSearch: ObservableObject {
  @Published var query = ""
  @Published var selection: String?
  /// Counts arrow-key moves, so only those scroll the list (not the pointer).
  @Published var keyboardMoves = 0
}

/// Icon, name and what it does (or what it is doing), then the app's options on the right.
private struct LauncherRow: View {
  let app: LauncherEntry
  let toggle: ToolSwitch?
  let selected: Bool
  let open: () -> Void

  private var activity: ToolActivity { app.service ? toggle?.activity() ?? .stopped : .stopped }

  /// What a service is doing changes by itself, so these parts look again every second.
  @ViewBuilder private func live<V: View>(@ViewBuilder _ content: @escaping () -> V) -> some View {
    if app.service {
      TimelineView(.periodic(from: .now, by: 1)) { _ in content() }
    } else {
      content()
    }
  }

  var body: some View {
    HStack(spacing: 8) {
      // The left part opens the app; the controls on the right do their own thing.
      Button(action: open) {
        HStack(spacing: 10) {
          icon
          VStack(alignment: .leading, spacing: 1) {
            Text(app.name).font(.callout.weight(.medium)).lineLimit(1)
            live { subtitle }.font(.caption).lineLimit(1)
          }
          Spacer(minLength: 4)
        }
        .frame(maxHeight: .infinity)
        .contentShape(Rectangle())
      }
      .buttonStyle(PressableStyle())
      controls
    }
    .padding(.horizontal, 7)
    .background(
      Color.primary.opacity(selected ? 0.075 : 0),
      in: RoundedRectangle(cornerRadius: KitbagUI.innerRadius, style: .continuous))
  }

  private var icon: some View {
    Image(systemName: app.symbol)
      .font(.system(size: 14, weight: .medium))
      .foregroundStyle(.white)
      .frame(width: 30, height: 30)
      .background(app.tint.gradient, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
  }

  @ViewBuilder private var subtitle: some View {
    if let error = toggle?.error {
      Text(error).foregroundStyle(KitbagUI.danger).help(error)
    } else if activity.isRunning {
      HStack(spacing: 4) {
        StatusDot(color: KitbagUI.success, active: true, size: 5)
        if let detail = toggle?.detail { detail() } else { Text(activity.label) }
      }
      .foregroundStyle(KitbagUI.success)
    } else if let problem = activity.detail {
      Text(problem).foregroundStyle(KitbagUI.warning)
    } else {
      Text(app.summary).foregroundStyle(.secondary)
    }
  }

  private var controls: some View {
    HStack(spacing: 2) {
      if !app.isSwitch {
        live {
          if activity.isRunning {
            action("stop.fill", tint: KitbagUI.danger, help: "Stop") { toggle?.stop() }
          } else if app.canStart {
            action("play.fill", tint: KitbagUI.success, help: "Start") { toggle?.start() }
          }
        }
      }
      if app.id == "dictation" {
        action("clock.arrow.circlepath", help: "History") {
          NotificationCenter.default.post(name: .kitbagOpenHistory, object: app.id)
        }
      }
      if app.hasSettings {
        action("gearshape", help: "Settings") {
          NotificationCenter.default.post(name: .kitbagOpenSettings, object: app.id)
        }
      }
      if let toggle, let accessory = toggle.accessory {
        accessory(toggle.isOn, toggle.set)
          .frame(width: 26, height: 24)
      }
      // One fixed-width slot at the end, so switches and arrows line up down the list.
      Group {
        if app.isSwitch {
          Toggle(
            app.name,
            isOn: Binding(get: { toggle?.isOn == true }, set: { toggle?.set($0) })
          )
          .labelsHidden()
          .toggleStyle(.switch)
          .controlSize(.mini)
        } else {
          action("arrow.up.forward", help: "Open", action: open)
        }
      }
      .frame(width: 34, alignment: .trailing)
    }
  }

  private func action(
    _ symbol: String, tint: Color = .secondary, help: LocalizedStringKey,
    action: @escaping () -> Void
  ) -> some View {
    Button(action: action) {
      Image(systemName: symbol)
        .font(.system(size: 11.5, weight: .medium))
        .foregroundStyle(tint)
        .frame(width: 26, height: 24)
        .contentShape(Rectangle())
    }
    .buttonStyle(PressableStyle())
    .hoverHighlight(cornerRadius: 6)
    .help(help)
    .accessibilityLabel(help)
  }
}
