import AppKit
import ApplicationServices
import Carbon.HIToolbox
import KitbagCore
import SwiftUI

/// What the picker shows right now: the search text and which account is selected.
@MainActor
final class CodePickerState: ObservableObject {
  @Published var query = "" { didSet { if query != oldValue { selection = 0 } } }
  @Published var selection = 0
}

/// The codes pop-up that opens at the cursor: pick an account and its code is copied and pasted
/// where you were typing. Built each time and thrown away, so no codes linger in hidden views.
@MainActor
final class CodePicker {
  static let width: CGFloat = 360
  private static let rowHeight: CGFloat = 46
  private static let visibleRows = 7

  private unowned let model: AuthenticatorModel
  private var state = CodePickerState()
  private var panel: CursorPanel?
  private var clickMonitor: Any?
  private var resignObserver: NSObjectProtocol?
  private var anchor = NSRect.zero
  private let guide = AccessibilityGuide()

  init(model: AuthenticatorModel) { self.model = model }

  var isShown: Bool { panel != nil }

  func toggle() { isShown ? close() : show() }

  /// `keeping` reopens it where it was, for example after unlocking.
  func show(keeping previous: NSRect? = nil) {
    close()
    NotificationCenter.default.post(name: .kitbagCloseMenu, object: nil)
    model.unlock(interactive: false)  // silent; stays locked if macOS would ask for a password
    model.refreshOrder()
    state = CodePickerState()
    anchor = previous ?? CursorPopup.anchor()
    let p = CursorPanel(
      size: size(),
      content: CodePickerView(
        model: model, state: state,
        choose: { [weak self] entry in self?.choose(entry, next: false) },
        unlock: { [weak self] in self?.unlock() }))
    p.onKey = { [weak self] in self?.key($0) }
    panel = p
    place()
    p.makeKeyAndOrderFront(nil)
    clickMonitor = NSEvent.addGlobalMonitorForEvents(
      matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
    ) { [weak self] _ in
      MainActor.assumeIsolated { self?.close() }
    }
    resignObserver = NotificationCenter.default.addObserver(
      forName: NSWindow.didResignKeyNotification, object: p, queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated { self?.close() }
    }
  }

  func close() {
    if let clickMonitor { NSEvent.removeMonitor(clickMonitor) }
    if let resignObserver { NotificationCenter.default.removeObserver(resignObserver) }
    clickMonitor = nil
    resignObserver = nil
    let p = panel
    panel = nil
    p?.orderOut(nil)
    p?.contentView = nil
  }

  /// Closes the pop-up and the permission guide (its timer must not outlive the tool).
  func stop() {
    close()
    guide.close()
  }

  private func unlock() {
    close()
    model.unlock(interactive: true)  // macOS may ask for your password
    if !model.locked { show(keeping: anchor) }
  }

  /// Copies the code, then pastes it into the app you were in. Without Accessibility access it stays
  /// on the clipboard and the permission guide opens.
  private func choose(_ entry: AuthEntry, next: Bool) {
    close()
    next ? model.copyNextCode(entry) : model.copyCode(entry)
    guard AXIsProcessTrusted() else { return guide.begin(onGranted: {}) }
    CursorPopup.pressPaste()
  }

  private func size() -> NSSize {
    let count = model.locked ? 0 : model.filtered(state.query).count
    let list =
      count == 0
      ? 110 : CGFloat(min(count, Self.visibleRows)) * Self.rowHeight + 12
    return NSSize(width: Self.width, height: 42 + 1 + list + 1 + 32)
  }

  private func place() {
    guard let panel else { return }
    let frame = CursorPopup.frame(
      anchor: anchor, size: size(), screens: NSScreen.screens.map(\.visibleFrame))
    if frame != panel.frame { panel.setFrame(frame, display: true) }
  }

  private func key(_ e: NSEvent) {
    handle(e)
    place()
  }

