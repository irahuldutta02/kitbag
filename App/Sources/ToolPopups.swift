import AppKit
import Combine
import KitbagCore
import SwiftUI

/// Opens a tool's view as its own small window. It starts pinned (above every other window, on all
/// Spaces); the pin button in its header unpins it, after which it closes when you click elsewhere.
@MainActor
final class ToolPopups: NSObject, NSWindowDelegate {
  private let manager: ToolManager
  private var panels: [String: PopupPanel] = [:]
  /// Set by the app: opens a standalone tool in a tab of a Kitbag window.
  var openInApp: ((String) -> Void)?

  init(manager: ToolManager) {
    self.manager = manager
    super.init()
  }

  func close(_ id: String) { panels[id]?.close() }

  /// The pop-up closes first, so the camera or a clock isn't running twice.
  private func moveToApp(_ id: String) {
    panels[id]?.close()
    openInApp?(id)
  }

  func open(_ id: String) {
    if let existing = panels[id] {
      existing.makeKeyAndOrderFront(nil)
      return
    }
    guard let d = manager.descriptors.first(where: { $0.id == id }), d.popsOut else { return }
    if manager.active[id] == nil { manager.setEnabled(id, true) }  // opening an app switches it on
    guard let tool = manager.active[id] else { return }
    if d.ownsWindow { return tool.openWindow() }

    let pin = PinState()
    // Measure the content on its own (no window, so no title bar inset), then freeze the size.
    let hostView = NSHostingView(
      rootView: PopupChrome(
        descriptor: d, content: tool.makeMenuView(), pin: pin, width: Self.width(id),
        openInApp: d.standalone ? { [weak self] in self?.moveToApp(id) } : nil))
    let size = hostView.fittingSize
    hostView.sizingOptions = []
    let panel = PopupPanel(
      contentRect: NSRect(origin: .zero, size: size),
      styleMask: [.titled, .closable, .fullSizeContentView, .nonactivatingPanel],
      backing: .buffered, defer: false)
    panel.toolID = id
    panel.pin = pin
    let glass = NSVisualEffectView(frame: NSRect(origin: .zero, size: size))
    glass.material = .hudWindow
    glass.blendingMode = .behindWindow
    glass.state = .active
    hostView.frame = glass.bounds
    hostView.autoresizingMask = [.width, .height]
    glass.addSubview(hostView)
    panel.contentView = glass
    panel.isOpaque = false
    panel.backgroundColor = .clear
    panel.hasShadow = true
    panel.titleVisibility = .hidden
    panel.titlebarAppearsTransparent = true
    panel.standardWindowButton(.miniaturizeButton)?.isHidden = true
    panel.standardWindowButton(.zoomButton)?.isHidden = true
    panel.isReleasedWhenClosed = false
    panel.hidesOnDeactivate = false
    panel.isMovableByWindowBackground = true
    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
    panel.isFloatingPanel = true
    panel.animationBehavior = .none
    panel.delegate = self
    panel.observePin()

    panel.setContentSize(size)
    panel.setAccessibilityLabel(LauncherLayout.catalog.first { $0.id == id }?.title ?? id)
    place(panel, id: id)
    panels[id] = panel
    manager.setPopupOpen(id, true)
    // Not activating Kitbag keeps you in the current Space, even a full-screen one.
    panel.makeKeyAndOrderFront(nil)
  }

  private static func originKey(_ id: String) -> String { "kitbag.popup.origin.\(id)" }

