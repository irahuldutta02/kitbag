import AppKit
import ApplicationServices

/// Types the text into whatever app is in front by pasting it, then puts the old clipboard back.
@MainActor
enum Paster {
  typealias Snapshot = [[(NSPasteboard.PasteboardType, Data)]]

  /// What is on the clipboard now. Items whose data can't be read (promised, not delivered) are
  /// dropped, not restored as empty entries.
  static func snapshot() -> Snapshot {
    (NSPasteboard.general.pasteboardItems ?? []).map { item in
      item.types.compactMap { t in item.data(forType: t).map { (t, $0) } }
    }.filter { !$0.isEmpty }
  }

  /// Puts a snapshot back.
  static func restore(_ saved: Snapshot) {
    let pb = NSPasteboard.general
    pb.clearContents()
    guard !saved.isEmpty else { return }  // nothing was there before: don't leave ours behind
    let items = saved.map { types -> NSPasteboardItem in
      let item = NSPasteboardItem()
      for (t, d) in types { item.setData(d, forType: t) }
      return item
    }
    // Putting the old contents back isn't a new copy; keep clipboard histories from recording it again.
    items.first?.setData(Data(), forType: .init("org.nspasteboard.TransientType"))
    pb.writeObjects(items)
  }

  /// Returns true if it was pasted. Without Accessibility access the text stays on the clipboard instead.
  static func paste(_ text: String) -> Bool {
    let pb = NSPasteboard.general
    let saved = snapshot()
    pb.clearContents()
    pb.setString(text, forType: .string)
    // Marks this as a passing copy, so clipboard histories (Kitbag's own included) don't keep it.
    pb.setString("", forType: .init("org.nspasteboard.TransientType"))
    let ours = pb.changeCount
    guard AXIsProcessTrusted() else { return false }

    let src = CGEventSource(stateID: .combinedSessionState)
    for down in [true, false] {
      let e = CGEvent(keyboardEventSource: src, virtualKey: 9, keyDown: down)  // V
      e?.flags = .maskCommand
      e?.post(tap: .cghidEventTap)
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
      guard pb.changeCount == ours else { return }  // something else was copied meanwhile: leave it
      restore(saved)
    }
    return true
  }
}
