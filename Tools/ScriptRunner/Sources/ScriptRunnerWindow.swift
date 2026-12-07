import AppKit
import Combine
import SwiftUI

@MainActor final class ScriptWindowState: ObservableObject {
  @Published var pinned = false
}

/// The resizable Script Runner window. Closing it closes Script Runner: running scripts are stopped.
@MainActor
final class ScriptWindowController: NSObject, NSWindowDelegate {
  private let model: ScriptRunnerModel
  private let state = ScriptWindowState()
  private var window: ScriptWindow?
  /// Called when the person closes the window (not when Script Runner is switched off).
  var onClosedByUser: (() -> Void)?

  init(model: ScriptRunnerModel) { self.model = model }

  func show() {
    if window == nil {
      let w = ScriptWindow(
        contentRect: NSRect(x: 0, y: 0, width: 980, height: 680),
        styleMask: [.titled, .closable, .miniaturizable, .resizable, .nonactivatingPanel], backing: .buffered,
        defer: false)
      w.title = String(localized: "Script Runner")
      w.model = model
      let host = NSHostingController(rootView: ScriptRunnerView(model: model, pin: state))
      host.sizingOptions = []
      w.contentViewController = host
      w.setContentSize(NSSize(width: 980, height: 680))
      w.contentMinSize = NSSize(width: 660, height: 440)
      w.isReleasedWhenClosed = false
      w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
      w.delegate = self
      w.center()
      w.setFrameAutosaveName("KitbagScriptRunner")
      window = w
      w.level = .floating  // above full-screen apps
      w.isFloatingPanel = true
      w.hidesOnDeactivate = false
      w.animationBehavior = .none
    }
    model.refresh()
    // Opens on the screen and Space you are looking at, even a full-screen one. Not activating
    // Kitbag keeps macOS from switching Spaces away from what you were doing.
    if let w = window, let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.main,
      !screen.visibleFrame.intersects(w.frame)
    {
      w.setFrameOrigin(NSPoint(x: screen.visibleFrame.midX - w.frame.width / 2, y: screen.visibleFrame.midY - w.frame.height / 2))
    }
    window?.makeKeyAndOrderFront(nil)
  }

  func close() {
    window?.close()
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
    onClosedByUser?()
  }
}

/// Kitbag has no menu bar menus, so the window handles its own keyboard shortcuts.
final class ScriptWindow: NSPanel {
  weak var model: ScriptRunnerModel?

  override var canBecomeKey: Bool { true }
  override var canBecomeMain: Bool { true }

  override func performKeyEquivalent(with event: NSEvent) -> Bool {
    let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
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
    case "f" where firstResponder is NSTextView:
      let item = NSMenuItem()
      item.tag = NSTextFinder.Action.showFindInterface.rawValue
      (firstResponder as? NSTextView)?.performTextFinderAction(item)
    default: return super.performKeyEquivalent(with: event)
    }
    return true
  }
}
