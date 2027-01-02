import AppKit
import Carbon.HIToolbox
import SwiftUI

/// A borderless pop-up that takes the keyboard without making Kitbag the active app, so the app you
/// were typing in stays in front and receives the paste. Every key goes to `onKey`.
public final class CursorPanel: NSPanel {
  /// Sees every key before anything else and swallows it (for a pop-up that draws its own input).
  public var onKey: ((NSEvent) -> Void)?
  /// Sees every key first and says whether it used it. Keys it doesn't use go on to the focused
  /// control, so a real text field inside the pop-up works (paste, caret, selection, IME).
  public var onKeyHandled: ((NSEvent) -> Bool)?

  /// Sees modifier keys going down and up.
  public var onModifiers: ((NSEvent.ModifierFlags) -> Void)?

  public init<Content: View>(size: NSSize, radius: CGFloat = 14, content: Content) {
    super.init(
      contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel],
      backing: .buffered, defer: false)
    contentView = Self.backdrop(size: size, radius: radius, content: content)
    isFloatingPanel = true
    level = .popUpMenu
    hidesOnDeactivate = false
    isOpaque = false
    backgroundColor = .clear
    hasShadow = true
    isReleasedWhenClosed = false
    animationBehavior = .none
    collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
  }

  /// The rounded, blurred background of Kitbag's pop-ups with something on it. As a window's content
  /// view it also shapes the window and its shadow.
  public static func backdrop<Content: View>(size: NSSize, radius: CGFloat = 14, content: Content) -> NSView {
    let blur = NSVisualEffectView(frame: NSRect(origin: .zero, size: size))
    blur.material = .popover
    blur.blendingMode = .behindWindow
    blur.state = .active
    // A mask, not a layer's corner radius: only this shapes the window itself, and so its shadow.
    blur.maskImage = roundedMask(radius: radius)
    let host = NSHostingView(rootView: content)
    host.frame = blur.bounds
    host.autoresizingMask = [.width, .height]
    blur.addSubview(host)
    return blur
  }

  /// Stretches to any size with its corners kept.
  private static func roundedMask(radius: CGFloat) -> NSImage {
    let side = radius * 2 + 1
    let image = NSImage(size: NSSize(width: side, height: side), flipped: false) { rect in
      NSColor.black.setFill()
      NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
      return true
    }
    image.capInsets = NSEdgeInsets(top: radius, left: radius, bottom: radius, right: radius)
    image.resizingMode = .stretch
    return image
  }

  public override var canBecomeKey: Bool { true }
  public override var canBecomeMain: Bool { false }
  public override func sendEvent(_ event: NSEvent) {
    if event.type == .flagsChanged { onModifiers?(event.modifierFlags) }
    guard event.type == .keyDown else { return super.sendEvent(event) }
    if let handled = onKeyHandled {
      if !handled(event) { super.sendEvent(event) }
    } else {
      onKey?(event)
    }
  }

  /// Puts the keyboard in the first text field, so typing goes there as soon as the pop-up opens.
  public func focusSearchField() {
    func find(_ v: NSView?) -> NSTextField? {
      guard let v else { return nil }
      if let f = v as? NSTextField, f.isEditable { return f }
      for sub in v.subviews { if let f = find(sub) { return f } }
      return nil
    }
    contentView?.layoutSubtreeIfNeeded()  // the first time, SwiftUI hasn't made the field yet
    if let f = find(contentView) {
      makeFirstResponder(f)
      f.currentEditor()?.selectAll(nil)
    }
  }
}

/// Where a pop-up at the cursor goes, and how what was picked in it reaches the app you were in.
@MainActor
public enum CursorPopup {
  /// The text cursor, or the mouse pointer if the app in front doesn't say where that is.
  public static func anchor() -> NSRect {
    CaretLocator.caretRect() ?? NSRect(origin: NSEvent.mouseLocation, size: .zero)
  }

  /// Under the anchor, or above it when there is no room, and always fully on its screen.
  public nonisolated static func frame(anchor: NSRect, size: NSSize, screens: [NSRect]) -> NSRect {
    let probe = NSPoint(x: anchor.minX, y: anchor.midY)
    guard
      let v = screens.first(where: { $0.insetBy(dx: -1, dy: -40).contains(probe) }) ?? screens.first
    else {
      return NSRect(origin: anchor.origin, size: size)
    }
    let gap: CGFloat = 6
    let margin: CGFloat = 8
    var o = NSPoint(x: anchor.minX, y: anchor.minY - gap - size.height)
    if o.y < v.minY + margin, anchor.maxY + gap + size.height <= v.maxY - margin {
      o.y = anchor.maxY + gap
    }
    o.x = max(v.minX + margin, min(o.x, v.maxX - size.width - margin))
    o.y = max(v.minY + margin, min(o.y, v.maxY - size.height - margin))
    return NSRect(origin: o, size: size)
  }

  /// Presses ⌘V in the app in front, once focus is back there after the pop-up closed.
  /// Needs Accessibility access.
  public static func pressPaste() {
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
      let src = CGEventSource(stateID: .combinedSessionState)
      for down in [true, false] {
        let e = CGEvent(keyboardEventSource: src, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: down)
        e?.flags = .maskCommand
        e?.post(tap: .cghidEventTap)
      }
    }
  }
}
