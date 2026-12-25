import AppKit
import KitbagCore
import SwiftUI

/// What one tab is showing.
enum TabPage: Equatable {
  case newTab
  case settings
  case app(String)  // a standalone tool's id
}

/// Kitbag's own windows, which work like a browser's: each holds tabs, and every tab is Settings or a
/// standalone app. A new window opens full screen, on a desktop of its own; after that, apps open as
/// tabs of the window used last. The tabs are macOS window tabs, so right-click ▸ Move Tab to New Window, dragging
/// a tab between windows and Merge All Windows come with them.
@MainActor
final class Workspace: NSObject, NSWindowDelegate {
  private static let frameName = "KitbagWorkspace"
  private let manager: ToolManager
  private var windows: [WorkspaceWindow] = []
  private weak var lastKey: WorkspaceWindow?

  init(manager: ToolManager) {
    self.manager = manager
    super.init()
  }

  // MARK: Opening

  func isOpen(_ id: String) -> Bool { windows.contains { $0.page == .app(id) } }

  /// Shows the app's tab, opening one if there is none. More copies come from the New Tab page.
  func openApp(_ id: String) {
    if let existing = frontmost(where: { $0.page == .app(id) }) { return present(existing) }
    // A New Tab page in front is used up rather than left behind.
    if let front = frontWindow, front.page == .newTab {
      if show(.app(id), in: front) { present(front) }
      return
    }
    addTab(.app(id), to: frontWindow)
  }

  func openSettings(page: String?) {
    let existing = frontmost(where: { $0.page == .settings })
    let window = existing ?? addTab(.settings, to: frontWindow)
    guard let window else { return }
    if let page { window.nav?.page = page }
    present(window)
  }

  func reopen() {
    if let front = frontWindow { present(front) } else { openSettings(page: nil) }
  }

  /// A new tab next to `sibling`, or a new window if there is none.
  @discardableResult
  private func addTab(_ page: TabPage, to sibling: WorkspaceWindow?) -> WorkspaceWindow? {
    let window = makeWindow()
    guard show(page, in: window) else { return nil }
    windows.append(window)
    if let sibling {
      sibling.addTabbedWindow(window, ordered: .above)
      present(window)
    } else {
      // Kept apart even if macOS is set to always open windows as tabs.
      window.tabbingMode = .disallowed
      if !window.setFrameUsingName(Self.frameName) { window.center() }
      if let other = frontWindow(besides: window) {
        window.setFrameTopLeftPoint(NSPoint(x: other.frame.minX + 30, y: other.frame.maxY - 30))
      }
      present(window, fullScreen: true)
    }
    window.tabbingMode = .automatic
    // The tab bar, with its + button, shows even for a single tab.
    if window.tabGroup?.isTabBarVisible == false { window.toggleTabBar(nil) }
    return window
  }

  private func present(_ window: WorkspaceWindow, fullScreen: Bool = false) {
    // Kitbag appears in the Dock and ⌘-Tab while it has a window open.
    DockPreference.shared.apply(windowOpen: true)
    NSApp.dockTile.contentView = nil  // use the app's own icon, same as in Applications
    NSApp.dockTile.display()
    if window.isMiniaturized { window.deminiaturize(nil) }
    window.tabGroup?.selectedWindow = window
    if !NSScreen.screens.contains(where: { $0.visibleFrame.intersects(window.frame) }) { window.center() }
    if fullScreen {
      NSApp.activate(ignoringOtherApps: true)
      window.makeKeyAndOrderFront(nil)
      enterFullScreen(window)
    } else if DesktopSpace.isFullScreenSpaceActive, !window.styleMask.contains(.fullScreen) {
      DesktopSpace.openOnDesktop(window)  // never show it inside another app's full-screen Space
    } else {
      NSApp.activate(ignoringOtherApps: true)
      window.makeKeyAndOrderFront(nil)
    }
    updateVisibility()
  }

