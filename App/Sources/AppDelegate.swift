import AppKit
import Apps
import Carbon.HIToolbox
import Dictation
import KitbagCore
import Snippets
import ScriptRunner
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate, NSWindowDelegate,
  NSToolbarDelegate
{
  let manager = ToolManager(descriptors: AllTools.descriptors)
  private var statusItem: NSStatusItem!
  private let popover = NSPopover()
  private var floatingPanel: MenuPanel?
  private var panelHost: NSHostingController<PopoverView>?
  private var panelResignObserver: NSObjectProtocol?
  private var panelOpenedAt = Date.distantPast
  private var panelTopEdge: CGFloat = 0
  private var panelCenterX: CGFloat = 0
  private var panelScreenFrame: NSRect = .zero
  /// Set while the panel hangs from the cursor rather than the menu bar icon.
  private let state = PopoverState()
  private let settingsNav = SettingsNav()
  private var settingsWindow: NSWindow?
  private var sizeObservation: NSKeyValueObservation?
  private var appearanceObservation: NSKeyValueObservation?
  private var outsideClickMonitor: Any?
  private lazy var popups = ToolPopups(manager: manager)

  private var isMenuShown: Bool { popover.isShown || (floatingPanel?.isVisible ?? false) }

  func applicationDidFinishLaunching(_ notification: Notification) {
    DictationRivals.install()
    AppearancePreference.shared.apply()
    if DockPreference.shared.on { NSApp.setActivationPolicy(.regular) }
    Diagnostics.shared.contextProvider = { [weak self] in
      guard let self else { return [] }
      let on = self.manager.enabledTools.map(\.descriptor.id).sorted().joined(separator: ", ")
      return ["tools enabled: \(on.isEmpty ? "none" : on)"]
    }
    manager.bootstrap()
    LauncherLayout.shared.onHide = { [weak self] id in self?.manager.setEnabled(id, false) }
    LauncherLayout.shared.onShow = { [weak self] id in
      if LauncherLayout.catalog.contains(where: { $0.id == id && $0.alwaysOn }) {
        self?.manager.setEnabled(id, true)
      }
    }
    for app in LauncherLayout.shared.visible where app.alwaysOn { manager.startQuietly(app.id) }
    // Data kept in files is offered even while its app is off; the rest comes from running tools.
    BackupCenter.shared.sectionsProvider = { [weak self] in
      (self?.manager.backupSections ?? [])
        + [SnippetsTool.dataBackup, DictationTool.dataBackup, ScriptRunnerTool.dataBackup]
    }
    BackupCenter.shared.schedule()
    showWelcomeOnFirstLaunch()
    EditShortcuts.install()
    Updater.shared.start()
    // After a drop (or a drag that left), show every tab again, staying on the shelf.
    NotificationCenter.default.addObserver(
      forName: .kitbagFileDropFinished, object: nil, queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated {
        guard let self, self.state.dropMode else { return }
        self.state.selected =
          self.manager.enabledTools.first { $0.tool.acceptsFileDrops }?
          .descriptor.id
        self.state.dropMode = false
      }
    }
    NotificationCenter.default.addObserver(forName: .kitbagCloseMenu, object: nil, queue: .main) {
      [weak self] _ in
      MainActor.assumeIsolated { self?.closeMenu() }
    }
    NotificationCenter.default.addObserver(forName: .kitbagOpenTab, object: nil, queue: .main) {
      [weak self] note in
      let tabID = note.object as? String
      MainActor.assumeIsolated {
        guard let self, let tabID else { return }
        if self.isMenuShown && self.state.selected == tabID {
          self.closeMenu()
        } else {
          self.state.selected = tabID
          if self.popover.isShown {
            self.popover.contentViewController?.view.window?.makeKey()
          } else if let panel = self.floatingPanel, panel.isVisible {
            panel.makeKeyAndOrderFront(nil)
          } else {
            // Global shortcuts use a floating panel instead of NSPopover so auto-hiding
            // menu bars and full-screen Spaces never immediately dismiss the menu.
            self.showFloatingPanel()
          }
        }
      }
    }
    NotificationCenter.default.addObserver(forName: .kitbagOpenPopup, object: nil, queue: .main) {
      [weak self] note in
      let id = note.object as? String
      MainActor.assumeIsolated {
        guard let self, let id else { return }
        self.closeMenu()
        self.popups.open(id)
      }
    }
    NotificationCenter.default.addObserver(forName: .kitbagStopTool, object: nil, queue: .main) {
      [weak self] note in
      let id = note.object as? String
      MainActor.assumeIsolated {
        guard let id else { return }
        self?.manager.setEnabled(id, false)
      }
    }
    NotificationCenter.default.addObserver(forName: .kitbagOpenHistory, object: nil, queue: .main) {
      [weak self] _ in
      MainActor.assumeIsolated {
        self?.closeMenu()
        DictationHistory.show()
      }
    }
    NotificationCenter.default.addObserver(
      forName: .kitbagOpenSettings, object: nil, queue: .main
    ) { [weak self] note in
      let page = note.object as? String
      MainActor.assumeIsolated {
        self?.closeMenu()
        self?.openSettings(page: page)
      }
    }
    // The menu's own shortcut opens it under its menu bar icon. Use the native popover on desktop
    // so an auto-hidden menu bar reveals itself; fall back to the floating panel in full-screen Spaces.
    MenuShortcut.shared.start { [weak self] in
      guard let self else { return }
      if self.isMenuShown {
        self.closeMenu()
      } else if self.frontAppIsFullScreen() {
        self.showFloatingPanel()
      } else {
        self.show(activate: true)
      }
    }
    installTabKeys()
    popover.behavior = .transient
    popover.animates = false
    popover.delegate = self
    popover.hasFullSizeContent = true  // so the translucency tint covers the arrow too

    statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    guard let button = statusItem.button else { return }
    if let url = Bundle.main.url(forResource: "MenuIcon", withExtension: "svg"),
      let icon = NSImage(contentsOf: url)
    {
      icon.size = NSSize(width: 18, height: 18)
      icon.isTemplate = true  // adapts to light/dark menu bar
      icon.accessibilityDescription = "Kitbag"
      button.image = icon
    } else {
      button.image = NSImage(
        systemSymbolName: "wrench.and.screwdriver", accessibilityDescription: "Kitbag")
    }
    button.target = self
    button.action = #selector(toggle)

    // Dragging files over the icon opens the popover so they can be dropped on the shelf.
    let drop = StatusDropView(frame: button.bounds)
    drop.autoresizingMask = [.width, .height]
    drop.onDragEnter = { [weak self] in
      self?.show(dropMode: true)
    }
    button.addSubview(drop)
  }

  /// ⌥⌘← and ⌥⌘→ move between the tabs while the menu has the keyboard. Watched here rather than as
  /// SwiftUI shortcuts so a focused search field can't swallow them.
  private func installTabKeys() {
    NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
      let code = Int(event.keyCode)
      guard code == kVK_LeftArrow || code == kVK_RightArrow,
        event.modifierFlags.intersection([.command, .option, .control, .shift]) == [.command, .option]
      else { return event }
      // The event itself can't cross into the closure's result, only whether it was used.
      let used = MainActor.assumeIsolated { () -> Bool in
        guard let self, self.isMenuShown, let window = event.window,
          window === self.floatingPanel || window === self.popover.contentViewController?.view.window
        else { return false }
        self.state.step(code == kVK_LeftArrow ? -1 : 1, in: self.manager)
        return true
      }
      return used ? nil : event
    }
  }

  @objc private func toggle() {
    if isMenuShown { return closeMenu() }
    // A popover can't open over a full-screen app, so use the floating panel there.
    frontAppIsFullScreen() ? showFloatingPanel() : show()
  }

  /// True when the app in front has a window covering a whole screen (full screen mode).
  private func frontAppIsFullScreen() -> Bool {
    guard let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier,
      let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]]
    else { return false }
    // On a Mac with a notch a full-screen window stops below it, so it is a little short.
    let screens = NSScreen.screens.map { ($0.frame.size, $0.safeAreaInsets.top) }
    return info.contains { w in
      guard (w[kCGWindowOwnerPID as String] as? Int32) == pid, (w[kCGWindowLayer as String] as? Int) == 0,
        let b = w[kCGWindowBounds as String] as? [String: CGFloat],
        let width = b["Width"], let height = b["Height"]
      else { return false }
      return screens.contains { size, notch in
        abs(size.width - width) < 2 && height <= size.height + 2 && height >= size.height - notch - 2
      }
    }
  }

  private func closeMenu() {
    if popover.isShown { popover.performClose(nil) }
    closeFloatingPanel()
  }

  private func makePopoverHost() -> NSHostingController<PopoverView> {
    let host = NSHostingController(
      rootView: PopoverView(manager: manager, state: state) {
        [weak self] targetPage in
        self?.closeMenu()
        self?.openSettings(page: targetPage)
      })
    host.sizingOptions = .preferredContentSize
    return host
  }

  private func show(activate: Bool = false, dropMode: Bool = false) {
    closeFloatingPanel()
    if dropMode { state.dropMode = true }  // after closing the panel, which resets it
    guard !popover.isShown, let button = statusItem.button else { return }
    if activate {
      NSApp.activate(ignoringOtherApps: true)
      NSMenu.setMenuBarVisible(true)
    }
    // Content is built only now and released on close.
    let host = makePopoverHost()
    popover.contentViewController = host
    // Keep the popover exactly as tall as the current tab, growing and shrinking with it.
    sizeObservation = host.observe(\.preferredContentSize) { [weak self] host, _ in
      MainActor.assumeIsolated {
        self?.popover.contentSize = host.preferredContentSize
      }
    }
    popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
    popover.contentViewController?.view.window?.makeKey()
    // A transient popover doesn't dismiss on clicks in other apps (e.g. full-screen ones),
    // so also watch for mouse-downs delivered to other processes.
    outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(
      matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
    ) { [weak self] _ in
      MainActor.assumeIsolated { self?.popover.performClose(nil) }
    }
  }

  /// Presents the menu inside a borderless floating panel so global shortcuts work reliably
  /// even when macOS's menu bar is auto-hidden or the user is in a full-screen Space.
  private func showFloatingPanel() {
    if popover.isShown { popover.performClose(nil) }
    closeFloatingPanel()

    let host = makePopoverHost()
    panelHost = host
    host.view.layoutSubtreeIfNeeded()
    let measured =
      host.preferredContentSize.height > 10 ? host.preferredContentSize : host.view.fittingSize
    let initialSize = normalizedPanelSize(measured)

    let screen =
      NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) })
      ?? NSScreen.main ?? NSScreen.screens.first
    let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
    let full = screen?.frame ?? visible
    panelScreenFrame = visible

    // Anchor horizontally under the status icon if it lives on this screen; otherwise top-right.
    let margin: CGFloat = 10
    if let statusFrame = statusItem.button?.window?.frame,
      statusFrame.width > 0,
      statusFrame.midX >= full.minX && statusFrame.midX <= full.maxX
    {
      panelCenterX = statusFrame.midX
    } else {
      panelCenterX = visible.maxX - margin - initialSize.width / 2
    }
    let menuBarVisible = visible.maxY < full.maxY - 4
    panelTopEdge = menuBarVisible ? visible.maxY - 1 : full.maxY - 4

    let frame = panelFrame(for: initialSize)
    let panel = MenuPanel(
      contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered,
      defer: false)
    panel.isFloatingPanel = true
    panel.level = .popUpMenu
    panel.hidesOnDeactivate = false
    panel.isOpaque = false
    panel.backgroundColor = .clear
    panel.hasShadow = true
    panel.isReleasedWhenClosed = false
    panel.animationBehavior = .none
    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
    panel.onEscape = { [weak self] in self?.closeFloatingPanel() }

    let blur = ArrowBackdrop(frame: NSRect(origin: .zero, size: frame.size))
    blur.arrowX = panelCenterX - frame.minX
    blur.material = .popover
    blur.blendingMode = .behindWindow
    blur.state = .active
    blur.autoresizingMask = [.width, .height]

    let body = frame.height - ArrowBackdrop.arrowHeight
    host.view.frame = NSRect(x: 0, y: 0, width: frame.width, height: body)
    host.view.autoresizingMask = [.width, .height]
    blur.addSubview(host.view)
    let tip = NSHostingView(rootView: GlassTint())  // the arrow is tinted like the rest
    tip.frame = NSRect(x: 0, y: body, width: frame.width, height: ArrowBackdrop.arrowHeight)
    tip.autoresizingMask = [.width, .minYMargin]
    blur.addSubview(tip)
    panel.contentView = blur
    floatingPanel = panel

    sizeObservation = host.observe(\.preferredContentSize) { [weak self] host, _ in
      MainActor.assumeIsolated { self?.resizeFloatingPanel(to: host.preferredContentSize) }
    }

    panelOpenedAt = Date()
    panel.setFrame(frame, display: true)
    panel.makeKeyAndOrderFront(nil)

    outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(
      matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
    ) { [weak self] _ in
      MainActor.assumeIsolated { self?.closeFloatingPanel() }
    }
    panelResignObserver = NotificationCenter.default.addObserver(
      forName: NSWindow.didResignKeyNotification, object: panel, queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated {
        guard let self, Date().timeIntervalSince(self.panelOpenedAt) > 0.15 else { return }
        self.closeFloatingPanel()
      }
    }
  }

  private func normalizedPanelSize(_ size: NSSize) -> NSSize {
    NSSize(
      width: max(360, size.width.isFinite && size.width > 0 ? size.width : 380),
      // No fixed upper cap: tall content (e.g. an expanded System Monitor list) must not be
      // clipped. `panelFrame(for:)` already limits the height to the space on screen.
      height: max(120, size.height.isFinite && size.height > 0 ? size.height : 320)
    )
  }

  private func panelFrame(for rawSize: NSSize) -> NSRect {
    let size = normalizedPanelSize(rawSize)
    let margin: CGFloat = 10
    let maxHeight = max(160, panelTopEdge - panelScreenFrame.minY - margin)
    let clampedHeight = min(size.height + ArrowBackdrop.arrowHeight, maxHeight)
    let x = max(
      panelScreenFrame.minX + margin,
      min(panelCenterX - size.width / 2, panelScreenFrame.maxX - size.width - margin))
    let y = max(panelScreenFrame.minY + margin, panelTopEdge - clampedHeight)
    return NSRect(x: x.rounded(), y: y.rounded(), width: size.width.rounded(), height: clampedHeight.rounded())
  }

  private func resizeFloatingPanel(to newSize: NSSize) {
    guard let panel = floatingPanel, panel.isVisible else { return }
    let next = panelFrame(for: newSize)
    if abs(next.width - panel.frame.width) > 0.5 || abs(next.height - panel.frame.height) > 0.5
      || abs(next.origin.x - panel.frame.origin.x) > 0.5
      || abs(next.origin.y - panel.frame.origin.y) > 0.5
    {
      panel.setFrame(next, display: true)
      (panel.contentView as? ArrowBackdrop)?.arrowX = panelCenterX - next.minX
    }
  }

  private func closeFloatingPanel() {
    guard let panel = floatingPanel else { return }
    if let monitor = outsideClickMonitor {
      NSEvent.removeMonitor(monitor)
      outsideClickMonitor = nil
    }
    if let observer = panelResignObserver {
      NotificationCenter.default.removeObserver(observer)
      panelResignObserver = nil
    }
    sizeObservation = nil
    panel.orderOut(nil)
    panel.contentView = nil
    floatingPanel = nil
    panelHost = nil
    if !popover.isShown {
      manager.setVisibleTool(nil)
      state.dropMode = false
    }
  }

  func popoverDidClose(_ notification: Notification) {
    if let monitor = outsideClickMonitor, floatingPanel == nil {
      NSEvent.removeMonitor(monitor)
      outsideClickMonitor = nil
    }
    if floatingPanel == nil {
      manager.setVisibleTool(nil)
      state.dropMode = false
      sizeObservation = nil
    }
    popover.contentViewController = nil
  }

  /// A new install opens the Welcome page once. It stays in the sidebar afterwards.
  private func showWelcomeOnFirstLaunch() {
    let key = "kitbag.welcomeShown"
    guard !UserDefaults.standard.bool(forKey: key) else { return }
    UserDefaults.standard.set(true, forKey: key)
    DispatchQueue.main.async { [weak self] in self?.openSettings(page: "welcome") }
  }

  // MARK: Settings window (created on demand, released on close)

  private func openSettings(page: String? = nil) {
    if let page {
      settingsNav.page = page
    }
    if settingsWindow == nil {
      let w = NSWindow(
        contentViewController: NSHostingController(
          rootView: SettingsView(manager: manager, nav: settingsNav)))
      w.title = "Kitbag"
      // Modern macOS look: content runs under a transparent title bar, like System Settings.
      w.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
      w.titlebarAppearsTransparent = true
      w.titleVisibility = .hidden
      w.isOpaque = false  // lets the window's frosted backdrop show the desktop
      w.backgroundColor = .clear
      w.isMovableByWindowBackground = true
      // No native full screen: it hides the window buttons. The green button zooms the window instead.
      w.collectionBehavior.insert(.fullScreenNone)
      w.collectionBehavior.insert(.moveToActiveSpace)  // opens where you are, not on another desktop
      let toolbar = NSToolbar(identifier: "KitbagToolbar")
      toolbar.delegate = self
      toolbar.displayMode = .iconOnly
      w.toolbar = toolbar
      w.toolbarStyle = .unified
      w.titlebarSeparatorStyle = .none
      w.setContentSize(NSSize(width: 900, height: 620))
      w.center()  // first-run position; a saved position (restored below) wins
      w.setFrameAutosaveName("KitbagWindow2")
      w.isReleasedWhenClosed = false
      w.animationBehavior = .none
      w.delegate = self
      settingsWindow = w
    }
    DockPreference.shared.apply(windowOpen: true)  // show in the Dock while the app window is open
    NSApp.dockTile.contentView = nil  // use the app's own icon, same as in Applications
    NSApp.dockTile.display()
    NSApp.activate(ignoringOtherApps: true)
    settingsWindow?.makeKeyAndOrderFront(nil)
  }

  /// Dock icon click or reopening from Finder opens the app window.
  func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool
  {
    openSettings()
    return false
  }

  // MARK: Toolbar: empty; it only gives the taller title bar so the window buttons sit in the sidebar.

  func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
    [.flexibleSpace]
  }

  func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
    [.flexibleSpace]
  }

  func toolbar(
    _ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier,
    willBeInsertedIntoToolbar flag: Bool
  ) -> NSToolbarItem? { nil }

  func windowWillClose(_ notification: Notification) {
    settingsWindow?.contentViewController = nil
    settingsWindow = nil
    appearanceObservation = nil
    NSApp.dockTile.contentView = nil
    NSApp.dockTile.display()
    DockPreference.shared.apply(windowOpen: false)  // back to menu-bar only, unless kept in the Dock
  }
}

