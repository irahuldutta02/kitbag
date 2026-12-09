import AppKit
import Carbon.HIToolbox
import Combine
import KitbagCore
import SwiftUI

/// What the pop-up shows right now: the search text and which row is selected.
@MainActor
final class PopupState: ObservableObject {
  @Published var query = "" { didSet { if query != oldValue { selection = 0 } } }
  @Published var selection = 0
  /// Bumped every time the pop-up opens, so the list jumps back to the top.
  @Published var opened = 0
}

/// The history pop-up that opens at the cursor. It is built once and reused, so it shows instantly.
@MainActor
final class ClipboardPopup {
  static let width: CGFloat = 400
  static let maxHeight: CGFloat = 440

  private unowned let model: ClipboardModel
  private let state = PopupState()
  private var panel: CursorPanel?
  private var clickMonitor: Any?
  private var resignObserver: NSObjectProtocol?
  /// What the pop-up hangs from while it is open: the text cursor, or the mouse pointer.
  private var anchor = NSRect.zero
  private var queryWatch: AnyCancellable?

  init(model: ClipboardModel) {
    self.model = model
    // Typing in the search box changes how many rows there are, so the pop-up is resized to match.
    queryWatch = state.$query.dropFirst().sink { [weak self] _ in
      DispatchQueue.main.async { if self?.isShown == true { self?.place() } }
    }
  }

  var isShown: Bool { panel?.isVisible ?? false }

  func toggle() { isShown ? close() : show() }

  func show() {
    let p = panel ?? makePanel()
    panel = p
    state.query = ""
    state.selection = 0
    state.opened += 1
    anchor = CursorPopup.anchor()
    place()
    p.makeKeyAndOrderFront(nil)
    p.focusSearchField()
    guard clickMonitor == nil else { return }
    clickMonitor = NSEvent.addGlobalMonitorForEvents(
      matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
    ) {
      [weak self] _ in MainActor.assumeIsolated { self?.close() }
    }
    resignObserver = NotificationCenter.default.addObserver(
      forName: NSWindow.didResignKeyNotification, object: p, queue: .main
    ) { [weak self] _ in MainActor.assumeIsolated { self?.close() } }
  }

  func close() {
    if let clickMonitor { NSEvent.removeMonitor(clickMonitor) }
    clickMonitor = nil
    if let resignObserver { NotificationCenter.default.removeObserver(resignObserver) }
    resignObserver = nil
    panel?.orderOut(nil)
  }

  /// Closes the pop-up and lets go of its window and view (which refer back to the model).
  func teardown() {
    close()
    panel?.contentView = nil
    panel = nil
  }

  private func place() {
    guard let p = panel else { return }
    let size = NSSize(width: Self.width, height: Self.height(for: model.filtered(state.query)))
    let frame = Self.frame(
      anchor: anchor, size: size, screens: NSScreen.screens.map(\.visibleFrame))
    if frame != p.frame { p.setFrame(frame, display: true) }
  }

  static func height(for items: [ClipItem]) -> CGFloat {
    let chrome: CGFloat = 42 + 1 + 1 + 32  // search row, two dividers, footer
    guard !items.isEmpty else { return chrome + 114 }
    let rows = items.prefix(20).reduce(CGFloat(14)) { $0 + ($1.kind == .image ? 48 : 32) }
    return min(maxHeight, chrome + rows)
  }

  static func frame(anchor: NSRect, size: NSSize, screens: [NSRect]) -> NSRect {
    CursorPopup.frame(anchor: anchor, size: size, screens: screens)
  }

  private func makePanel() -> CursorPanel {
    let p = CursorPanel(
      size: NSSize(width: Self.width, height: Self.maxHeight),
      content: PopupView(
        model: model, state: state,
        choose: { [weak self] item, plain in self?.choose(item, plain: plain) }))
    p.onKeyHandled = { [weak self] in self?.key($0) ?? false }
    return p
  }

  private func choose(_ item: ClipItem, plain: Bool) {
    close()
    model.paste(item, plainText: plain)
  }

  // MARK: Keyboard

  private func key(_ e: NSEvent) -> Bool {
    let used = handle(e)
    if used, isShown { place() }
    return used
  }

