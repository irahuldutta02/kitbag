import AppKit
import SwiftUI

/// The one look for every shortcut in Settings: its keys as key caps in a button that opens a menu.
/// `menu` holds what can be picked.
private struct ShortcutControl<Menus: View>: View {
  let title: LocalizedStringKey
  /// Empty when the shortcut is off.
  let keys: [String]
  @ViewBuilder let menu: () -> Menus

  var body: some View {
    Menu(content: menu) {
      HStack(spacing: 4) {
        if keys.isEmpty {
          Text("Off").font(.callout).foregroundStyle(.secondary).padding(.horizontal, 3)
        } else {
          ForEach(Array(keys.enumerated()), id: \.offset) { KeyCap(text: $0.element) }
        }
        Image(systemName: "chevron.up.chevron.down")
          .font(.system(size: 9, weight: .semibold))
          .foregroundStyle(.secondary)
          .padding(.horizontal, 3)
      }
      .shortcutField(active: false)
    }
    .menuStyle(.button)
    .buttonStyle(.plain)
    .menuIndicator(.hidden)
    .fixedSize()
    .accessibilityLabel(Text(title))
    .accessibilityValue(keys.isEmpty ? Text("Off") : Text(keys.joined(separator: " ")))
  }
}

/// Centres the title on the control, which a labelled row would line up by its text instead.
private struct ShortcutRowLayout<Control: View>: View {
  let title: LocalizedStringKey
  @ViewBuilder let control: () -> Control

  var body: some View {
    HStack {
      Text(title)
      Spacer(minLength: 12)
      control()
    }
  }
}

private struct KeyCap: View {
  let text: String
  @Environment(\.colorScheme) private var scheme

  var body: some View {
    HStack(spacing: 4) {
      if text.hasPrefix("🌐") { Image(systemName: "globe").font(.system(size: 11, weight: .medium)) }
      Text(text.replacingOccurrences(of: "🌐 ", with: ""))
    }
    .font(.system(size: 12, weight: .medium, design: .rounded))
    .padding(.horizontal, 6)
    .frame(minWidth: 22, minHeight: 20)
    .background(
      scheme == .dark ? Color.white.opacity(0.12) : Color.white,
      in: RoundedRectangle(cornerRadius: 5, style: .continuous)
    )
    .overlay(
      RoundedRectangle(cornerRadius: 5, style: .continuous)
        .strokeBorder(Color.primary.opacity(scheme == .dark ? 0.14 : 0.16), lineWidth: 0.5))
  }
}

extension View {
  fileprivate func shortcutField(active: Bool) -> some View {
    padding(.horizontal, 4)
      .frame(height: 28)
      .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
      .overlay(
        RoundedRectangle(cornerRadius: 8, style: .continuous)
          .strokeBorder(active ? Color.accentColor : Color.primary.opacity(0.1), lineWidth: active ? 1.5 : 0.5)
      )
      .contentShape(Rectangle())
  }
}

@MainActor private final class RecorderBox: ObservableObject {
  /// Only one shortcut is recorded at a time, or both would take the same keys.
  static weak var active: RecorderBox?
  @Published var recording = false
  @Published var errorMessage: String?
  var monitor: Any?
  var onPause: ((Bool) -> Void)?

  func begin(onPause: @escaping (Bool) -> Void, onKey: @escaping (NSEvent) -> Void) {
    Self.active?.end()
    Self.active = self
    self.onPause = onPause
    errorMessage = nil
    recording = true
    onPause(true)
    monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { e in
      onKey(e)
      return nil
    }
  }

  func end() {
    guard recording else { return }
    if let monitor { NSEvent.removeMonitor(monitor) }
    monitor = nil
    recording = false
    if Self.active === self { Self.active = nil }
    onPause?(false)
    onPause = nil
  }
}

/// A Settings row for a shortcut of your own choice.
public struct ShortcutRecorderRow: View {
  let title: LocalizedStringKey
  let current: KeyShortcut?
  let defaultShortcut: KeyShortcut?
  let works: Bool
  let keysWhenUnset: [String]
  let onPause: (Bool) -> Void
  let onSet: (KeyShortcut?) -> Bool
  let allowsOff: Bool

  @StateObject private var box = RecorderBox()

