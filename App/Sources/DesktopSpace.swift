import AppKit

/// Keeps the window out of another app's full-screen Space. A window opened while one is showing is
/// created inside it (a window can't tell macOS which Space it wants), and Kitbag's own menu panel
/// being there means macOS doesn't switch away either. So the window is moved to a normal desktop,
/// and macOS then switches to that desktop.
/// The calls are looked up by name (they are not in the public headers); without them nothing changes.
@MainActor
enum DesktopSpace {
  private typealias Connection = @convention(c) () -> Int32
  private typealias ActiveSpace = @convention(c) (Int32) -> UInt64
  private typealias SpaceType = @convention(c) (Int32, UInt64) -> Int32
  private typealias MoveWindows = @convention(c) (Int32, CFArray, UInt64) -> Void
  private typealias DisplaySpaces = @convention(c) (Int32) -> Unmanaged<CFArray>?
  private typealias ShowSpace = @convention(c) (Int32, CFString, UInt64) -> Void

  private static func symbol<T>(_ name: String) -> T? {
    dlsym(UnsafeMutableRawPointer(bitPattern: -2), name).map { unsafeBitCast($0, to: T.self) }  // RTLD_DEFAULT
  }
  private static let connection: Connection? = symbol("CGSMainConnectionID")
  private static let activeSpace: ActiveSpace? = symbol("CGSGetActiveSpace")
  private static let spaceType: SpaceType? = symbol("CGSSpaceGetType")
  private static let moveWindows: MoveWindows? = symbol("CGSMoveWindowsToManagedSpace")
  private static let displaySpaces: DisplaySpaces? = symbol("CGSCopyManagedDisplaySpaces")
  private static let showSpace: ShowSpace? = symbol("CGSManagedDisplaySetCurrentSpace")

  /// The Space on screen now and whether it is a normal desktop (type 0; 4 is a full-screen app). nil if
  /// macOS doesn't offer the calls.
  private static func current() -> (space: UInt64, isDesktop: Bool)? {
    guard let connection, let activeSpace, let spaceType else { return nil }
    let c = connection()
    let space = activeSpace(c)
    return (space, spaceType(c, space) == 0)
  }

  static var isFullScreenSpaceActive: Bool { current().map { !$0.isDesktop } ?? false }

  /// The first normal desktop on the display that is showing now.
  private static func firstDesktop(of active: UInt64) -> (display: String, space: UInt64)? {
    guard let connection, let displaySpaces,
      let displays = displaySpaces(connection())?.takeRetainedValue() as? [[String: Any]]
    else { return nil }
    func id(_ space: [String: Any]) -> UInt64? { (space["id64"] as? NSNumber)?.uint64Value }
    for display in displays {
      guard let name = display["Display Identifier"] as? String,
        let spaces = display["Spaces"] as? [[String: Any]], spaces.contains(where: { id($0) == active })
      else { continue }
      if let desktop = spaces.first(where: { ($0["type"] as? NSNumber)?.intValue == 0 }), let space = id(desktop) {
        return (name, space)
      }
    }
    return nil
  }

  /// Shows the window on a normal desktop, never inside the full-screen Space. The window is invisible
  /// while it is ordered front (so it is never seen in the wrong place), moved to a desktop at once,
  /// and revealed only after macOS has finished switching there.
  static func openOnDesktop(_ window: NSWindow) {
    guard let connection, let moveWindows, let now = current(), !now.isDesktop,
      let target = firstDesktop(of: now.space)
    else {
      window.alphaValue = 1
      NSApp.activate(ignoringOtherApps: true)
      window.makeKeyAndOrderFront(nil)
      return
    }
    window.alphaValue = 0
    NSApp.activate(ignoringOtherApps: true)
    window.makeKeyAndOrderFront(nil)
    moveWindows(connection(), [window.windowNumber] as CFArray, target.space)
    // Bringing the window forward again makes macOS switch to its desktop itself, with the usual
    // animation. Forcing the switch ourselves leaves the old screen showing for a moment.
    NSApp.activate(ignoringOtherApps: true)
    window.makeKeyAndOrderFront(nil)
    Task { @MainActor in
      for _ in 0..<12 {  // up to about 0.6 s for the switch
        if current()?.isDesktop == true { break }
        try? await Task.sleep(for: .milliseconds(50))
      }
      if current()?.isDesktop != true, let showSpace {  // macOS didn't switch: do it ourselves
        showSpace(connection(), target.display as CFString, target.space)
      }
      // Let the switch animation finish, so the window appears on the desktop, after the switch.
      try? await Task.sleep(for: .milliseconds(400))
      window.alphaValue = 1
      window.makeKeyAndOrderFront(nil)
    }
  }
}