/// Floating borderless panel that can accept keyboard input (e.g. search) without activating
/// Kitbag or depending on an auto-hidden menu bar window.
private final class MenuPanel: NSPanel {
  var onEscape: (() -> Void)?
  override var canBecomeKey: Bool { true }
  override var canBecomeMain: Bool { false }
  override func cancelOperation(_ sender: Any?) { onEscape?() }
}

/// Transparent overlay on the status button: forwards clicks, reports drag-enter.
private final class StatusDropView: NSView {
  var onDragEnter: (() -> Void)?

  override init(frame: NSRect) {
    super.init(frame: frame)
    registerForDraggedTypes([.fileURL])
  }
  required init?(coder: NSCoder) { fatalError() }

  override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
    onDragEnter?()
    return []
  }
  override func mouseDown(with event: NSEvent) { (superview as? NSControl)?.performClick(nil) }
  override func isAccessibilityElement() -> Bool { false }
}

final class PopoverState: ObservableObject {
  private static let lastTabKey = "kitbag.menu.lastTab"
  /// The open tab, remembered between launches.
  @Published var selected: String? {
    didSet { UserDefaults.standard.set(selected, forKey: Self.lastTabKey) }
  }
  @Published var dropMode = false  // files are being dragged: only drop-capable tabs

  init() { selected = UserDefaults.standard.string(forKey: Self.lastTabKey) }