  /// True if the key was used here; anything else (letters, paste, caret keys) goes to the search box.
  private func handle(_ e: NSEvent) -> Bool {
    let items = model.filtered(state.query)
    let mods = e.modifierFlags.intersection([.command, .option, .control, .shift])
    let current = items.indices.contains(state.selection) ? items[state.selection] : nil
    func move(_ by: Int) {
      guard !items.isEmpty else { return }
      state.selection = max(0, min(items.count - 1, state.selection + by))
    }

    switch Int(e.keyCode) {
    case kVK_Escape:
      if state.query.isEmpty { close() } else { state.query = "" }
    case kVK_DownArrow: mods.contains(.command) ? move(items.count) : move(1)
    case kVK_UpArrow: mods.contains(.command) ? move(-items.count) : move(-1)
    case kVK_PageDown: move(8)
    case kVK_PageUp: move(-8)
    case kVK_Tab: move(mods.contains(.shift) ? -1 : 1)
    case kVK_Return, kVK_ANSI_KeypadEnter:
      if let current { choose(current, plain: mods.contains(.option) || mods.contains(.shift)) }
    case kVK_Delete, kVK_ForwardDelete:
      guard mods.contains(.command) else { return false }  // plain Delete edits the search text
      if let current {
        model.delete(current.id)
        state.selection = max(0, min(state.selection, items.count - 2))
      }
    default:
      let typed = e.charactersIgnoringModifiers ?? ""
      if mods == .command {
        if let n = Int(typed), (1...9).contains(n) {
          if items.indices.contains(n - 1) { choose(items[n - 1], plain: false) }
        } else if typed == "p", let current {
          model.togglePin(current.id)
          state.selection = model.filtered(state.query).firstIndex { $0.id == current.id } ?? 0
        } else if typed == "c", let current, !searchHasSelection {
          model.copy(current)
          close()
        } else {
          return false  // ⌘V, ⌘A, ⌘X, ⌘Z and the rest belong to the search box
        }
      } else if mods == .control, typed == "n" {
        move(1)
      } else if mods == .control, typed == "p" {
        move(-1)
      } else {
        return false  // letters and caret keys go to the search box
      }
    }
    return true
  }

  /// True while some of the search text is selected, so ⌘C copies that text rather than the row.
  private var searchHasSelection: Bool {
    ((panel?.firstResponder as? NSTextView)?.selectedRange().length ?? 0) > 0
  }
}

// MARK: Views

private struct PopupView: View {
  @ObservedObject var model: ClipboardModel
  @ObservedObject var state: PopupState
  let choose: (ClipItem, Bool) -> Void
  @Environment(\.colorScheme) private var scheme

  var body: some View {
    let items = model.filtered(state.query)
    VStack(spacing: 0) {
      // Search header
      HStack(spacing: 8) {
        Image(systemName: "magnifyingglass")
          .font(.system(size: 13, weight: .medium))
          .foregroundStyle(state.query.isEmpty ? Color.secondary : Color.accentColor)
          .accessibilityHidden(true)
        AutoFocusField(
          placeholder: String(localized: "Type to search clipboard…"), text: $state.query)
        Spacer(minLength: 4)
        if model.paused {
          HStack(spacing: 4) {
            StatusDot(color: KitbagUI.warning, size: 5.5)
            Text("Paused").font(.caption2.weight(.semibold)).foregroundStyle(KitbagUI.warning)
          }
          .padding(.horizontal, 6)
          .padding(.vertical, 2)
          .background(KitbagUI.warning.opacity(0.14), in: Capsule())
        }
        Pill(verbatim: "\(items.count)")
          .monospacedDigit()
          .accessibilityLabel("\(items.count) items")
      }
      .padding(.horizontal, 14)
      .frame(height: 42)

      Divider().opacity(0.55)

      if items.isEmpty {
        VStack(spacing: 6) {
          Image(systemName: state.query.isEmpty ? "doc.on.clipboard" : "magnifyingglass")
            .font(.system(size: 24, weight: .light))
            .foregroundStyle(.tertiary)
          Text(state.query.isEmpty ? "Nothing copied yet" : "No matches")
            .font(.callout)
            .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
      } else {
        ScrollViewReader { proxy in
          ScrollView {
            LazyVStack(spacing: 2) {
              ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                ClipRow(
                  model: model, item: item, selected: index == state.selection,
                  badge: index < 9 ? "⌘\(index + 1)" : nil
                )
                .contentShape(Rectangle())
                .onHover { hovering in
                  if hovering && state.selection != index {
                    state.selection = index
                  }
                }
                .onTapGesture { choose(item, false) }
                .contextMenu {
                  Button("Paste") { choose(item, false) }
                  Button("Paste as Plain Text") { choose(item, true) }
                  Divider()
                  Button(item.pinned ? "Unpin" : "Pin to Top") { model.togglePin(item.id) }
                  Button("Delete", role: .destructive) { model.delete(item.id) }
                }
                .accessibilityAddTraits(.isButton)
                .accessibilityAction(named: "Paste as plain text") { choose(item, true) }
                .id(item.id)
              }
            }
            .padding(6)
          }
          .contentMargins(.trailing, 12, for: .scrollContent)  // keeps rows clear of the scroll bar
          .onChange(of: state.selection) { _, new in
            if items.indices.contains(new) { proxy.scrollTo(items[new].id) }
          }
          .onChange(of: state.opened) { _, _ in
            if let first = items.first { proxy.scrollTo(first.id, anchor: .top) }
          }
        }
      }

      Divider().opacity(0.55)

      // Footer with source info + crisp keycap hints
      HStack(spacing: 8) {
        if items.indices.contains(state.selection) {
          Text(Self.info(items[state.selection]))
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .truncationMode(.middle)
        }
        Spacer(minLength: 4)
        HStack(spacing: 6) {
          hint("↵", "Paste")
          hint("⌥↵", "Plain")
          hint("⌘P", "Pin")
        }
        .fixedSize()
      }
      .padding(.horizontal, 12)
      .frame(height: 32)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background { GlassTint() }  // follows Settings ▸ Surface translucency
    .overlay(
      RoundedRectangle(cornerRadius: 14, style: .continuous)
        .strokeBorder(
          scheme == .dark ? Color.white.opacity(0.14) : Color.black.opacity(0.11),
          lineWidth: 0.75
        )
    )
  }

  private func hint(_ key: String, _ label: LocalizedStringKey) -> some View {
    HStack(spacing: 3) {
      KeycapBadge(key)
      Text(label).font(.caption2).foregroundStyle(.secondary)
    }
  }

  /// "Safari · 5m ago" for the selected item.
  static func info(_ item: ClipItem) -> String {
    let ago = RelativeDateTimeFormatter()
    ago.unitsStyle = .abbreviated
    let when =
      -item.date.timeIntervalSinceNow < 5
      ? "now" : ago.localizedString(for: item.date, relativeTo: Date())
    return [item.app, when].compactMap { $0 }.joined(separator: " · ")
  }
}

/// One history row, shared by the pop-up and the menu tab.
struct ClipRow: View {
  let model: ClipboardModel
  let item: ClipItem
  var selected = false
  var badge: String?
  /// A second line (source app and age), for lists with room for it.
  var detail: String?

