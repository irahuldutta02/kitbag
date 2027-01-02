import Carbon.HIToolbox
import Testing

@testable import KitbagCore

@Suite struct KeyShortcutTests {
  @Test func showsOneCapForEachKey() {
    let all = KeyShortcut(keyCode: 49, modifiers: UInt32(cmdKey | shiftKey | optionKey | controlKey), label: "Space")
    #expect(all.keys == ["⌃", "⌥", "⇧", "⌘", "Space"] && all.display == "⌃⌥⇧⌘Space")
    #expect(KeyShortcut.fn.keys == ["🌐 fn"])
  }

  @Test func namesKeysInMenus() {
    #expect(ShortcutKeys.title(["🌐 fn", "🌐 fn"]) == "🌐 fn twice")
    #expect(ShortcutKeys.title(["Right ⌘", "Right ⌥"]) == "Right ⌘ + Right ⌥")
  }
}
