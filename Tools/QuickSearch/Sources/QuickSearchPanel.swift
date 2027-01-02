import AppKit
import Carbon.HIToolbox
import KitbagCore
import SwiftUI

/// The launcher's measurements. The window is exactly as tall as what it shows.
private enum Metrics {
  static let width: CGFloat = 720
  static let bar: CGFloat = 60
  static let row: CGFloat = 46
  static let answer: CGFloat = 68
  static let gap: CGFloat = 2
  static let inset: CGFloat = 8
  static let footer: CGFloat = 40
  static let radius: CGFloat = 18
  static let maxRows = 8

  static func height(_ hit: LauncherHit) -> CGFloat { hit.kind == .answer ? answer : row }

  /// Whole rows only, so nothing is cut off at the bottom.
  static func list(_ hits: [LauncherHit]) -> CGFloat {
    let shown = hits.prefix(maxRows)
    guard !shown.isEmpty else { return row + inset * 2 }  // "No results"
    return shown.reduce(0) { $0 + height($1) } + gap * CGFloat(shown.count - 1) + inset * 2
  }

  /// Just the search box until there is something to show.
  static func window(results: Bool, _ hits: [LauncherHit]) -> CGFloat {
    results ? bar + 1 + list(hits) + 1 + footer : bar
  }
}

/// The launcher's window. Built once and reused, so it shows instantly.
@MainActor
final class QuickSearchPanel {
  private unowned let model: QuickSearchModel
  private var panel: CursorPanel?
  private var clickMonitor: Any?
  private var resignObserver: NSObjectProtocol?

  init(model: QuickSearchModel) { self.model = model }

  var isShown: Bool { panel?.isVisible ?? false }

  func toggle() { isShown ? close() : show() }

  func show() {
    let p = panel ?? makePanel()
    panel = p
    model.prepare()  // also fits the window
    let mouse = NSEvent.mouseLocation
    if let v = (NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main)?.visibleFrame {
      // The box stays where it is; results grow downwards from it.
      let tallest = Metrics.bar + 2 + Metrics.footer + CGFloat(Metrics.maxRows) * (Metrics.row + Metrics.gap) + Metrics.inset * 2
      let top = max(v.minY + v.height * 0.8, min(v.minY + tallest + 8, v.maxY))
      p.setFrameTopLeftPoint(NSPoint(x: (v.midX - Metrics.width / 2).rounded(), y: top.rounded()))
    }
    p.makeKeyAndOrderFront(nil)
    p.focusSearchField()
    guard clickMonitor == nil else { return }
    clickMonitor = NSEvent.addGlobalMonitorForEvents(
      matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
    ) { [weak self] _ in MainActor.assumeIsolated { self?.close() } }
    resignObserver = NotificationCenter.default.addObserver(
      forName: NSWindow.didResignKeyNotification, object: p, queue: .main
    ) { [weak self] _ in MainActor.assumeIsolated { self?.close() } }
  }

  func close() {
    guard isShown else { return }
    if let clickMonitor { NSEvent.removeMonitor(clickMonitor) }
    clickMonitor = nil
    if let resignObserver { NotificationCenter.default.removeObserver(resignObserver) }
    resignObserver = nil
    panel?.orderOut(nil)
    model.closed()
  }

  private func fit() {
    guard let panel else { return }
    let height = Metrics.window(results: model.showsResults, model.hits)
    guard abs(panel.frame.height - height) > 0.5 else { return }
    var frame = panel.frame
    frame.origin.y = frame.maxY - height
    frame.size.height = height
    panel.setFrame(frame, display: true)
    panel.invalidateShadow()
  }

  /// Closes the window and lets go of its view, which refers back to the model.
  func teardown() {
    close()
    panel?.contentView = nil
    panel = nil
  }

  private func makePanel() -> CursorPanel {
    let p = CursorPanel(
      size: NSSize(width: Metrics.width, height: Metrics.bar), radius: Metrics.radius,
      content: QuickSearchView(model: model))
    model.onResults = { [weak self] in self?.fit() }
    p.onModifiers = { [weak self] in
      let numbers = $0.intersection([.command, .option, .control, .shift]) == .command
      if self?.model.showsNumbers != numbers { self?.model.showsNumbers = numbers }
    }
    p.onKeyHandled = { [weak self] in self?.handle($0) ?? false }
    p.setAccessibilityLabel(String(localized: "Search"))
    return p
  }

