import AppKit
import KitbagCore
import SwiftUI

/// Script Runner in one tab. Closing the tab stops the scripts it is running.
@MainActor
final class ScriptRunnerTab: AppTab {
  private let model = ScriptRunnerModel()
  let view: NSView
  var onClosed: (() -> Void)?

  init() {
    let host = NSHostingView(rootView: ScriptRunnerView(model: model))
    host.sizingOptions = []
    view = host
  }

  var runningCount: Int { model.runningCount }
  func stopScripts() { model.stopAll() }

  func shown() { model.refresh() }

  func resignedKey() {
    // Not while a dialog of ours is up: saving may itself be asking a question.
    if NSApp.modalWindow == nil { model.save() }
  }

  func hidden() { resignedKey() }

  func canClose() -> Bool {
    let n = model.runningCount
    guard n > 0 else { return true }
    return Shell.confirm(
      n == 1 ? String(localized: "A script is still running.") : String(localized: "\(n) scripts are still running."),
      String(localized: "Closing this tab stops them."),
      action: String(localized: "Close and Stop"))
  }

  func closed() {
    model.shutDown()
    onClosed?()
  }

  /// Kitbag has no menu bar menus, so the tab handles its own keyboard shortcuts. ⌘T, ⌘N and
  /// ⌘1–9 belong to the window's tabs; here they take ⇧ or ⌥.
  func handleKey(_ event: NSEvent) -> Bool {
    let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
    guard let key = event.charactersIgnoringModifiers?.lowercased() else { return false }
    if flags == [.command, .shift] {
      switch key {
      case "t": model.runInNewTab()
      case "n": model.newScript()
      default: return false
      }
      return true
    }
    if flags == [.command, .option], let number = Int(key), number > 0 {
      model.selectTab(number - 1)
      return true
    }
    guard flags == .command else { return false }
    let responder = view.window?.firstResponder
    if let terminal = responder as? ScriptTerminalView {
      switch key {
      case "c": terminal.copy(self); return true
      case "v": terminal.paste(self); return true
      case "a": terminal.selectAll(self); return true
      case "w":
        if let session = model.session {
          model.closeTab(session)
          return true
        }
      default: break
      }
    }
    switch key {
    case "r": model.run()
    case "s": model.save()
    case ".": model.stopSelected()
    case "f" where responder is NSTextView:
      let item = NSMenuItem()
      item.tag = NSTextFinder.Action.showFindInterface.rawValue
      (responder as? NSTextView)?.performTextFinderAction(item)
    default: return false
    }
    return true
  }
}