  /// macOS ignores the request while Kitbag is still becoming a normal app (with a Dock icon) or the
  /// window is still appearing, so ask again until it takes.
  private func enterFullScreen(_ window: WorkspaceWindow, attempts: Int = 8) {
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self, weak window] in
      guard let self, let window, window.isVisible, !window.styleMask.contains(.fullScreen) else { return }
      NSApp.activate(ignoringOtherApps: true)
      window.toggleFullScreen(nil)
      if attempts > 1 { self.enterFullScreen(window, attempts: attempts - 1) }
    }
  }

  private func makeWindow() -> WorkspaceWindow {
    let w = WorkspaceWindow(
      contentRect: NSRect(x: 0, y: 0, width: 980, height: 680),
      styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
      backing: .buffered, defer: false)
    w.workspace = self
    w.tabbingIdentifier = "KitbagWorkspace"
    w.isReleasedWhenClosed = false
    w.animationBehavior = .none
    w.titlebarAppearsTransparent = true  // the backdrop runs behind the title and the tabs
    w.isOpaque = false  // lets the frosted backdrop show the desktop
    w.backgroundColor = .clear
    // Stays on its own desktop: showing it again switches there.
    w.collectionBehavior = [.fullScreenPrimary, .managed]
    w.delegate = self
    return w
  }

  // MARK: Tab contents

  /// Puts `page` in the window's tab. False if the app couldn't be started.
  @discardableResult
  private func show(_ page: TabPage, in window: WorkspaceWindow) -> Bool {
    var tab: (any AppTab)?
    let title: String
    switch page {
    case .newTab:
      title = String(localized: "New Tab")
      tab = HostTab(
        NewTabView { [weak self, weak window] choice in
          guard let self, let window else { return }
          if self.show(choice, in: window) { self.updateVisibility() }
        })
    case .settings:
      title = String(localized: "Settings")
      let nav = SettingsNav()
      window.nav = nav
      tab = HostTab(
        SettingsView(manager: manager, nav: nav), minimumSize: NSSize(width: 820, height: 560))
    case .app(let id):
      title = LauncherLayout.catalog.first { $0.id == id }?.title ?? id
      if manager.active[id] == nil { manager.setEnabled(id, true) }  // opening an app switches it on
      tab = manager.active[id]?.makeAppTab()
    }
    guard let tab else {
      openSettings(page: { if case .app(let id) = page { id } else { nil } }())
      return false
    }
    window.shownTab?.closed()
    window.page = page
    window.shownTab = tab
    window.isShowingTab = false
    window.title = title

    // The same backdrop behind every tab, and behind the title bar.
    let glass = NSVisualEffectView(frame: window.contentView?.frame ?? .zero)
    glass.material = .underWindowBackground
    glass.blendingMode = .behindWindow
    glass.state = .active
    let tint = NSHostingView(rootView: GlassTint())  // follows Settings ▸ Surface translucency
    tint.sizingOptions = []
    tint.frame = glass.bounds
    tint.autoresizingMask = [.width, .height]
    glass.addSubview(tint)
    tab.view.translatesAutoresizingMaskIntoConstraints = false
    glass.addSubview(tab.view)
    window.contentView = glass
    // The app sits below the title and tab bar, whose height changes (full screen, tab bar).
    if let below = window.contentLayoutGuide as? NSLayoutGuide {
      NSLayoutConstraint.activate([
        tab.view.topAnchor.constraint(equalTo: below.topAnchor),
        tab.view.leadingAnchor.constraint(equalTo: glass.leadingAnchor),
        tab.view.trailingAnchor.constraint(equalTo: glass.trailingAnchor),
        tab.view.bottomAnchor.constraint(equalTo: glass.bottomAnchor),
      ])
    }
    fit(window, to: tab.minimumSize)
    return true
  }

  private func fit(_ window: NSWindow, to minimum: NSSize) {
    let header = (window.contentView?.frame.height ?? 0) - window.contentLayoutRect.height
    let smallest = NSSize(width: minimum.width, height: minimum.height + max(0, header))
    window.contentMinSize = smallest
    guard !window.styleMask.contains(.fullScreen), let size = window.contentView?.frame.size else { return }
    if size.width < smallest.width || size.height < smallest.height {
      window.setContentSize(
        NSSize(width: max(size.width, smallest.width), height: max(size.height, smallest.height)))
    }
  }

  // MARK: Commands

  func newTab(in window: WorkspaceWindow) { addTab(.newTab, to: window) }
  func newWindow() { addTab(.newTab, to: nil) }

  /// Closes, without asking, the tabs of a tool that has been switched off.
  func closeTabs(of id: String) {
    windows.filter { $0.page == .app(id) }.forEach { $0.close() }
  }

  // MARK: State

  private var frontWindow: WorkspaceWindow? { frontWindow(besides: nil) }

  private func frontWindow(besides excluded: WorkspaceWindow?) -> WorkspaceWindow? {
    let key = lastKey.flatMap { w in windows.contains(w) && w !== excluded ? w : nil }
    let any = key ?? windows.last { $0 !== excluded }
    return any.flatMap { ($0.tabGroup?.selectedWindow as? WorkspaceWindow) ?? $0 }
  }

  private func frontmost(where match: (WorkspaceWindow) -> Bool) -> WorkspaceWindow? {
    if let front = frontWindow, match(front) { return front }
    return windows.last(where: match)
  }

  /// Tells each tab whether it can be seen, so hidden ones switch off their camera and clocks.
  private func updateVisibility() {
    for window in windows {
      let selected = window.tabGroup?.selectedWindow ?? window
      let showing = selected === window && !window.isMiniaturized && window.isVisible
      guard showing != window.isShowingTab else { continue }
      window.isShowingTab = showing
      if showing { window.shownTab?.shown() } else { window.shownTab?.hidden() }
    }
    for d in manager.descriptors where d.standalone {
      let showing = windows.contains { $0.page == .app(d.id) && $0.isShowingTab }
      manager.setPopupOpen(d.id, showing)
    }
  }

  /// After the current event, once AppKit has finished moving tabs around.
  private func updateVisibilitySoon() {
    DispatchQueue.main.async { [weak self] in self?.updateVisibility() }
  }

  // MARK: NSWindowDelegate

  func windowDidBecomeKey(_ notification: Notification) {
    guard let window = notification.object as? WorkspaceWindow else { return }
    lastKey = window
    updateVisibility()
    updateVisibilitySoon()
    if window.isShowingTab { window.shownTab?.shown() }
  }

  func windowDidResignKey(_ notification: Notification) {
    (notification.object as? WorkspaceWindow)?.shownTab?.resignedKey()
    updateVisibilitySoon()
  }

  func windowDidChangeOcclusionState(_ notification: Notification) { updateVisibilitySoon() }
  func windowDidMiniaturize(_ notification: Notification) { updateVisibility() }
  func windowDidDeminiaturize(_ notification: Notification) { updateVisibility() }
  func windowDidMove(_ notification: Notification) { saveFrame(notification) }
  func windowDidEndLiveResize(_ notification: Notification) { saveFrame(notification) }

  private func saveFrame(_ notification: Notification) {
    guard let window = notification.object as? NSWindow, window.isVisible,
      !window.styleMask.contains(.fullScreen)
    else { return }
    window.saveFrame(usingName: Self.frameName)
  }

  func windowShouldClose(_ sender: NSWindow) -> Bool {
    (sender as? WorkspaceWindow)?.shownTab?.canClose() ?? true
  }

  func windowWillClose(_ notification: Notification) {
    guard let window = notification.object as? WorkspaceWindow, windows.contains(window) else { return }
    windows.removeAll { $0 === window }
    window.shownTab?.closed()
    window.shownTab = nil
    window.contentView = nil
    if case .app(let id) = window.page, !windows.contains(where: { $0.page == window.page }) {
      manager.setPopupOpen(id, false)
      // An app that runs in the background stops with its last tab, so it no longer shows as running.
      if LauncherLayout.catalog.first(where: { $0.id == id })?.service == true {
        DispatchQueue.main.async { [weak self] in
          guard let self, !self.windows.contains(where: { $0.page == .app(id) }) else { return }
          self.manager.setEnabled(id, false)
        }
      }
    }
    if windows.isEmpty {
      NSApp.dockTile.contentView = nil
      NSApp.dockTile.display()
      DockPreference.shared.apply(windowOpen: false)  // back to menu-bar only, unless kept in the Dock
    } else {
      updateVisibilitySoon()
    }
  }
}