  /// True if the key was used here; anything else goes to the search box.
  private func handle(_ e: NSEvent) -> Bool {
    // While an input method is composing (Japanese, Chinese…), the keys are its own.
    let editor = panel?.firstResponder as? NSTextView
    if editor?.hasMarkedText() == true { return false }
    let mods = e.modifierFlags.intersection([.command, .option, .control, .shift])
    switch Int(e.keyCode) {
    case kVK_Escape:
      if model.query.isEmpty { close() } else { model.query = "" }
    case kVK_DownArrow: model.move(1)
    case kVK_UpArrow: model.move(-1)
    case kVK_Tab: model.move(mods.contains(.shift) ? -1 : 1)
    case kVK_Return, kVK_ANSI_KeypadEnter:
      _ = model.perform(mods == .command ? "⌘↵" : "↵")
    default:
      let typed = e.charactersIgnoringModifiers ?? ""
      if mods == .control, typed == "n" || typed == "p" {
        model.move(typed == "n" ? 1 : -1)
        return true
      }
      if mods == [.command, .shift], Int(e.keyCode) == kVK_ANSI_Comma { return model.perform("⌘⇧,") }
      guard mods == .command else { return false }
      if let n = Int(typed), (1...9).contains(n) {
        guard model.hits.indices.contains(n - 1) else { return true }
        model.selection = n - 1
        _ = model.perform("↵")
      } else if typed == "c", (editor?.selectedRange().length ?? 0) == 0, let hit = model.selected {
        model.copy(hit)
      } else if typed == "q" || typed == "u" {
        return model.perform("⌘" + typed.uppercased())
      } else if typed == "," {
        close()
        NotificationCenter.default.post(name: .kitbagOpenSettings, object: "quicksearch")
      } else {
        return false  // ⌘V, ⌘A and the rest belong to the search box
      }
    }
    return true
  }
}

// MARK: Views

struct QuickSearchView: View {
  @ObservedObject var model: QuickSearchModel
  @Environment(\.colorScheme) private var scheme

