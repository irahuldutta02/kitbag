import AppKit
import KitbagCore
import SwiftUI

extension ToolManager {
  /// The switch of one of the small apps, the same one in the Apps list and on the app's own page.
  /// It decides whether the app shows in the Apps tab. An app with a page that only runs in the
  /// background (Dictation) is turned on and off with it instead, and stays listed.
  func appSwitch(_ id: String, _ layout: LauncherLayout) -> Binding<Bool> {
    guard LauncherLayout.catalog.contains(where: { $0.id == id && $0.isSwitch && $0.hasSettings }) else {
      return Binding(get: { layout.isVisible(id) }, set: { layout.setVisible(id, $0) })
    }
    return Binding(
      get: { self.isEnabled(id) },
      set: { on in
        if on && !layout.isVisible(id) { layout.setVisible(id, true) }
        self.setEnabled(id, on)
      })
  }
}

/// The Apps page: every Kitbag app in one list. Drag a row to set its place, the switch shows or
/// hides it (see `appSwitch`), and Settings opens that app's own page.
struct AppsArranger: View {
  @ObservedObject var layout: LauncherLayout
  @ObservedObject var nav: SettingsNav
  @ObservedObject var manager: ToolManager
  @StateObject private var drag = RowDrag()

  var body: some View {
    Section {
      ForEach(layout.all) { app in row(app) }
    } header: {
      Text("Apps in the Apps tab")
    }
  }

  private func row(_ app: LauncherEntry) -> some View {
    HStack(spacing: 12) {
      // Everything left of the controls picks the row up.
      HStack(spacing: 12) {
        grip
        Look.tile(Image(systemName: app.symbol).font(.system(size: 13, weight: .medium)), app.tint, size: 28)
        Text(app.name).font(.callout.weight(.medium))
        Spacer(minLength: 8)
      }
      .overlay(DragArea(id: app.id, drag: drag, layout: layout))
      if app.hasSettings {
        Button {
          nav.page = app.id
        } label: {
          Label("Settings", systemImage: "chevron.right")
            .labelStyle(TrailingIconLabelStyle())
        }
        .controlSize(.small)
      }
      Toggle(app.name, isOn: manager.appSwitch(app.id, layout))
        .labelsHidden()
        .toggleStyle(.switch)
    }
    .padding(.vertical, 2)
    .opacity(drag.id == app.id ? 0.45 : 1)
    .accessibilityAction(named: "Move up") { layout.move(app.id, by: -1) }
    .accessibilityAction(named: "Move down") { layout.move(app.id, by: 1) }
  }

  /// Six dots, the usual sign that a row can be dragged.
  private var grip: some View {
    HStack(spacing: 2.5) {
      ForEach(0..<2, id: \.self) { _ in
        VStack(spacing: 2.5) {
          ForEach(0..<3, id: \.self) { _ in Circle().frame(width: 2.5, height: 2.5) }
        }
      }
    }
    .foregroundStyle(.tertiary)
    .accessibilityHidden(true)
  }
}

/// The row being dragged, and where every row's drag area is.
@MainActor
final class RowDrag: ObservableObject {
  @Published var id: String?
  let areas = NSMapTable<NSString, NSView>.strongToWeakObjects()

  /// The app whose row is level with this point in the window.
  func app(at point: NSPoint) -> String? {
    let ids = areas.keyEnumerator().allObjects.compactMap { $0 as? NSString }
    return ids.first { id in
      guard let view = areas.object(forKey: id), view.window != nil else { return false }
      let frame = view.convert(view.bounds, to: nil)
      return point.y >= frame.minY && point.y <= frame.maxY
    } as String?
  }
}

/// An AppKit view, because the window moves when its background is dragged: this one opts out.
private struct DragArea: NSViewRepresentable {
  let id: String
  let drag: RowDrag
  let layout: LauncherLayout

  func makeNSView(context: Context) -> Area { Area() }

  func updateNSView(_ view: Area, context: Context) {
    view.id = id
    view.drag = drag
    view.layout = layout
    drag.areas.setObject(view, forKey: id as NSString)
  }

  final class Area: NSView {
    var id = ""
    var drag: RowDrag?
    var layout: LauncherLayout?

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .openHand) }
    override func mouseDown(with event: NSEvent) {}  // claims the drag that follows

    override func mouseDragged(with event: NSEvent) {
      guard let drag, let layout else { return }
      if drag.id == nil {
        drag.id = id
        NSCursor.closedHand.push()
      }
      guard let target = drag.app(at: event.locationInWindow), target != id,
        let index = layout.order.firstIndex(of: target)
      else { return }
      layout.move(id, to: index)
    }

    override func mouseUp(with event: NSEvent) {
      guard drag?.id != nil else { return }
      drag?.id = nil
      NSCursor.pop()
    }
  }
}

private struct TrailingIconLabelStyle: LabelStyle {
  func makeBody(configuration: Configuration) -> some View {
    HStack(spacing: 4) {
      configuration.title
      configuration.icon.font(.system(size: 9, weight: .bold))
    }
  }
}
