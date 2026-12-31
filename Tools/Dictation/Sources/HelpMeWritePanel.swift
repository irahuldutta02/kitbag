import AppKit
import Carbon.HIToolbox
import KitbagCore
import SwiftUI

/// The floating window of Help Me Write. It takes the keyboard without making Kitbag the active app,
/// so the app you were in stays in front and receives the text.
@MainActor
final class HelpMeWritePanel {
  static let width: CGFloat = 460
  static let maxHeight: CGFloat = 460

  private unowned let controller: HelpMeWriteController
  private var panel: CursorPanel?
  /// The middle of the bottom edge, which stays put while the height changes.
  private var base = NSPoint.zero
  private var height: CGFloat = 60

  init(controller: HelpMeWriteController) { self.controller = controller }

  var isShown: Bool { panel?.isVisible ?? false }
  var isKey: Bool { panel?.isKeyWindow ?? false }
  var containsMouse: Bool { isShown && (panel?.frame.contains(NSEvent.mouseLocation) ?? false) }

  /// Opens at the bottom center of the screen the person is typing on.
  func show() {
    let anchor = CursorPopup.anchor()
    let point = NSPoint(x: anchor.midX, y: anchor.midY)
    let screen = NSScreen.screens.first { NSMouseInRect(point, $0.frame, false) } ?? NSScreen.main
    guard let area = (screen ?? NSScreen.screens.first)?.visibleFrame else { return }
    base = NSPoint(x: area.midX, y: area.minY + 24)
    let p = panel ?? makePanel()
    panel = p
    place()
    p.orderFrontRegardless()
  }

  func takeKeyboard() {
    guard let panel, panel.isVisible else { return }
    panel.makeKeyAndOrderFront(nil)
  }

  func hide() {
    panel?.orderOut(nil)
    panel?.contentView = nil
    panel = nil
  }

  private func place() {
    guard let panel else { return }
    let frame = NSRect(x: base.x - Self.width / 2, y: base.y, width: Self.width, height: height)
    if frame != panel.frame { panel.setFrame(frame, display: true) }
  }

  private func resize(to new: CGFloat) {
    let new = min(Self.maxHeight, ceil(new))
    guard new > 0, abs(new - height) > 0.5 else { return }
    height = new
    DispatchQueue.main.async { [weak self] in self?.place() }  // not while SwiftUI is laying out
  }

  private func makePanel() -> CursorPanel {
    let view = HelpMeWriteView(
      controller: controller, state: controller.state, levels: controller.levels,
      onHeight: { [weak self] in self?.resize(to: $0) })
    let p = CursorPanel(size: NSSize(width: Self.width, height: height), content: view)
    p.isMovableByWindowBackground = false
    p.onKeyHandled = { [weak self] in self?.handle($0) ?? false }
    return p
  }

  private func handle(_ e: NSEvent) -> Bool {
    let editor = panel?.firstResponder as? NSTextView
    // While an input method is composing (Hindi, Japanese…), its keys are its own.
    if editor?.hasMarkedText() == true { return false }
    let command = e.modifierFlags.contains(.command)
    switch Int(e.keyCode) {
    case kVK_Escape:
      controller.escape()
    case kVK_UpArrow where !controller.state.menu.isEmpty: controller.state.moveInMenu(-1)
    case kVK_DownArrow where !controller.state.menu.isEmpty: controller.state.moveInMenu(1)
    case kVK_Tab where !controller.state.menu.isEmpty: controller.submit()
    case kVK_Delete where controller.state.shortcut != nil && controller.state.input.isEmpty:
      controller.state.shortcut = nil
    case kVK_Return, kVK_ANSI_KeypadEnter:
      if e.modifierFlags.contains(.shift) {
        editor?.insertNewlineIgnoringFieldEditor(nil)
      } else if command {
        controller.insert()
      } else {
        controller.submit()
      }
    case kVK_ANSI_R where command:
      controller.retry()
    case kVK_ANSI_C where command && (editor?.selectedRange().length ?? 0) == 0:
      guard controller.state.phase == .result else { return false }
      controller.copy()
    case kVK_ANSI_V where command: editor?.paste(nil)  // no Edit menu to do these for us
    case kVK_ANSI_C where command: editor?.copy(nil)
    case kVK_ANSI_X where command: editor?.cut(nil)
    case kVK_ANSI_A where command: editor?.selectAll(nil)
    default:
      return false
    }
    return true
  }
}

