import AppKit
import Carbon.HIToolbox

/// A customizable global keyboard shortcut (virtual key code + Carbon modifier flags).
public struct KeyShortcut: Equatable, Sendable {
  public var keyCode: UInt32
  public var modifiers: UInt32
  public var label: String

  public init(keyCode: UInt32, modifiers: UInt32, label: String) {
    self.keyCode = keyCode
    self.modifiers = modifiers
    self.label = label
  }

  /// The Globe / fn key on its own. It can't be a global hot key, so whoever offers it watches it itself.
  public static let fn = KeyShortcut(keyCode: UInt32(kVK_Function), modifiers: 0, label: "fn")
  public var isFn: Bool { keyCode == UInt32(kVK_Function) && modifiers == 0 }

  /// One for each key to press.
  public var keys: [String] {
    if isFn { return ["🌐 fn"] }
    let all = [(controlKey, "⌃"), (optionKey, "⌥"), (shiftKey, "⇧"), (cmdKey, "⌘")]
    return all.filter { modifiers & UInt32($0.0) != 0 }.map(\.1) + [label]
  }

  public var display: String { keys.joined() }

  public static func carbonModifiers(_ flags: NSEvent.ModifierFlags) -> UInt32 {
    var m: UInt32 = 0
    if flags.contains(.control) { m |= UInt32(controlKey) }
    if flags.contains(.option) { m |= UInt32(optionKey) }
    if flags.contains(.shift) { m |= UInt32(shiftKey) }
    if flags.contains(.command) { m |= UInt32(cmdKey) }
    return m
  }

  /// A global shortcut needs ⌘, ⌃ or ⌥; Shift alone would take over capital letters everywhere.
  public static func isUsableGlobally(_ modifiers: UInt32) -> Bool {
    modifiers & UInt32(cmdKey | controlKey | optionKey) != 0
  }

  /// A readable name for the key of a key-down event.
  public static func label(for event: NSEvent) -> String {
    let named: [Int: String] = [
      kVK_Space: "Space", kVK_Return: "Return", kVK_Tab: "Tab", kVK_Delete: "Delete",
      kVK_LeftArrow: "←", kVK_RightArrow: "→", kVK_UpArrow: "↑", kVK_DownArrow: "↓",
      kVK_F1: "F1", kVK_F2: "F2", kVK_F3: "F3", kVK_F4: "F4", kVK_F5: "F5", kVK_F6: "F6",
      kVK_F7: "F7", kVK_F8: "F8", kVK_F9: "F9", kVK_F10: "F10", kVK_F11: "F11", kVK_F12: "F12",
    ]
    if let n = named[Int(event.keyCode)] { return n }
    return (event.charactersIgnoringModifiers ?? "?").uppercased()
  }

  // MARK: Persistence

  /// Loads a saved shortcut, returning `nil` if the user explicitly cleared it, or `fallback` if never set.
  public static func load(from d: UserDefaults, prefix: String, default fallback: KeyShortcut?)
    -> KeyShortcut?
  {
    if d.bool(forKey: "\(prefix).disabled") { return nil }
    guard let code = d.object(forKey: "\(prefix).key") as? Int,
      let mods = d.object(forKey: "\(prefix).mods") as? Int,
      let label = d.string(forKey: "\(prefix).label")
    else { return fallback }
    return KeyShortcut(keyCode: UInt32(code), modifiers: UInt32(mods), label: label)
  }

  public static func save(_ shortcut: KeyShortcut?, to d: UserDefaults, prefix: String) {
    if let s = shortcut {
      d.set(false, forKey: "\(prefix).disabled")
      d.set(Int(s.keyCode), forKey: "\(prefix).key")
      d.set(Int(s.modifiers), forKey: "\(prefix).mods")
      d.set(s.label, forKey: "\(prefix).label")
    } else {
      d.set(true, forKey: "\(prefix).disabled")
      d.removeObject(forKey: "\(prefix).key")
      d.removeObject(forKey: "\(prefix).mods")
      d.removeObject(forKey: "\(prefix).label")
    }
  }
}