  /// The tabs the menu is showing, in order.
  @MainActor func tabs(in manager: ToolManager) -> [(descriptor: ToolDescriptor, tool: any KitbagTool)] {
    manager.enabledTools.filter {
      $0.descriptor.showsTab && $0.descriptor.showsMenuTab && (!dropMode || $0.tool.acceptsFileDrops)
    }
  }

  /// Moves to the tab before (`-1`) or after (`+1`) the current one, wrapping around.
  @MainActor func step(_ by: Int, in manager: ToolManager) {
    let ids = tabs(in: manager).map(\.descriptor.id)
    guard !ids.isEmpty else { return }
    let current = selected.flatMap { ids.firstIndex(of: $0) } ?? 0
    selected = ids[(current + by + ids.count) % ids.count]
  }
}

struct PopoverView: View {
  @ObservedObject var manager: ToolManager
  @ObservedObject private var updater = Updater.shared
  @ObservedObject var state: PopoverState
  let openSettings: (String?) -> Void

  @Environment(\.colorScheme) private var scheme

  private var tabs: [(descriptor: ToolDescriptor, tool: any KitbagTool)] { state.tabs(in: manager) }
  private var currentTab: (descriptor: ToolDescriptor, tool: any KitbagTool)? {
    tabs.first { $0.descriptor.id == state.selected } ?? tabs.first
  }
  private var currentID: String? { currentTab?.descriptor.id }

