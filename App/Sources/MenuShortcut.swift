import Carbon.HIToolbox
import KitbagCore
import SwiftUI

/// The global shortcut that opens and closes the menu pop-up (⌥⌘K unless changed).
@MainActor
final class MenuShortcut: ObservableObject {
  static let shared = MenuShortcut()
  static let defaultShortcut = KeyShortcut(
    keyCode: UInt32(kVK_ANSI_K), modifiers: UInt32(cmdKey | optionKey), label: "K")
  private static let prefix = "kitbag.menu.shortcut"

  /// `nil` when turned off.
  @Published private(set) var shortcut: KeyShortcut?
  /// False if another app already owns the shortcut.
  @Published private(set) var works = true
  private let hotKey = GlobalHotKey()

  private init() {
    shortcut = KeyShortcut.load(from: .standard, prefix: Self.prefix, default: Self.defaultShortcut)
  }

  func start(onPress: @escaping () -> Void) {
    hotKey.onPress = onPress
    register()
  }

  private func register() {
    guard let s = shortcut else {
      hotKey.unregister()
      works = true
      return
    }
    works = hotKey.register(keyCode: s.keyCode, modifiers: s.modifiers)
  }

  /// Keeps the old shortcut and returns false if another app owns the new one.
  func set(_ new: KeyShortcut?) -> Bool {
    if let new, !hotKey.register(keyCode: new.keyCode, modifiers: new.modifiers) {
      register()
      return false
    }
    shortcut = new
    KeyShortcut.save(new, to: .standard, prefix: Self.prefix)
    register()
    return true
  }

  /// While a new shortcut is being typed, the current one must not fire.
  func pause(_ paused: Bool) { paused ? hotKey.unregister() : register() }
}

struct MenuShortcutSection: View {
  @ObservedObject private var menu = MenuShortcut.shared

  var body: some View {
    Section {
      ShortcutRecorderRow(
        "Open Kitbag menu", current: menu.shortcut, defaultShortcut: MenuShortcut.defaultShortcut,
        onPause: { menu.pause($0) }, onSet: { menu.set($0) })
      if !menu.works {
        Label("Shortcut is taken by another app.", systemImage: "exclamationmark.triangle.fill")
          .font(.caption)
          .foregroundStyle(KitbagUI.warning)
      }
    } header: {
      Text("Shortcut")
    } footer: {
      Text("⌥⌘← and ⌥⌘→ switch tabs.")
    }
  }
}