private struct HeightKey: PreferenceKey {
  static let defaultValue: CGFloat = 0
  static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

struct HelpMeWriteView: View {
  let controller: HelpMeWriteController
  @ObservedObject var state: HelpMeWriteState
  @ObservedObject var levels: OverlayState
  let onHeight: (CGFloat) -> Void
  @FocusState private var focused: Bool

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      if !state.draft.isEmpty { answer }
      if let error = state.error {
        Label(error, systemImage: "exclamationmark.triangle.fill")
          .font(.callout).foregroundStyle(KitbagUI.danger)
          .fixedSize(horizontal: false, vertical: true)
      }
      if state.phase == .typing && !state.selection.isEmpty { selection }
      if !state.menu.isEmpty { shortcutMenu }
      switch state.phase {
      case .listening: listening
      case .transcribing, .writing: progress
      case .typing, .result: input
      }
      if state.phase == .result { resultActions }
    }
    .padding(12)
    .frame(width: HelpMeWritePanel.width, alignment: .leading)
    .fixedSize(horizontal: false, vertical: true)
    .background(GeometryReader { g in Color.clear.preference(key: HeightKey.self, value: g.size.height) })
    .frame(maxHeight: .infinity, alignment: .bottom)
    .onPreferenceChange(HeightKey.self) { onHeight($0) }
    .onChange(of: state.focus) { _, _ in focusInput() }
    .onAppear { focusInput() }
  }

  private func focusInput() {
    DispatchQueue.main.async { focused = true }
  }

  // MARK: Pieces

  private var answer: some View {
    ScrollViewReader { proxy in
      ScrollView {
        Text(state.draft)
          .font(.system(size: 13))
          .textSelection(.enabled)
          .frame(maxWidth: .infinity, alignment: .leading)
          .padding(9)
          .id("answer")
      }
      .frame(height: answerHeight)
      .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
      .onChange(of: state.draft) { _, _ in
        if state.phase == .writing { proxy.scrollTo("answer", anchor: .bottom) }
      }
    }
  }

  /// A scroll view has no height of its own, so it is worked out from the text.
  private var answerHeight: CGFloat {
    let box = NSSize(width: HelpMeWritePanel.width - 24 - 18, height: .greatestFiniteMagnitude)
    let text = state.draft as NSString
    let size = text.boundingRect(
      with: box, options: [.usesLineFragmentOrigin, .usesFontLeading],
      attributes: [.font: NSFont.systemFont(ofSize: 13)])
    return min(220, ceil(size.height) + 20)
  }

  private var listening: some View {
    HStack(spacing: 10) {
      Circle().fill(KitbagUI.danger).frame(width: 9, height: 9)
      Waveform(levels: levels.levels, color: .primary)
      Text("Listening…").font(.callout).foregroundStyle(.secondary)
      Spacer()
      Button("Done") { controller.toggleMicrophone() }.controlSize(.small)
    }
    .frame(height: 30)
  }

  private var progress: some View {
    HStack(spacing: 8) {
      ProgressView().controlSize(.small)
      Text("Writing…").font(.callout).foregroundStyle(.secondary)
      Spacer()
      Button("Stop") { controller.stopWriting() }.controlSize(.small)
    }
    .frame(height: 30)
  }

  private var placeholder: LocalizedStringKey {
    if state.shortcut != nil { return "Type or paste the text" }
    return state.draft.isEmpty ? "What should I write? Type / for shortcuts" : "Change something…"
  }

  /// The prompt shortcuts matching what follows the "/".
  private var shortcutMenu: some View {
    let menu = state.menu
    let row: CGFloat = 30
    return ScrollViewReader { scroll in
      ScrollView {
        VStack(spacing: 0) {
          ForEach(Array(menu.enumerated()), id: \.element.id) { i, shortcut in
            Button { controller.choose(shortcut) } label: {
              HStack(spacing: 10) {
                Text(shortcut.title).fontWeight(.medium).lineLimit(1).layoutPriority(1)
                Text(shortcut.prompt).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                Spacer(minLength: 0)
              }
              .padding(.horizontal, 10)
              .frame(height: row)
              .background(
                i == state.menuIndex ? Color.accentColor.opacity(0.22) : .clear,
                in: RoundedRectangle(cornerRadius: 7, style: .continuous))
              .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .id(shortcut.id)
          }
        }
      }
      .frame(height: row * CGFloat(min(menu.count, 7)))
      .onChange(of: state.menuIndex) { _, i in
        if menu.indices.contains(i) { scroll.scrollTo(menu[i].id) }
      }
    }
  }

  private var input: some View {
    HStack(alignment: .firstTextBaseline, spacing: 10) {
      if controller.usesClaude {
        ClaudeLogo().alignmentGuide(.firstTextBaseline) { $0[.bottom] - 3 }
      } else {
        Image(systemName: "sparkles").foregroundStyle(Color.accentColor)
      }
      if let shortcut = state.shortcut {
        Text(shortcut.title)
          .font(.callout.weight(.medium)).lineLimit(1)
          .foregroundStyle(Color.accentColor)
          .padding(.horizontal, 7).padding(.vertical, 2)
          .background(Color.accentColor.opacity(0.15), in: Capsule())
          .fixedSize()
          .onTapGesture { state.shortcut = nil }
          .help("Click to remove")
      }
      TextField(
        placeholder, text: $state.input, axis: .vertical
      )
      .textFieldStyle(.plain)
      .font(.system(size: 14))
      .lineLimit(1...5)
      .focused($focused)
      if state.screenBlocked {
        icon("lock.display", "Allow Screen Recording to use this window") { controller.toggleScreen() }
      } else if state.seesScreen {
        icon("macwindow", "This window is included. Click to leave it out.", on: true) { controller.toggleScreen() }
      } else if controller.canAddScreen {
        icon("macwindow", "Include this window") { controller.toggleScreen() }
      }
      icon("mic.fill", "Speak instead") { controller.toggleMicrophone() }
      icon("xmark", "Close") { controller.close() }
    }
    .padding(.horizontal, 4)
    .frame(minHeight: 30)
  }

  private func icon(
    _ symbol: String, _ help: LocalizedStringKey, on: Bool = false, action: @escaping () -> Void
  ) -> some View {
    Button(action: action) {
      Image(systemName: symbol)
        .foregroundStyle(on ? Color.accentColor : .secondary)
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .help(help)
    .accessibilityLabel(help)
  }

  /// The selected text that will be used, and the usual things to do with it.
  private var selection: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack(spacing: 6) {
        Image(systemName: "text.quote")
        Text(state.selection.trimmingCharacters(in: .whitespacesAndNewlines))
          .lineLimit(1).truncationMode(.tail)
        Spacer(minLength: 4)
        icon("xmark", "Don't use the selected text") { controller.removeSelection() }
      }
      .font(.caption).foregroundStyle(.secondary)
      HStack(spacing: 6) {
        ForEach(state.shortcuts.prefix(5)) { shortcut in
          Button { controller.choose(shortcut) } label: { Text(shortcut.title).lineLimit(1) }
            .controlSize(.small)
        }
      }
    }
    .padding(.horizontal, 4)
  }

  private var resultActions: some View {
    HStack(spacing: 8) {
      Button("Try again") { controller.retry() }.help("⌘R")
      Spacer()
      Button("Copy") { controller.copy() }.help("⌘C")
      Button(state.selection.isEmpty ? "Insert" : "Replace") { controller.insert() }
        .buttonStyle(.borderedProminent).help("↩")
    }
    .controlSize(.small)
  }
}
