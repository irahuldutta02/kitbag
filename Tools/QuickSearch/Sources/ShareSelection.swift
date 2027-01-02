import AppKit
import KitbagCore

/// Shares the files selected in the Finder through the Mac's own Share menu, or with Blip when it is running.
@MainActor
enum ShareSelection {
  static let prefix = "share:"
  static let id = prefix + "selection"
  static let blipID = prefix + "blip"
  private static let blipApp = "net.blip.macos"
  private static var anchor: NSPanel?
  private static var picker: NSSharingServicePicker?
  private static let closer = Closer()

  /// Blip's own file, for its icon.
  static func appPath(_ hitID: String) -> String? {
    hitID == blipID ? NSWorkspace.shared.urlForApplication(withBundleIdentifier: blipApp)?.path : nil
  }

  static var blipIsRunning: Bool {
    NSWorkspace.shared.urlForApplication(withBundleIdentifier: blipApp) != nil
      && !NSRunningApplication.runningApplications(withBundleIdentifier: blipApp).isEmpty
  }

  static func items(files: [String], report: @escaping @MainActor (String) -> Void) -> [SearchItem] {
    guard let first = files.first else { return [] }
    let what =
      files.count == 1 ? (first as NSString).lastPathComponent : String(localized: "\(files.count) items")
    let urls = files.map { URL(fileURLWithPath: $0) }
    var items = [
      SearchItem(
        id: id, title: String(localized: "Share…"), subtitle: what,
        keywords: "send share airdrop mail messages selected files", kind: .command, symbol: "square.and.arrow.up",
        tint: .blue
      ) { show(urls) }
    ]
    if blipIsRunning {
      items.append(
        SearchItem(
          id: blipID, title: String(localized: "Send with Blip"), subtitle: what,
          keywords: "send share transfer blip selected files", kind: .command, symbol: "paperplane.fill", tint: .blue
        ) {
          if !send(urls) { report(String(localized: "Blip didn't accept the files. Try Services ▸ Blip… in Finder.")) }
        })
    }
    return items
  }

  /// Through Blip's "Blip…" Service, so Blip shows its own list of people and devices.
  private static func send(_ urls: [URL]) -> Bool {
    let pasteboard = NSPasteboard(name: NSPasteboard.Name("com.irahuldutta.kitbag.blip"))
    pasteboard.clearContents()
    pasteboard.writeObjects(urls.map { $0 as NSURL })
    return NSPerformService("Blip…", pasteboard)
  }

  /// The menu has to hang from a window, and the launcher has closed, so it gets a clear one of its own
  /// where the launcher was.
  private static func show(_ urls: [URL]) {
    anchor?.orderOut(nil)
    let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
    let area = screen?.visibleFrame ?? .zero
    let panel = AnchorPanel(
      contentRect: NSRect(x: area.midX, y: area.minY + area.height * 0.65, width: 1, height: 1),
      styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    panel.isReleasedWhenClosed = false
    panel.backgroundColor = .clear
    panel.level = .popUpMenu
    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
    anchor = panel
    NSApp.activate(ignoringOtherApps: true)
    panel.makeKeyAndOrderFront(nil)
    let new = NSSharingServicePicker(items: urls)
    new.delegate = closer
    picker = new
    if let view = panel.contentView { new.show(relativeTo: view.bounds, of: view, preferredEdge: .minY) }
  }

  private final class AnchorPanel: NSPanel {
    override var canBecomeKey: Bool { true }
  }

  private final class Closer: NSObject, NSSharingServicePickerDelegate {
    /// Picked or dismissed: either way the clear window has done its job.
    func sharingServicePicker(_ picker: NSSharingServicePicker, didChoose service: NSSharingService?) {
      MainActor.assumeIsolated { ShareSelection.anchor?.orderOut(nil) }
    }
  }
}
