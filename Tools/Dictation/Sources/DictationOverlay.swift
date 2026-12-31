import AppKit
import KitbagCore
import SwiftUI

/// What the floating pill shows.
@MainActor
final class OverlayState: ObservableObject {
  enum Mode: Equatable {
    case listening, processing
    case message(String, error: Bool)
  }
  @Published var mode: Mode = .listening {
    didSet { if mode != oldValue { announce(mode) } }
  }
  @Published var levels: [Float] = Array(repeating: 0, count: 28)

  /// The pill ignores the mouse and never takes focus, so VoiceOver would otherwise miss every change.
  private func announce(_ mode: Mode) {
    let text: String
    switch mode {
    case .listening: text = String(localized: "Listening")
    case .processing: text = String(localized: "Working")
    case .message(let message, _): text = message
    }
    NSAccessibility.post(
      element: NSApp as Any, notification: .announcementRequested,
      userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.high.rawValue])
  }

  func push(_ level: Float) {
    levels.removeFirst()
    levels.append(level)
  }

  func reset() {
    mode = .listening
    levels = Array(repeating: 0, count: levels.count)
  }
}

/// A small floating window at the bottom center of the active screen that never takes focus. It looks
/// like the Help Me Write window.
@MainActor
final class DictationOverlay {
  let state = OverlayState()
  private var panel: NSPanel?

  func show() {
    if panel == nil {
      let size = Self.size(for: .listening)
      let p = NSPanel(
        contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered,
        defer: false)
      p.contentView = CursorPanel.backdrop(size: size, content: OverlayView(state: state))
      p.isFloatingPanel = true
      p.level = .statusBar
      p.hidesOnDeactivate = false
      p.isOpaque = false
      p.backgroundColor = .clear
      p.hasShadow = true
      p.ignoresMouseEvents = true
      p.isReleasedWhenClosed = false
      p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
      p.animationBehavior = .none
      panel = p
    }
    guard let p = panel else { return }
    let size = Self.size(for: state.mode)
    let mouse = NSEvent.mouseLocation
    let screen =
      NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) })
      ?? NSScreen.main
      ?? NSScreen.screens.first
    guard let v = screen?.visibleFrame else { return }
    let targetFrame = NSRect(
      x: v.midX - size.width / 2,
      y: v.minY + 24,
      width: size.width,
      height: size.height
    )

    p.setFrame(targetFrame, display: true)
    p.orderFrontRegardless()
  }

  func hide() {
    panel?.orderOut(nil)
    panel?.contentView = nil
    panel = nil
  }

  static func size(for mode: OverlayState.Mode) -> NSSize {
    switch mode {
    case .listening: NSSize(width: 138, height: 44)
    case .processing: NSSize(width: 146, height: 44)
    case .message: NSSize(width: 388, height: 50)
    }
  }
}

struct OverlayView: View {
  @ObservedObject var state: OverlayState

  var body: some View {
    HStack(spacing: 10) {
      switch state.mode {
      case .listening:
        RecordingDot()
        Waveform(levels: state.levels, color: .primary)
      case .processing:
        ProgressView().controlSize(.small)
        Text("Working…")
          .font(.callout.weight(.medium))
      case .message(let text, let error):
        Image(systemName: error ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
          .foregroundStyle(error ? KitbagUI.warning : KitbagUI.success)
          .font(.system(size: 15, weight: .semibold))
        Text(text)
          .font(.callout.weight(.medium))
          .lineLimit(2)
          .minimumScaleFactor(0.84)
      }
    }
    .padding(.horizontal, 16)
    .frame(maxWidth: .infinity, maxHeight: .infinity)
  }
}

/// Red recording indicator.
private struct RecordingDot: View {
  var body: some View {
    Circle()
      .fill(KitbagUI.danger)
      .frame(width: 9, height: 9)
      .frame(width: 15, height: 15)
  }
}

/// Symmetric live audio bars that follow voice amplitude.
struct Waveform: View {
  let levels: [Float]
  var color = Color.white
  private let bars = 11
  private let envelope: [CGFloat] = [
    0.42, 0.62, 0.78, 0.90, 0.97, 1.0, 0.97, 0.90, 0.78, 0.62, 0.42,
  ]

  var body: some View {
    HStack(spacing: 3) {
      ForEach(0..<bars, id: \.self) { i in
        let idx = max(0, levels.count - 1 - abs(i - bars / 2) * 2)
        let level = CGFloat(levels[idx]) * envelope[i]
        Capsule()
          .fill(color.opacity(0.92))
          .frame(width: 3, height: 4 + level * 19)
      }
    }
  }
}
