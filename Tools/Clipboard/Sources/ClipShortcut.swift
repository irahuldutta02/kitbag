import Carbon.HIToolbox
import KitbagCore

extension KeyShortcut {
  static let clipboardPrefix = "kitbag.clipboard"
  static let clipboardDefault = KeyShortcut(
    keyCode: UInt32(kVK_ANSI_V), modifiers: UInt32(cmdKey | optionKey), label: "V")
}