/// A tab made of one SwiftUI view with nothing to start or stop.
@MainActor
private final class HostTab: AppTab {
  let view: NSView
  let minimumSize: NSSize

  init<V: View>(_ root: V, minimumSize: NSSize = NSSize(width: 660, height: 440)) {
    let host = NSHostingView(rootView: root)
    host.sizingOptions = []
    view = host
    self.minimumSize = minimumSize
  }
}

/// Kitbag has no menu bar menus, so the window handles the browser-like shortcuts itself.
final class WorkspaceWindow: NSWindow {
  weak var workspace: Workspace?
  var page: TabPage = .newTab
  var shownTab: (any AppTab)?
  var isShowingTab = false
  var nav: SettingsNav?

  override var canBecomeKey: Bool { true }
  override var canBecomeMain: Bool { true }

  /// The tab bar's + button.
  override func newWindowForTab(_ sender: Any?) { workspace?.newTab(in: self) }

  override func performKeyEquivalent(with event: NSEvent) -> Bool {
    if shownTab?.handleKey(event) == true { return true }
    let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
    let key = event.charactersIgnoringModifiers?.lowercased() ?? ""
    if flags == [.control] || flags == [.control, .shift], event.keyCode == 48 {  // ⌃⇥
      flags.contains(.shift) ? selectPreviousTab(nil) : selectNextTab(nil)
      return true
    }
    if flags == [.command, .control], key == "f" {
      toggleFullScreen(nil)
      return true
    }
    if flags == [.command, .shift] {
      switch key {
      case "[", "{": selectPreviousTab(nil)
      case "]", "}": selectNextTab(nil)
      default: return super.performKeyEquivalent(with: event)
      }
      return true
    }
    guard flags == .command else { return super.performKeyEquivalent(with: event) }
    if let number = Int(key), number > 0, let tabs = tabbedWindows {
      // As in a browser, ⌘9 is always the last tab.
      let index = number == 9 ? tabs.count - 1 : number - 1
      if tabs.indices.contains(index) { tabs[index].makeKeyAndOrderFront(nil) }
      return true
    }
    switch key {
    case "t": workspace?.newTab(in: self)
    case "n": workspace?.newWindow()
    case "w": performClose(nil)
    case "m": miniaturize(nil)
    default: return super.performKeyEquivalent(with: event)
    }
    return true
  }
}