  private var tabTrackFill: Color {
    scheme == .dark ? Color.white.opacity(0.065) : Color.black.opacity(0.048)
  }
  private var tabTrackBorder: Color {
    scheme == .dark ? Color.white.opacity(0.09) : Color.black.opacity(0.07)
  }

  var body: some View {
    VStack(spacing: 10) {
      if updater.bannerVisible { UpdateBanner() }

      // Top navigation strip: full-width segmented icon bar, tabs share the space evenly
      if !tabs.isEmpty {
        HStack(spacing: 2) {
          ForEach(Array(tabs.enumerated()), id: \.element.descriptor.id) { index, tab in
            tabButton(tab.descriptor, index: index)
          }
        }
        .padding(3)
        .frame(maxWidth: .infinity)
        .background(tabTrackFill, in: Capsule())
        .overlay(Capsule().strokeBorder(tabTrackBorder, lineWidth: 0.5))
      }

      // Active tool title bar
      if let tab = currentTab {
        HStack(spacing: 8) {
          Look.tile(
            ToolIcon(tab.descriptor).scaleEffect(0.78),
            Look.tint(tab.descriptor.id),
            size: 20
          )
          Text(tab.descriptor.name)
            .font(.subheadline.weight(.semibold))
            .lineLimit(1)
          Spacer(minLength: 6)
          Button {
            openSettings(tab.descriptor.id)
          } label: {
            Image(systemName: "slider.horizontal.3")
              .font(.system(size: 11.5, weight: .medium))
              .foregroundStyle(.secondary)
              .frame(width: 24, height: 22)
              .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
          }
          .buttonStyle(.plain)
          .hoverHighlight(cornerRadius: 6)
          .help("Configure \(Text(tab.descriptor.name))")
          .accessibilityLabel("Configure \(Text(tab.descriptor.name))")
        }
        .padding(.horizontal, 2)
      }

      // Active tool content
      if tabs.isEmpty {
        VStack(spacing: 8) {
          Image(systemName: "square.grid.2x2")
            .font(.system(size: 26, weight: .light))
            .foregroundStyle(.tertiary)
          Text("No tools enabled")
            .font(.callout.weight(.medium))
          Text("Open a tool's page in Settings and switch it on.")
            .font(.caption)
            .foregroundStyle(.secondary)
          Button("Open Settings") { openSettings("fileshelf") }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 18)
        .card()
      } else if let tab = currentTab {
        tab.tool.makeMenuView()
          .id(currentID)
      }

      // Startup errors, if any
      ForEach(manager.descriptors) { d in
        if let err = manager.errors[d.id] {
          HStack(spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
              .foregroundStyle(KitbagUI.danger)
            Text("\(Text(d.name)) couldn't start: \(err)")
              .font(.caption)
              .foregroundStyle(KitbagUI.danger)
              .fixedSize(horizontal: false, vertical: true)
              .textSelection(.enabled)
            Spacer(minLength: 0)
            Button {
              openSettings(d.id)
            } label: {
              Text("Details").font(.caption.weight(.medium))
            }
            .buttonStyle(.plain)
            .foregroundStyle(Color.accentColor)
            Button {
              manager.dismissError(d.id)
            } label: {
              Image(systemName: "xmark").font(.caption2.bold()).frame(width: 18, height: 18)
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .accessibilityLabel("Dismiss")
          }
          .padding(.horizontal, 10)
          .padding(.vertical, 7)
          .background(
            KitbagUI.danger.opacity(0.1),
            in: RoundedRectangle(cornerRadius: 9, style: .continuous)
          )
        }
      }

      // Grounded footer
      Divider().opacity(0.55)
      HStack {
        Button {
          openSettings(currentID ?? "general")
        } label: {
          HStack(spacing: 5) {
            Image(systemName: "gearshape")
              .font(.system(size: 12, weight: .medium))
            Text("Settings…")
          }
          .padding(.horizontal, 7)
          .padding(.vertical, 4)
          .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
        .hoverHighlight(cornerRadius: 6)
        .keyboardShortcut(",")

        Spacer()

        Button {
          NSApp.terminate(nil)
        } label: {
          HStack(spacing: 5) {
            Image(systemName: "power")
              .font(.system(size: 11.5, weight: .medium))
            Text("Quit")
          }
          .padding(.horizontal, 7)
          .padding(.vertical, 4)
          .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
        .hoverHighlight(cornerRadius: 6, tint: KitbagUI.danger)
        .help("Quit Kitbag")
      }
      .font(.callout)
      .foregroundStyle(.secondary)
    }
    .padding(.horizontal, 13)
    .padding(.top, 12)
    .padding(.bottom, 10)
    .frame(width: 380)
    .frame(maxHeight: .infinity, alignment: .top)
    .background { GlassTint().ignoresSafeArea() }  // follows Settings ▸ Surface translucency
    .overlay(alignment: .bottom) { ToastOverlay() }
    .onAppear { manager.setVisibleTool(currentID) }
    .onChange(of: currentID) { _, new in manager.setVisibleTool(new) }
  }

  @ViewBuilder
  private func tabButton(_ descriptor: ToolDescriptor, index: Int) -> some View {
    let on = descriptor.id == currentID

    let btn = Button {
      state.selected = descriptor.id
    } label: {
      ToolIcon(descriptor)
        .font(.system(size: 13.5, weight: .medium))
        .foregroundStyle(on ? Color.white : Color.secondary)
        .frame(maxWidth: .infinity)
        .frame(height: 28)
        .background {
          if on { Capsule().fill(Color.accentColor) }
        }
        .capsuleHoverHighlight(tint: on ? nil : Color.primary)
        .contentShape(Capsule())
    }
    .buttonStyle(PressableStyle())
    .help(
      index < 9
        ? "\(Text(descriptor.name)) (⌘\(index + 1), or ⌥⌘← ⌥⌘→ to move between tabs)"
        : "\(Text(descriptor.name)) (⌥⌘← ⌥⌘→ to move between tabs)")
    .accessibilityLabel(Text(descriptor.name))
    .accessibilityAddTraits(on ? .isSelected : [])

    if index < 9 {
      btn.keyboardShortcut(KeyEquivalent(Character("\(index + 1)")), modifiers: .command)
    } else {
      btn
    }
  }
}
