import AppKit

/// The blurred background of the menu when it can't be a real popover (over a full-screen app, where
/// the menu bar is hidden): the same shape, with the arrow pointing up at the menu bar icon.
final class ArrowBackdrop: NSVisualEffectView {
  static let arrowHeight: CGFloat = 12
  private static let arrowHalfWidth: CGFloat = 14
  private static let radius: CGFloat = 16

  /// Where the arrow's tip sits, from the left edge.
  var arrowX: CGFloat = 0 { didSet { reshape() } }

  override func setFrameSize(_ size: NSSize) {
    super.setFrameSize(size)
    reshape()
  }

  private func reshape() {
    maskImage = Self.mask(size: bounds.size, arrowX: arrowX)
    window?.invalidateShadow()
  }

  static func mask(size: NSSize, arrowX: CGFloat) -> NSImage {
    NSImage(size: size, flipped: false) { rect in
      let top = rect.height - arrowHeight
      let inset = radius + arrowHalfWidth
      let x = min(max(arrowX, inset), rect.width - inset)
      NSColor.black.setFill()
      NSBezierPath(
        roundedRect: NSRect(x: 0, y: 0, width: rect.width, height: top), xRadius: radius,
        yRadius: radius
      ).fill()
      let arrow = NSBezierPath()
      arrow.move(to: NSPoint(x: x - arrowHalfWidth, y: top))
      arrow.curve(
        to: NSPoint(x: x, y: rect.height), controlPoint1: NSPoint(x: x - 6, y: top),
        controlPoint2: NSPoint(x: x - 4, y: rect.height))
      arrow.curve(
        to: NSPoint(x: x + arrowHalfWidth, y: top),
        controlPoint1: NSPoint(x: x + 4, y: rect.height), controlPoint2: NSPoint(x: x + 6, y: top))
      arrow.close()
      arrow.fill()
      return true
    }
  }
}