  var body: some View {
    VStack(spacing: 0) {
      bar
      if model.showsResults {
        line
        if model.hits.isEmpty {
          Text("No results for “\(model.query)”")
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .frame(maxWidth: .infinity)
            .frame(height: Metrics.list([]))
        } else {
          list.frame(height: Metrics.list(model.hits))
        }
        line
        footer
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    .background { GlassTint() }  // follows Settings ▸ Surface translucency
    .overlay(
      RoundedRectangle(cornerRadius: Metrics.radius, style: .circular)
        .strokeBorder(scheme == .dark ? Color.white.opacity(0.16) : Color.black.opacity(0.1), lineWidth: 1))
  }

  private var line: some View { Rectangle().fill(Color.primary.opacity(0.08)).frame(height: 1) }

  private var bar: some View {
    HStack(spacing: 14) {
      Image(systemName: "magnifyingglass")
        .font(.system(size: 19, weight: .medium))
        .foregroundStyle(.secondary)
        .accessibilityHidden(true)
      TextField("Search apps, files and settings", text: $model.query)
        .textFieldStyle(.plain)
        .font(.system(size: 21))
      if !model.query.isEmpty {
        Button { model.query = "" } label: {
          Image(systemName: "xmark.circle.fill").font(.system(size: 15)).foregroundStyle(.tertiary)
        }
        .buttonStyle(.plain)
        .focusable(false)
        .accessibilityLabel("Clear search")
      }
    }
    .padding(.horizontal, 20)
    .frame(height: Metrics.bar)
  }

  private var list: some View {
    ScrollViewReader { proxy in
      ScrollView {
        LazyVStack(spacing: Metrics.gap) {
          ForEach(Array(model.hits.enumerated()), id: \.element.id) { index, hit in
            HitRow(
              model: model, hit: hit, selected: index == model.selection,
              number: model.showsNumbers && index < 9 ? index + 1 : nil
            )
            .onHover { if $0 { model.hover(index) } }
            .onTapGesture {
              model.selection = index
              _ = model.perform("↵")
            }
            .id(hit.id)
          }
        }
        .padding(Metrics.inset)
        .id("all")
      }
      .scrollIndicators(.never)
      .onChange(of: model.keyboardMoves) { _, _ in
        // The ends show their margin too; anything between only needs to be in sight.
        if model.selection == 0 {
          proxy.scrollTo("all", anchor: .top)
        } else if model.selection == model.hits.count - 1 {
          proxy.scrollTo("all", anchor: .bottom)
        } else if let hit = model.selected {
          proxy.scrollTo(hit.id)
        }
      }
      .onChange(of: model.query) { _, _ in proxy.scrollTo("all", anchor: .top) }
    }
  }

  /// What can be done with the picked result; each can be clicked too.
  private var footer: some View {
    HStack(spacing: 4) {
      Button {
        NotificationCenter.default.post(name: .kitbagOpenSettings, object: "quicksearch")
      } label: {
        Image(systemName: "gearshape").font(.system(size: 13)).foregroundStyle(.secondary).frame(width: 28, height: 28)
      }
      .buttonStyle(PressableStyle())
      .hoverHighlight()
      .help("Search settings (⌘,)")
      .accessibilityLabel("Search settings")
      Spacer()
      if let hit = model.selected {
        ForEach(model.actions(for: hit).reversed()) { action in
          Button(action: action.run) {
            HStack(spacing: 6) {
              Text(action.title)
                .font(.system(size: 12, weight: action.key == "↵" ? .semibold : .regular))
                .foregroundStyle(action.key == "↵" ? .primary : .secondary)
              KeycapBadge(action.key)
            }
            .padding(.horizontal, 7)
            .frame(height: 28)
            .contentShape(Rectangle())
          }
          .buttonStyle(PressableStyle())
          .hoverHighlight()
        }
      }
    }
    .focusable(false)
    .padding(.horizontal, 8)
    .frame(height: Metrics.footer)
    .background(Color.primary.opacity(0.03))
  }
}

private struct HitRow: View {
  @ObservedObject var model: QuickSearchModel
  let hit: LauncherHit
  let selected: Bool
  let number: Int?

  var body: some View {
    HStack(spacing: 12) {
      icon.frame(width: 30, height: 30)
      if hit.kind == .answer { answer } else { names }
      Spacer(minLength: 12)
      status
      if let number {
        KeycapBadge("⌘\(number)")
      } else if model.activities[hit.id] == nil {
        Text(model.kindName(hit)).font(.system(size: 12)).foregroundStyle(.tertiary).lineLimit(1).fixedSize()
      }
    }
    .padding(.horizontal, 10)
    .frame(height: Metrics.height(hit))
    .background(
      Color.primary.opacity(selected ? 0.1 : 0), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
    .contentShape(Rectangle())
    .accessibilityElement(children: .contain)
    .accessibilityAddTraits(selected ? .isSelected : [])
  }

  private var names: some View {
    HStack(alignment: .firstTextBaseline, spacing: 8) {
      Text(hit.title).font(.system(size: 14, weight: .medium)).lineLimit(1).layoutPriority(1)
      Text(hit.subtitle).font(.system(size: 12.5)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
    }
    .accessibilityElement(children: .combine)
    .accessibilityAddTraits(.isButton)
    .accessibilityAction { model.open(hit) }
  }

  private var answer: some View {
    VStack(alignment: .leading, spacing: 1) {
      Text(hit.subtitle).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1)
      Text(hit.title).font(.system(size: 24, weight: .semibold, design: .rounded)).lineLimit(1).minimumScaleFactor(0.5)
    }
    .accessibilityElement(children: .combine)
  }

  /// Whether it is running, and for Kitbag's own apps the buttons to change that.
  @ViewBuilder private var status: some View {
    if let activity = model.activities[hit.id] {
      dot(activity.isRunning, activity.label, problem: !activity.isRunning && activity.detail != nil)
      ForEach(model.actions(for: hit).filter { $0.key != "⌘⇧," }) { RowButton(action: $0) }
    } else if hit.kind == .app, let path = hit.target, model.openApps.contains(path) {
      dot(true, String(localized: "Running"))
    }
  }

  private func dot(_ on: Bool, _ label: String, problem: Bool = false) -> some View {
    let color = on ? KitbagUI.success : KitbagUI.warning
    return HStack(spacing: 4) {
      StatusDot(color: on || problem ? color : .secondary.opacity(0.55), active: on, size: 6)
      Text(label).font(.system(size: 12)).foregroundStyle(on || problem ? AnyShapeStyle(color) : AnyShapeStyle(.tertiary))
    }
    .lineLimit(1)
    .fixedSize()
    .accessibilityElement(children: .combine)
  }

  @ViewBuilder private var icon: some View {
    if let path = hit.icon {
      Image(nsImage: FileIcons.icon(path)).resizable()
    } else {
      Image(systemName: model.symbol(for: hit))
        .font(.system(size: 13.5, weight: .medium))
        .foregroundStyle(.white)
        .frame(width: 27, height: 27)
        .background(model.tint(for: hit).gradient, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
    }
  }
}

/// Open, Start or Stop, on the row of an app that runs in the background.
private struct RowButton: View {
  let action: HitAction

  private var look: (symbol: String, color: Color) {
    switch action.role {
    case .normal: ("arrow.up.forward", .primary)
    case .start: ("play.fill", KitbagUI.success)
    case .stop: ("stop.fill", KitbagUI.danger)
    }
  }

  var body: some View {
    Button(action: action.run) {
      HStack(spacing: 4) {
        Image(systemName: look.symbol).font(.system(size: 9, weight: .bold))
        Text(action.title).font(.system(size: 11.5, weight: .medium))
      }
      .foregroundStyle(look.color)
      .padding(.horizontal, 9)
      .frame(height: 24)
      .background(look.color.opacity(0.13), in: Capsule())
      .contentShape(Capsule())
    }
    .buttonStyle(PressableStyle())
    .focusable(false)
    .fixedSize()
  }
}

/// Finder icons, kept for as long as there is memory to spare.
@MainActor
private enum FileIcons {
  private static let cache: NSCache<NSString, NSImage> = {
    let c = NSCache<NSString, NSImage>()
    c.countLimit = 120
    return c
  }()

  static func icon(_ path: String) -> NSImage {
    if let hit = cache.object(forKey: path as NSString) { return hit }
    let icon = NSWorkspace.shared.icon(forFile: path)
    icon.size = NSSize(width: 30, height: 30)
    cache.setObject(icon, forKey: path as NSString)
    return icon
  }
}