  var body: some View {
    HStack(spacing: 9) {
      if item.kind == .image {
        ClipThumb(model: model, item: item)
      } else {
        Image(systemName: item.symbol)
          .font(.system(size: 11.5, weight: .medium))
          .foregroundStyle(selected ? Color.white.opacity(0.9) : Color.secondary)
          .frame(width: 22, height: 22)
          .background(
            selected ? Color.white.opacity(0.16) : Color.primary.opacity(0.06),
            in: RoundedRectangle(cornerRadius: 6, style: .continuous)
          )
      }
      VStack(alignment: .leading, spacing: 0) {
        Text(item.title)
          .font(.callout)
          .lineLimit(1)
          .truncationMode(.tail)
          .foregroundStyle(selected ? Color.white : Color.primary)
        if let detail {
          Text(detail)
            .font(.caption2)
            .lineLimit(1)
            .foregroundStyle(selected ? Color.white.opacity(0.8) : Color.secondary)
        }
      }
      Spacer(minLength: 4)
      if item.pinned {
        Image(systemName: "pin.fill")
          .font(.system(size: 9.5))
          .foregroundStyle(selected ? Color.white.opacity(0.9) : KitbagUI.warning)
      }
      if let badge {
        Text(badge)
          .font(.system(size: 10, weight: .medium, design: .rounded).monospacedDigit())
          .foregroundStyle(selected ? Color.white.opacity(0.8) : Color.secondary.opacity(0.75))
      }
    }
    .padding(.horizontal, 8)
    .frame(height: item.kind == .image ? 46 : (detail == nil ? 30 : 38))
    .background {
      if selected {
        RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.accentColor)
      }
    }
    .accessibilityElement(children: .combine)
    .accessibilityAddTraits(selected ? .isSelected : [])
  }
}

@MainActor private final class ThumbBox: ObservableObject {
  @Published var image: NSImage?
}

private struct ClipThumb: View {
  let model: ClipboardModel
  let item: ClipItem
  @StateObject private var box = ThumbBox()

  var body: some View {
    Group {
      if let image = box.image {
        Image(nsImage: image).resizable().aspectRatio(contentMode: .fit)
      } else {
        Image(systemName: "photo").foregroundStyle(.secondary)
      }
    }
    .frame(width: 56, height: 36)
    .background(
      Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6, style: .continuous)
    )
    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
    .overlay(
      RoundedRectangle(cornerRadius: 6, style: .continuous)
        .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
    )
    .task(id: item.id) { box.image = await model.thumbnail(item) }
  }
}

/// A real, focused text field for the pop-up: caret, selection, paste and input methods all work.
private struct AutoFocusField: NSViewRepresentable {
  let placeholder: String
  @Binding var text: String

  func makeCoordinator() -> Coordinator { Coordinator(self) }

  func makeNSView(context: Context) -> NSTextField {
    let tf = NSTextField()
    tf.isBordered = false
    tf.drawsBackground = false
    tf.focusRingType = .none
    tf.font = .systemFont(ofSize: NSFont.systemFontSize(for: .regular) - 1, weight: .medium)
    tf.placeholderString = placeholder
    tf.lineBreakMode = .byTruncatingHead
    tf.usesSingleLineMode = true
    tf.cell?.isScrollable = true
    tf.delegate = context.coordinator
    tf.setAccessibilityLabel(placeholder)
    return tf
  }

  func updateNSView(_ tf: NSTextField, context: Context) {
    context.coordinator.parent = self
    if tf.stringValue != text { tf.stringValue = text }
  }

  final class Coordinator: NSObject, NSTextFieldDelegate {
    var parent: AutoFocusField
    init(_ parent: AutoFocusField) { self.parent = parent }

    func controlTextDidChange(_ obj: Notification) {
      guard let tf = obj.object as? NSTextField, parent.text != tf.stringValue else { return }
      parent.text = tf.stringValue
    }
  }
}
