import AppKit
import ApplicationServices
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers

/// What Help Me Write knows about where you were when you asked.
struct WritingContext {
  var app: NSRunningApplication?
  var appName = ""
  var windowTitle = ""
  var selection = ""
  var textBefore = ""
  var textAfter = ""
  /// The window in front, as a JPEG. Held in memory only.
  var screenshot: Data?
  /// A password field has the cursor: nothing is read, not even the screen.
  var isSecure = false
  /// Accessibility couldn't say what is selected, so ⌘C has to be tried.
  var needsCopy = false

  var isTerminal: Bool { Self.terminals.contains(app?.bundleIdentifier ?? "") }

  static let terminals: Set<String> = [
    "com.apple.Terminal", "com.googlecode.iterm2", "dev.warp.Warp-Stable", "net.kovidgoyal.kitty",
    "org.alacritty", "com.github.wez.wezterm", "com.mitchellh.ghostty",
  ]
}

/// Reads the selection, the text around the cursor and a picture of the window in front.
@MainActor
enum ContextReader {
  nonisolated static let selectionLimit = 12_000
  nonisolated static let beforeLimit = 3_000
  nonisolated static let afterLimit = 1_000
  /// The longest edge of the screenshot sent to the model.
  static let imageEdge: CGFloat = 1_568

  /// Everything Accessibility can tell at once, without touching the app.
  static func readText() -> WritingContext {
    var c = WritingContext()
    let app = NSWorkspace.shared.frontmostApplication
    c.app = app
    c.appName = app?.localizedName ?? ""
    guard AXIsProcessTrusted(), let app else { return c }
    let appElement = AXUIElementCreateApplication(app.processIdentifier)
    AXUIElementSetMessagingTimeout(appElement, 0.25)
    // Chromium and Electron apps keep their text hidden from Accessibility until asked.
    AXUIElementSetAttributeValue(appElement, "AXManualAccessibility" as CFString, kCFBooleanTrue)
    if let window = element(appElement, kAXFocusedWindowAttribute) {
      c.windowTitle = string(window, kAXTitleAttribute) ?? ""
    }
    guard let focused = element(appElement, kAXFocusedUIElementAttribute) else {
      c.needsCopy = true
      return c
    }
    AXUIElementSetMessagingTimeout(focused, 0.25)
    if string(focused, kAXSubroleAttribute) == kAXSecureTextFieldSubrole as String {
      c.isSecure = true
      return c
    }
    let selected = string(focused, kAXSelectedTextAttribute)
    c.selection = String((selected ?? "").prefix(selectionLimit))
    // Web pages often report an empty selection for text that is highlighted outside a field.
    let role = string(focused, kAXRoleAttribute) ?? ""
    c.needsCopy = selected == nil || (c.selection.isEmpty && role == "AXWebArea")
    if let value = string(focused, kAXValueAttribute), let range = selectedRange(focused) {
      (c.textBefore, c.textAfter) = around(value, range: range)
    }
    return c
  }

  /// The text just before and after the cursor or selection. `range` counts UTF-16 units, as
  /// Accessibility does.
  nonisolated static func around(_ value: String, range: CFRange) -> (before: String, after: String) {
    let text = value as NSString
    let start = max(0, min(range.location, text.length))
    let end = max(start, min(start + max(0, range.length), text.length))
    let before = text.substring(to: start)
    let after = text.substring(from: end)
    return (String(before.suffix(beforeLimit)), String(after.prefix(afterLimit)))
  }

  /// Copies the selection with ⌘C and puts the clipboard back. Call only once every modifier key is
  /// up, or the app would see ⌘⌥C.
  static func copySelection(from app: NSRunningApplication) async -> String {
    let pb = NSPasteboard.general
    let saved = Paster.snapshot()
    let before = pb.changeCount
    let source = CGEventSource(stateID: .privateState)
    for down in [true, false] {
      let e = CGEvent(keyboardEventSource: source, virtualKey: 8, keyDown: down)  // C
      e?.flags = .maskCommand
      e?.postToPid(app.processIdentifier)
    }
    for _ in 0..<16 {  // up to 0.4 s for a slow app
      if pb.changeCount != before { break }
      try? await Task.sleep(nanoseconds: 25_000_000)
    }
    guard pb.changeCount != before else { return "" }
    // VS Code copies the whole line when nothing is selected, and says so.
    let lineCopy = isEmptySelectionCopy(pb.data(forType: .init("org.chromium.web-custom-data")))
    let text = lineCopy ? "" : (pb.string(forType: .string) ?? "")
    Paster.restore(saved)
    return String(text.prefix(selectionLimit))
  }

  nonisolated static func isEmptySelectionCopy(_ data: Data?) -> Bool {
    guard let data, let marker = "\"isFromEmptySelection\":true".data(using: .utf16LittleEndian) else {
      return false
    }
    return data.range(of: marker) != nil
  }

  /// A picture of the window in front of `app`. Nil without Screen Recording access.
  static func screenshot(of app: NSRunningApplication) async -> Data? {
    guard CGPreflightScreenCaptureAccess() else { return nil }
    // Front to back, so the first ordinary window of the app is the one being used.
    let list =
      CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
      as? [[String: Any]] ?? []
    let front = list.first {
      ($0[kCGWindowOwnerPID as String] as? pid_t) == app.processIdentifier
        && ($0[kCGWindowLayer as String] as? Int) == 0
        && (($0[kCGWindowBounds as String] as? [String: CGFloat])?["Height"] ?? 0) > 80
    }
    guard let id = front?[kCGWindowNumber as String] as? CGWindowID,
      let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true),
      let window = content.windows.first(where: { $0.windowID == id })
    else { return nil }
    let size = window.frame.size
    guard size.width > 0, size.height > 0 else { return nil }
    let scale = min(2, imageEdge / max(size.width, size.height))
    let config = SCStreamConfiguration()
    config.width = Int(size.width * scale)
    config.height = Int(size.height * scale)
    config.showsCursor = false
    let filter = SCContentFilter(desktopIndependentWindow: window)
    guard let image = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
    else { return nil }
    return jpeg(image)
  }

  private static func jpeg(_ image: CGImage) -> Data? {
    let data = NSMutableData()
    guard let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else {
      return nil
    }
    CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: 0.75] as CFDictionary)
    return CGImageDestinationFinalize(dest) ? data as Data : nil
  }

  private static func value(_ el: AXUIElement, _ attribute: String) -> CFTypeRef? {
    var out: CFTypeRef?
    return AXUIElementCopyAttributeValue(el, attribute as CFString, &out) == .success ? out : nil
  }

  private static func string(_ el: AXUIElement, _ attribute: String) -> String? {
    value(el, attribute) as? String
  }

  private static func element(_ el: AXUIElement, _ attribute: String) -> AXUIElement? {
    guard let v = value(el, attribute), CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
    return (v as! AXUIElement)
  }

  private static func selectedRange(_ el: AXUIElement) -> CFRange? {
    guard let v = value(el, kAXSelectedTextRangeAttribute), CFGetTypeID(v) == AXValueGetTypeID() else {
      return nil
    }
    var range = CFRange()
    return AXValueGetValue(v as! AXValue, .cfRange, &range) ? range : nil
  }
}