  /// Back where the person left it last time; otherwise top right of the screen the pointer is on.
  private func place(_ panel: PopupPanel, id: String) {
    if let saved = UserDefaults.standard.string(forKey: Self.originKey(id)) {
      let origin = NSPointFromString(saved)
      let frame = NSRect(origin: origin, size: panel.frame.size)
      if NSScreen.screens.contains(where: { $0.visibleFrame.intersects(frame.insetBy(dx: 20, dy: 20)) }) {
        panel.setFrameOrigin(origin)
        return
      }
    }
    let mouse = NSEvent.mouseLocation
    let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) }
      ?? NSScreen.main ?? NSScreen.screens.first
    if let v = screen?.visibleFrame {
      // Each window already open on this screen moves the next one down and left a little.
      let n = CGFloat(panels.values.filter { $0.screen == screen }.count)
      panel.setFrameTopLeftPoint(
        NSPoint(
          x: max(v.minX + 8, v.maxX - panel.frame.width - 24 - 30 * n),
          y: max(v.minY + panel.frame.height, v.maxY - 16 - 30 * n)))
    }
  }

  func windowDidMove(_ notification: Notification) {
    guard let panel = notification.object as? PopupPanel, let id = panel.toolID, panels[id] === panel
    else { return }
    UserDefaults.standard.set(NSStringFromPoint(panel.frame.origin), forKey: Self.originKey(id))
  }

  private static func width(_ id: String) -> CGFloat {
    [
      "dictation": 380, "calculator": 280, "speedtest": 340, "mirror": 328, "portmanager": 400, "snippets": 460,
      "uninstaller": 460,
    ][id] ?? 320
  }

  func windowDidResignKey(_ notification: Notification) {
    guard let panel = notification.object as? PopupPanel, panel.pin?.pinned == false else { return }
    panel.close()
  }

  func windowWillClose(_ notification: Notification) {
    guard let panel = notification.object as? PopupPanel, let id = panel.toolID else { return }
    panels[id] = nil
    panel.contentView = nil  // lets the tool see its view go away (Mirror switches the camera off)
    manager.setPopupOpen(id, false)
  }
}

@MainActor final class PinState: ObservableObject {
  @Published var pinned = true
}

/// Header (icon, name, pin) above the tool's own view, under the window's close button.
private struct PopupChrome: View {
  let descriptor: ToolDescriptor
  let content: AnyView
  @ObservedObject var pin: PinState
  let width: CGFloat
  let openInApp: (() -> Void)?

  var body: some View {
    VStack(spacing: 0) {
      ZStack {
        Text(descriptor.name)  // centered title, like a native window; no icon
          .font(.system(size: 13, weight: .semibold))
          .foregroundStyle(.primary.opacity(0.9))
        HStack(spacing: 8) {
          Spacer()
        Button {
          pin.pinned.toggle()
        } label: {
          HStack(spacing: 4) {
            Image(systemName: pin.pinned ? "pin.fill" : "pin")
              .font(.system(size: 10, weight: .semibold))
              .rotationEffect(.degrees(pin.pinned ? 0 : 45))
            Text(pin.pinned ? "Pinned" : "Pin")
              .font(.system(size: 11, weight: .medium))
          }
          .foregroundStyle(pin.pinned ? Color.accentColor : Color.secondary)
          .padding(.horizontal, 9)
          .frame(height: 22)
          .background(
            pin.pinned ? Color.accentColor.opacity(0.16) : Color.primary.opacity(0.07), in: Capsule()
          )
          .overlay(
            Capsule().strokeBorder(
              pin.pinned ? Color.accentColor.opacity(0.35) : Color.primary.opacity(0.08),
              lineWidth: 0.5))
        }
        .buttonStyle(.plain)
        .help(pin.pinned ? "Pinned on top. Click to unpin" : "Pin on top")
        .accessibilityLabel(pin.pinned ? "Pinned on top. Unpin" : "Pin on top")
        }
      }
      .padding(.horizontal, 12)
      .frame(height: 30)  // same row as the close button

      content
        .padding(.horizontal, 14)
        .padding(.bottom, openInApp == nil ? 14 : 10)
        .padding(.top, 8)

      if let openInApp {
        Button(action: openInApp) {
          Label("Open in app", systemImage: "macwindow")
            .frame(maxWidth: .infinity)
        }
        .controlSize(.regular)
        .focusable(false)
        .help("Open in a tab of a Kitbag window")
        .padding(.horizontal, 14)
        .padding(.bottom, 14)
      }
    }
    .frame(width: width, alignment: .top)
    .overlay(alignment: .top) {  // hairline under the header
      Rectangle().fill(Color.primary.opacity(0.07)).frame(height: 0.5).offset(y: 30)
    }
    .background { GlassTint().ignoresSafeArea() }  // follows Settings ▸ Surface translucency
    .overlay(alignment: .bottom) { ToastOverlay() }
    .ignoresSafeArea(.container, edges: .top)  // header sits in the title bar row
  }
}

final class PopupPanel: NSPanel {
  var toolID: String?
  var pin: PinState?

  override var canBecomeKey: Bool { true }

  /// Esc closes a pop-up window like any other panel.
  override func cancelOperation(_ sender: Any?) { close() }

  /// Always above full-screen apps; pinning only decides whether it closes when you click elsewhere.
  @MainActor func observePin() { level = .floating }
}