  private func handle(_ e: NSEvent) {
    let items = model.locked ? [] : model.filtered(state.query)
    let mods = e.modifierFlags.intersection([.command, .option, .control, .shift])
    let current = items.indices.contains(state.selection) ? items[state.selection] : nil
    func move(_ by: Int) {
      guard !items.isEmpty else { return }
      state.selection = max(0, min(items.count - 1, state.selection + by))
    }

    switch Int(e.keyCode) {
    case kVK_Escape:
      if state.query.isEmpty { close() } else { state.query = "" }
    case kVK_DownArrow: move(1)
    case kVK_UpArrow: move(-1)
    case kVK_Tab: move(mods.contains(.shift) ? -1 : 1)
    case kVK_Return, kVK_ANSI_KeypadEnter:
      if model.locked { unlock() } else if let current { choose(current, next: mods.contains(.option)) }
    case kVK_Delete:
      if !state.query.isEmpty { state.query.removeLast() }
    default:
      let typed = e.charactersIgnoringModifiers ?? ""
      if mods == .command {
        if let n = Int(typed), (1...9).contains(n) {
          if items.indices.contains(n - 1) { choose(items[n - 1], next: false) }
        } else if typed == "c", let current {  // copy without pasting
          model.copyCode(current)
          close()
        }
      } else if mods.subtracting(.shift).isEmpty, let chars = e.characters, !chars.isEmpty,
        chars.unicodeScalars.allSatisfy({
          $0.value >= 0x20 && !(0xF700...0xF8FF).contains($0.value)
        })
      {
        state.query += chars
      }
    }
  }
}

private struct CodePickerView: View {
  @ObservedObject var model: AuthenticatorModel
  @ObservedObject var state: CodePickerState
  let choose: (AuthEntry) -> Void
  let unlock: () -> Void

  var body: some View {
    let items = model.locked ? [] : model.filtered(state.query)
    VStack(spacing: 0) {
      HStack(spacing: 8) {
        Image(systemName: "lock.shield.fill")
          .font(.system(size: 13, weight: .medium))
          .foregroundStyle(Color.accentColor)
        Text(state.query.isEmpty ? String(localized: "Type to search accounts…") : state.query)
          .font(.callout)
          .foregroundStyle(state.query.isEmpty ? .tertiary : .primary)
          .lineLimit(1)
        Spacer()
      }
      .padding(.horizontal, 14)
      .frame(height: 42)

      Divider().opacity(0.55)

      Group {
        if model.locked {
          VStack(spacing: 8) {
            Text("Your accounts are locked").font(.callout).foregroundStyle(.secondary)
            Button("Unlock", action: unlock).controlSize(.small)
          }
        } else if items.isEmpty {
          Text(model.entries.isEmpty ? "No accounts yet" : "No matching accounts")
            .font(.callout)
            .foregroundStyle(.secondary)
        } else {
          list(items)
        }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)

      Divider().opacity(0.55)

      HStack(spacing: 8) {
        Spacer()
        hint("↵", "Paste")
        hint("⌥↵", "Next code")
        hint("⌘C", "Copy")
      }
      .padding(.horizontal, 12)
      .frame(height: 32)
    }
    .background { GlassTint() }  // follows Settings ▸ Surface translucency
  }

  private func list(_ items: [AuthEntry]) -> some View {
    TimelineView(.periodic(from: .now, by: 1)) { context in
      ScrollViewReader { proxy in
        ScrollView {
          VStack(spacing: 0) {
            ForEach(Array(items.enumerated()), id: \.element.id) { index, entry in
              row(entry, selected: index == state.selection, date: context.date)
                .onHover { if $0 { state.selection = index } }
                .onTapGesture { choose(entry) }
                .id(entry.id)
            }
          }
          .padding(6)
        }
        .scrollIndicators(.never)
        .onChange(of: state.selection) { _, new in
          if items.indices.contains(new) { proxy.scrollTo(items[new].id) }
        }
      }
    }
  }

  private func row(_ entry: AuthEntry, selected: Bool, date: Date) -> some View {
    HStack(spacing: 10) {
      VStack(alignment: .leading, spacing: 1) {
        Text(entry.primary).font(.callout.weight(.medium)).lineLimit(1)
        if let account = entry.secondary {
          Text(account).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            .truncationMode(.middle)
        }
      }
      Spacer(minLength: 8)
      Text(OTP.grouped(entry.code(at: date), kind: entry.kind))
        .font(.system(size: 17, weight: .semibold, design: .monospaced))
      CountdownRing(remaining: entry.remaining(at: date), period: entry.period)
    }
    .padding(.horizontal, 8)
    .frame(height: 46)
    .background(
      Color.primary.opacity(selected ? 0.09 : 0),
      in: RoundedRectangle(cornerRadius: KitbagUI.innerRadius, style: .continuous))
    .contentShape(Rectangle())
    .accessibilityElement(children: .combine)
    .accessibilityAddTraits(.isButton)
  }

  private func hint(_ key: String, _ label: LocalizedStringKey) -> some View {
    HStack(spacing: 3) {
      KeycapBadge(key)
      Text(label).font(.caption2).foregroundStyle(.secondary)
    }
  }
}