  /// - Parameters:
  ///   - works: False if another app owns the current shortcut, which the row then says.
  ///   - keysWhenUnset: The keys that work while no shortcut is set, offered in place of turning it off.
  ///   - onPause: While new keys are being pressed, the current shortcut must not fire.
  ///   - onSet: Returns false if another app owns the new one.
  public init(
    _ title: LocalizedStringKey, current: KeyShortcut?, defaultShortcut: KeyShortcut?, works: Bool = true,
    allowsOff: Bool = true, keysWhenUnset: [String] = [], onPause: @escaping (Bool) -> Void,
    onSet: @escaping (KeyShortcut?) -> Bool
  ) {
    self.title = title
    self.current = current
    self.defaultShortcut = defaultShortcut
    self.works = works
    self.allowsOff = allowsOff
    self.keysWhenUnset = keysWhenUnset
    self.onPause = onPause
    self.onSet = onSet
  }

  public var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      ShortcutRowLayout(title: title) {
        if box.recording {
          HStack(spacing: 6) {
            Text("Press the new keys").font(.callout).foregroundStyle(Color.accentColor).padding(.leading, 5)
            Button { box.end() } label: {
              Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help("Cancel (Esc)")
            .accessibilityLabel("Cancel")
          }
          .shortcutField(active: true)
        } else {
          ShortcutControl(title: title, keys: current?.keys ?? keysWhenUnset) { choices }
        }
      }
      if let message = box.errorMessage ?? (works || current == nil ? nil : String(localized: "Another app already uses these keys.")) {
        Label(message, systemImage: "exclamationmark.triangle.fill")
          .font(.caption)
          .foregroundStyle(KitbagUI.warning)
      }
    }
    .onDisappear { box.end() }
  }

  @ViewBuilder private var choices: some View {
    if let d = defaultShortcut { choice(d.display, isOn: current == d) { set(d) } }
    if !keysWhenUnset.isEmpty { choice(ShortcutKeys.title(keysWhenUnset), isOn: current == nil) { set(nil) } }
    if let c = current, c != defaultShortcut { choice(c.display, isOn: true) {} }
    Divider()
    Button("Record New Shortcut…") { record() }
    if allowsOff, keysWhenUnset.isEmpty {
      Divider()
      choice(String(localized: "Off"), isOn: current == nil) { set(nil) }
    }
  }

  private func set(_ new: KeyShortcut?) {
    box.errorMessage = nil
    if new != current, !onSet(new) { box.errorMessage = String(localized: "\(new?.display ?? "") is taken by another app. Try a different one.") }
  }

  private func record() {
    box.begin(onPause: onPause) { e in
      if e.keyCode == 53 { return box.end() }  // Esc
      let mods = KeyShortcut.carbonModifiers(e.modifierFlags)
      guard KeyShortcut.isUsableGlobally(mods) else {
        NSSound.beep()
        box.errorMessage = String(localized: "Include ⌘, ⌃ or ⌥ so the shortcut doesn't get in the way of typing.")
        return
      }
      box.end()
      set(KeyShortcut(keyCode: UInt32(e.keyCode), modifiers: mods, label: KeyShortcut.label(for: e)))
    }
  }
}

/// A Settings row for keys that can only be picked from a list, such as a modifier held on its own.
public struct ShortcutChoiceRow<Keys: Hashable>: View {
  let title: LocalizedStringKey
  @Binding var selection: Keys
  let options: [Keys]
  let off: Keys
  let keys: (Keys) -> [String]

  public init(
    _ title: LocalizedStringKey, selection: Binding<Keys>, options: [Keys], off: Keys, keys: @escaping (Keys) -> [String]
  ) {
    self.title = title
    _selection = selection
    self.options = options
    self.off = off
    self.keys = keys
  }

  public var body: some View {
    ShortcutRowLayout(title: title) {
      ShortcutControl(title: title, keys: selection == off ? [] : keys(selection)) {
        ForEach(options.filter { $0 != off }, id: \.self) { option in
          choice(ShortcutKeys.title(keys(option)), isOn: selection == option) { selection = option }
        }
        Divider()
        choice(String(localized: "Off"), isOn: selection == off) { selection = off }
      }
    }
  }
}

enum ShortcutKeys {
  /// For a menu, which shows plain text. The same key twice is a double press.
  static func title(_ keys: [String]) -> String {
    if keys.count == 2, keys[0] == keys[1] { return String(localized: "\(keys[0]) twice") }
    return keys.joined(separator: " + ")
  }
}

/// A menu item with a tick beside the one in use.
@MainActor private func choice(_ title: String, isOn: Bool, pick: @escaping () -> Void) -> some View {
  Toggle(title, isOn: Binding(get: { isOn }, set: { _ in pick() }))
}
