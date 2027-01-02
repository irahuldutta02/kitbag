import AppKit
import ApplicationServices
import KitbagCore

/// Moves the front app's window. Rust works out where to; macOS only lets Accessibility do it.
@MainActor
struct WindowMover {
  /// False if there is no window, or it can't be moved.
  func move(_ place: WindowPlace) -> Bool {
    guard let app = NSWorkspace.shared.frontmostApplication, let primary = NSScreen.screens.first else { return false }
    let element = AXUIElementCreateApplication(app.processIdentifier)
    var found: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, kAXFocusedWindowAttribute as CFString, &found) == .success,
      let found, CFGetTypeID(found) == AXUIElementGetTypeID()
    else { return false }
    let window = found as! AXUIElement
    var origin = CGPoint.zero
    var size = CGSize.zero
    guard read(window, kAXPositionAttribute, .cgPoint, &origin), read(window, kAXSizeAttribute, .cgSize, &size)
    else { return false }

    // Accessibility measures from the top left of the first screen; AppKit from its bottom left.
    let current = CGRect(origin: origin, size: size)
    func flipped(_ r: NSRect) -> CGRect {
      CGRect(x: r.minX, y: primary.frame.maxY - r.maxY, width: r.width, height: r.height)
    }
    func overlap(_ s: NSScreen) -> CGFloat {
      let shared = flipped(s.frame).intersection(current)
      return shared.isNull ? 0 : shared.width * shared.height
    }
    let screen = NSScreen.screens.max { overlap($0) < overlap($1) } ?? primary
    let target = placeWindow(
      place: place, window: Frame(current), screen: Frame(flipped(screen.visibleFrame)))

    // Size, place, then size again: a window is kept on its screen, so one of the steps alone can fall short.
    var newOrigin = CGPoint(x: target.x, y: target.y)
    var newSize = CGSize(width: target.width, height: target.height)
    _ = write(window, kAXSizeAttribute, .cgSize, &newSize)
    let moved = write(window, kAXPositionAttribute, .cgPoint, &newOrigin)
    _ = write(window, kAXSizeAttribute, .cgSize, &newSize)
    return moved
  }

  private func read<T: BitwiseCopyable>(_ e: AXUIElement, _ name: String, _ type: AXValueType, _ out: inout T) -> Bool {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(e, name as CFString, &value) == .success, let value,
      CFGetTypeID(value) == AXValueGetTypeID()
    else { return false }
    return AXValueGetValue(value as! AXValue, type, &out)
  }

  private func write<T: BitwiseCopyable>(_ e: AXUIElement, _ name: String, _ type: AXValueType, _ value: inout T) -> Bool {
    guard let v = AXValueCreate(type, &value) else { return false }
    return AXUIElementSetAttributeValue(e, name as CFString, v) == .success
  }
}

extension Frame {
  init(_ r: CGRect) { self.init(x: r.minX, y: r.minY, width: r.width, height: r.height) }
}
