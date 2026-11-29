import AppKit
import Combine
import SwiftUI

@MainActor final class ScriptWindowState: ObservableObject {
  @Published var pinned = false
}

/// The resizable Script Runner window. Closing it leaves running scripts running.
@MainActor
final class ScriptWindowController: NSObject, NSWindowDelegate {
  private let model: ScriptRunnerModel
  private let state = ScriptWindowState()
  private var window: ScriptWindow?
  private var pinObserver: AnyCancellable?

  init(model: ScriptRunnerModel) { self.model = model }

  func show() {
    if window == nil {
      let w = ScriptWindow(
        contentRect: NSRect(x: 0, y: 0, width: 980, height: 680),
        styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered,
        defer: false)
      w.title = String(localized: "Script Runner")
      w.model = model
      let host = NSHostingController(rootView: ScriptRunnerView(model: model, pin: state))
      host.sizingOptions = []
      w.contentViewController = host
      w.setContentSize(NSSize(width: 980, height: 680))
      w.contentMinSize = NSSize(width: 660, height: 440)
      w.isReleasedWhenClosed = false
      w.collectionBehavior = [.moveToActiveSpace, .fullScreenPrimary]
      w.delegate = self
      w.center()
      w.setFrameAutosaveName("KitbagScriptRunner")
      window = w
      pinObserver = state.$pinned.sink { [weak w] on in w?.level = on ? .floating : .normal }
    }
    model.refresh()
    NSApp.activate(ignoringOtherApps: true)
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
    pinObserver = nil
    window?.contentViewController = nil
    window = nil
  }
}

/// Kitbag has no menu bar menus, so the window handles its own keyboard shortcuts.
final class ScriptWindow: NSWindow {
  weak var model: ScriptRunnerModel?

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
