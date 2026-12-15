import AppKit
import Combine
import KitbagCore
import SwiftUI

@MainActor final class ScriptWindowState: ObservableObject {
  /// Off by default: Script Runner is a normal window. The pin button keeps it above other windows.
  @Published var pinned = false
}

/// Keeps the window out of another app's full-screen Space. A window opened while one is showing is
/// created inside it (a window can't tell macOS which Space it wants), and Kitbag's own menu panel
/// being there means macOS doesn't switch away either. So the window is moved to a normal desktop,
/// and macOS then switches to that desktop.
/// The calls are looked up by name (they are not in the public headers); without them nothing changes.
@MainActor
private enum DesktopSpace {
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

/// The Script Runner window: a normal, resizable window of its own (it can be minimised, made full
/// screen and moved between Spaces) that shows in the Dock and ⌘-Tab while it is open. There is only
/// ever this one window: closing it stops any running scripts and switches Script Runner off;
/// opening it again from Apps starts it fresh.
@MainActor
final class ScriptWindowController: NSObject, NSWindowDelegate {
  private let model: ScriptRunnerModel
  private let state = ScriptWindowState()
  private var window: ScriptWindow?
  private var pinObserver: AnyCancellable?
  private var closingForGood = false
  private var hideAfterFullScreen = false

  init(model: ScriptRunnerModel) { self.model = model }

  private func makeWindow() -> ScriptWindow {
    let w = ScriptWindow(
      contentRect: NSRect(x: 0, y: 0, width: 980, height: 680),
      styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
    w.title = String(localized: "Script Runner")
    w.model = model
    let host = NSHostingController(rootView: ScriptRunnerView(model: model, pin: state))
    host.sizingOptions = []
    w.contentViewController = host
    w.setContentSize(NSSize(width: 980, height: 680))
    w.contentMinSize = NSSize(width: 660, height: 440)
    w.isReleasedWhenClosed = false
    // The green button goes full screen. `.managed` keeps the window on a regular desktop: opening it
    // switches to that desktop instead of drawing over another app's full-screen space.
    w.collectionBehavior = [.fullScreenPrimary, .managed]
    w.delegate = self
    w.center()
    w.setFrameAutosaveName("KitbagScriptRunner")
    pinObserver = state.$pinned.receive(on: DispatchQueue.main).sink { [weak self] pinned in
      self?.window?.level = pinned ? .floating : .normal
    }
    return w
  }

  func show() {
    let w = window ?? makeWindow()
    window = w
    model.refresh()
    // A window of its own: Kitbag appears in the Dock and ⌘-Tab while it is open.
    NSApp.setActivationPolicy(.regular)
    if let screens = Optional(NSScreen.screens), !screens.contains(where: { $0.visibleFrame.intersects(w.frame) }) {
      w.center()
    }
    if w.isMiniaturized { w.deminiaturize(nil) }
    if DesktopSpace.isFullScreenSpaceActive {
      DesktopSpace.openOnDesktop(w)  // never show it inside a full-screen app's Space
    } else {
      NSApp.activate(ignoringOtherApps: true)
      w.makeKeyAndOrderFront(nil)
    }
  }

  /// Really closes the window (Script Runner is being switched off).
  func close() {
    closingForGood = true
    window?.close()
  }

  private func putAway() {
    model.shutDown()  // closing the window ends its scripts too
    window?.orderOut(nil)
    NSApp.setActivationPolicy(.accessory)  // back to a menu bar app: no Dock icon
    // Closing the window also switches Script Runner off, so it no longer shows as Running.
    DispatchQueue.main.async {
      NotificationCenter.default.post(name: .kitbagStopTool, object: "scriptrunner")
    }
  }

  func windowShouldClose(_ sender: NSWindow) -> Bool {
    if closingForGood { return true }
    let n = model.runningCount
    if n > 0,
      !Shell.confirm(
        n == 1 ? String(localized: "A script is still running.") : String(localized: "\(n) scripts are still running."),
        String(localized: "Closing Script Runner stops them."),
        action: String(localized: "Close and Stop"))
    {
      return false
    }
    if sender.styleMask.contains(.fullScreen) {
      hideAfterFullScreen = true
      sender.toggleFullScreen(nil)  // leave full screen first, then put it away
    } else {
      putAway()
    }
    return false
  }

  func windowDidExitFullScreen(_ notification: Notification) {
    if hideAfterFullScreen {
      hideAfterFullScreen = false
      putAway()
    }
  }

  func windowDidBecomeKey(_ notification: Notification) { model.refresh() }

  func windowDidResignKey(_ notification: Notification) {
    // Not while a dialog of ours is up: saving may itself be asking a question.
    if NSApp.modalWindow == nil { model.save() }
  }

  func windowWillClose(_ notification: Notification) {
    model.save()
    window?.contentViewController = nil
    window = nil
    pinObserver = nil
    NSApp.setActivationPolicy(.accessory)
  }
}

/// Kitbag has no menu bar menus, so the window handles its own keyboard shortcuts.
final class ScriptWindow: NSWindow {
  weak var model: ScriptRunnerModel?

  override var canBecomeKey: Bool { true }
  override var canBecomeMain: Bool { true }

  override func performKeyEquivalent(with event: NSEvent) -> Bool {
    let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
    if flags == [.command, .control], event.charactersIgnoringModifiers == "f" {
      toggleFullScreen(nil)
      return true
    }
    guard flags == .command, let key = event.charactersIgnoringModifiers?.lowercased() else {
      return super.performKeyEquivalent(with: event)
    }
    if let terminal = firstResponder as? ScriptTerminalView {
      switch key {
      case "c": terminal.copy(self); return true
      case "v": terminal.paste(self); return true
      case "a": terminal.selectAll(self); return true
      case "w":
        if let session = model?.session {
          model?.closeTab(session)
          return true
        }
      default: break
      }
    }
    if let number = Int(key), number > 0 {
      model?.selectTab(number - 1)
      return true
    }
    switch key {
    case "t": model?.runInNewTab()
    case "r": model?.run()
    case "s": model?.save()
    case ".": model?.stopSelected()
    case "n": model?.newScript()
    case "w": performClose(nil)
    case "m": miniaturize(nil)
    case "f" where firstResponder is NSTextView:
      let item = NSMenuItem()
      item.tag = NSTextFinder.Action.showFindInterface.rawValue
      (firstResponder as? NSTextView)?.performTextFinderAction(item)
    default: return super.performKeyEquivalent(with: event)
    }
    return true
  }
}
