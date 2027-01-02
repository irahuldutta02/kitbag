import AppKit
import ApplicationServices
import Carbon.HIToolbox

/// Reads what you type in other apps and replaces keywords. Needs Accessibility access. macOS hides
/// typing in password fields from this, and nothing typed is saved: only the last 100 characters are
/// held in memory.
@MainActor
final class TypingWatcher: ObservableObject {
  /// Marks the key presses Kitbag makes itself, so they aren't read back.
  private static let mark: Int64 = 0x4B69_7442  // "KitB"

  @Published private(set) var watching = false

  private let store: SnippetStore
  private var matcher = TriggerMatcher()
  private var monitor: Any?
  private var appObserver: NSObjectProtocol?
  private var trustTimer: Timer?

  init(store: SnippetStore) { self.store = store }

  func start() {
    guard monitor == nil, trustTimer == nil else { return }
    if AXIsProcessTrusted() { return install() }
    // Wait for access to be granted; a monitor added before that would stay deaf.
    let t = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated {
        guard AXIsProcessTrusted() else { return }
        self?.trustTimer?.invalidate()
        self?.trustTimer = nil
        self?.install()
      }
    }
    t.tolerance = 1
    RunLoop.main.add(t, forMode: .common)
    trustTimer = t
  }

  func stop() {
    trustTimer?.invalidate()
    trustTimer = nil
    if let monitor { NSEvent.removeMonitor(monitor) }
    monitor = nil
    if let appObserver { NSWorkspace.shared.notificationCenter.removeObserver(appObserver) }
    appObserver = nil
    matcher.reset()
    watching = false
  }

  private func install() {
    monitor = NSEvent.addGlobalMonitorForEvents(
      matching: [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown]
    ) { [weak self] event in
      MainActor.assumeIsolated { self?.handle(event) }
    }
    appObserver = NSWorkspace.shared.notificationCenter.addObserver(
      forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated { self?.matcher.reset() }
    }
    watching = monitor != nil
  }

  private func handle(_ event: NSEvent) {
    // A click or a shortcut can move the cursor, so what was typed before no longer counts.
    guard event.type == .keyDown else { return matcher.reset() }
    if event.cgEvent?.getIntegerValueField(.eventSourceUserData) == Self.mark { return }
    let flags = event.modifierFlags
    if flags.contains(.command) || flags.contains(.control) { return matcher.reset() }
    switch Int(event.keyCode) {
    case kVK_Delete:
      if flags.contains(.option) { matcher.reset() } else { matcher.backspace() }
    case kVK_Return, kVK_ANSI_KeypadEnter, kVK_Tab, kVK_Escape, kVK_ForwardDelete, kVK_Home,
      kVK_End, kVK_PageUp, kVK_PageDown, kVK_LeftArrow, kVK_RightArrow, kVK_UpArrow,
      kVK_DownArrow:
      matcher.reset()
    default:
      guard let typed = event.characters, !typed.isEmpty else { return }
      if let match = matcher.type(typed, snippets: store.snippets) { expand(match) }
    }
  }

  private func expand(_ snippet: Snippet) {
    for _ in snippet.keyword { Self.press(kVK_Delete) }
    Self.insert(snippet)
  }

  /// Puts a snippet's text where the cursor is, in the app in front.
  static func insert(_ snippet: Snippet) {
    let renderer = SnippetRenderer(clipboard: NSPasteboard.general.string(forType: .string) ?? "")
    let (text, back) = renderer.render(snippet.text)

    // Typed directly when short; multi-line text is pasted, so its returns don't send a message.
    if text.utf16.count <= 100, !text.contains(where: { $0.isNewline || $0 == "\t" }) {
      Self.type(text)
      for _ in 0..<back { Self.press(kVK_LeftArrow) }
    } else {
      Self.paste(text, thenLeft: back)
    }
  }

  private static func post(_ event: CGEvent?) {
    event?.setIntegerValueField(.eventSourceUserData, value: mark)
    event?.post(tap: .cghidEventTap)
  }

  private static func press(_ key: Int, flags: CGEventFlags = []) {
    let source = CGEventSource(stateID: .combinedSessionState)
    for down in [true, false] {
      let e = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(key), keyDown: down)
      e?.flags = flags
      post(e)
    }
  }

  private static func type(_ text: String) {
    let source = CGEventSource(stateID: .combinedSessionState)
    var chunk: [UniChar] = []
    func send() {
      guard !chunk.isEmpty else { return }
      for down in [true, false] {
        let e = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down)
        e?.flags = []
        e?.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: chunk)
        post(e)
      }
      chunk = []
    }
    for character in text {  // never splits an emoji between two events
      let units = Array(String(character).utf16)
      if chunk.count + units.count > 20 { send() }
      chunk += units
    }
    send()
  }

  /// Pastes, then puts back what was on the clipboard.
  private static func paste(_ text: String, thenLeft back: Int) {
    let pb = NSPasteboard.general
    let saved: [[(NSPasteboard.PasteboardType, Data)]] = (pb.pasteboardItems ?? []).map { item in
      item.types.compactMap { t in item.data(forType: t).map { (t, $0) } }
    }
    pb.clearContents()
    pb.setString(text, forType: .string)
    // Tells clipboard histories (Kitbag's own included) not to keep this.
    pb.setString("", forType: .init("org.nspasteboard.TransientType"))
    let ours = pb.changeCount
    press(kVK_ANSI_V, flags: .maskCommand)
    for _ in 0..<back { press(kVK_LeftArrow) }
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
      guard pb.changeCount == ours else { return }  // the person copied something meanwhile: leave it
      pb.clearContents()
      // Nothing was there before, so don't leave the expanded text behind.
      guard !saved.isEmpty else { return }
      let items = saved.map { types in
        let item = NSPasteboardItem()
        for (t, d) in types { item.setData(d, forType: t) }
        return item
      }
      // Restoring isn't a new copy: keep clipboard histories from recording it again.
      items.first?.setData(Data(), forType: .init("org.nspasteboard.TransientType"))
      pb.writeObjects(items)
    }
  }
}
