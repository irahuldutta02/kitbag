import AppKit

/// A window that shows on every desktop, full-screen apps included, and takes the keyboard without
/// activating Kitbag (activating can pull you to another desktop). Use it for every pop-up window.
public final class FloatingWindow: NSPanel {
  public init(size: NSSize, style: NSWindow.StyleMask) {
    super.init(
      contentRect: NSRect(origin: .zero, size: size), styleMask: style.union(.nonactivatingPanel),
      backing: .buffered, defer: false)
    collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
    isFloatingPanel = true
    level = .floating
    hidesOnDeactivate = false
    isReleasedWhenClosed = false
    animationBehavior = .none
  }

  public override var canBecomeKey: Bool { true }
  public override var canBecomeMain: Bool { true }
}
