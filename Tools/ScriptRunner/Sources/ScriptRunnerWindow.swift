import AppKit
import Combine
import KitbagCore
import SwiftUI

@MainActor final class ScriptWindowState: ObservableObject {
  /// Off by default: Script Runner is a normal window. The pin button keeps it above other windows.
  @Published var pinned = false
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
    w.collectionBehavior = [.fullScreenPrimary, .managed]  // the green button goes full screen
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
    NSApp.activate(ignoringOtherApps: true)
    w.makeKeyAndOrderFront(nil)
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
