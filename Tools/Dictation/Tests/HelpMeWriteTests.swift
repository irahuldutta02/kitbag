import XCTest

@testable import Dictation

final class HelpMeWriteTests: XCTestCase {
  private let command = HoldKeys.rightCommandBit
  private let option = HoldKeys.rightOptionBit
  private var both: UInt64 { command | option }

  private func gesture() -> HoldGesture {
    HoldGesture(speakKeys: .rightCommandOption, typeKeys: .rightOption)
  }

  func testHoldingRightOptionOpensTyping() {
    var g = gesture()
    XCTAssertEqual(g.flags(option, at: 0), [])
    XCTAssertEqual(g.timer(at: 0.2), [])  // not held long enough yet
    XCTAssertEqual(g.timer(at: 0.4), [.openType])
    XCTAssertEqual(g.flags(0, at: 0.6), [.typeReleased])
    XCTAssertFalse(g.isActive)
  }

  func testHoldingBothSpeaksWhicheverComesFirst() {
    for first in [command, option] {
      var g = gesture()
      XCTAssertEqual(g.flags(first, at: 0), [])
      XCTAssertEqual(g.flags(both, at: 0.05), [])
      XCTAssertEqual(g.timer(at: 0.2), [.startSpeak])
      XCTAssertEqual(g.flags(first, at: 2), [.endSpeak])
      XCTAssertEqual(g.flags(0, at: 2.05), [])
      XCTAssertFalse(g.isActive)
    }
  }

  func testQuickTapsDoNothing() {
    var g = gesture()
    _ = g.flags(option, at: 0)
    XCTAssertEqual(g.flags(0, at: 0.2), [])
    XCTAssertNil(g.deadline)
    _ = g.flags(both, at: 1)
    XCTAssertEqual(g.timer(at: 1.15), [.startSpeak])
    XCTAssertEqual(g.flags(0, at: 1.3), [.cancelSpeak])
  }

  func testAKeyMakesItAShortcutNotAGesture() {
    var g = gesture()
    _ = g.flags(option, at: 0)
    XCTAssertEqual(g.otherInput(), [])
    XCTAssertEqual(g.timer(at: 1), [])
    XCTAssertEqual(g.flags(both, at: 1.1), [])  // blocked until everything is let go
    XCTAssertNil(g.deadline)
    XCTAssertEqual(g.flags(0, at: 1.2), [])

    _ = g.flags(both, at: 2)
    _ = g.timer(at: 2.15)
    XCTAssertEqual(g.otherInput(), [.cancelSpeak])
    XCTAssertEqual(g.flags(0, at: 3), [])
  }

  func testKeyAfterTypingOpenedCancelsIt() {
    var g = gesture()
    _ = g.flags(option, at: 0)
    _ = g.timer(at: 0.4)
    XCTAssertEqual(g.otherInput(), [.cancelType])
  }

  func testLeftKeysAndExtraModifiersAreIgnored() {
    var g = gesture()
    XCTAssertEqual(g.flags(0x20, at: 0), [])  // left option
    XCTAssertNil(g.deadline)
    XCTAssertEqual(g.flags(option | 0x2, at: 0), [])  // with shift
    XCTAssertNil(g.deadline)
  }

  func testAddingCommandWhileTypingSwitchesToSpeaking() {
    var g = gesture()
    _ = g.flags(option, at: 0)
    XCTAssertEqual(g.timer(at: 0.4), [.openType])
    _ = g.flags(both, at: 0.6)
    XCTAssertEqual(g.timer(at: 0.75), [.startSpeak])
    XCTAssertEqual(g.flags(0, at: 2), [.endSpeak])
  }

  func testTypeKeysContainingTheSpeakKey() {
    var g = HoldGesture(speakKeys: .rightOption, typeKeys: .rightCommandOption)
    _ = g.flags(option, at: 0)
    _ = g.flags(both, at: 0.05)
    XCTAssertEqual(g.timer(at: 0.45), [.openType])
  }

  func testOffNeverMatches() {
    var g = HoldGesture(speakKeys: .off, typeKeys: .off)
    XCTAssertEqual(g.flags(0, at: 0), [])
    XCTAssertEqual(g.flags(both, at: 0), [])
    XCTAssertNil(g.deadline)
  }

  func testSlashOpensShortcuts() {
    let all = PromptShortcut.builtIn
    XCTAssertEqual(PromptShortcut.slash(in: "/")?.query, "")
    XCTAssertEqual(PromptShortcut.slash(in: "teh text /fix ty")?.query, "fix ty")
    for text in ["and/or", "https://a.b/c", "yes / no", "/fix\n", ""] { XCTAssertNil(PromptShortcut.slash(in: text)) }
    XCTAssertEqual(PromptShortcut.matches("", in: all), all)
    XCTAssertEqual(PromptShortcut.matches("f", in: all).prefix(3).map(\.title), ["Fix typo", "Formal", "Friendly"])
    XCTAssertEqual(PromptShortcut.matches("ENGLISH", in: all).map(\.title), ["Translate to English"])
    XCTAssertTrue(PromptShortcut.matches("fix typo teh", in: all).isEmpty)
  }

  func testShortcutTypedInFull() {
    let all = PromptShortcut.builtIn + [PromptShortcut(name: "/Fix", prompt: "x")]
    let typed = PromptShortcut.parse("/fix typo helo wrld", in: all)
    XCTAssertEqual(typed?.shortcut.title, "Fix typo")
    XCTAssertEqual(typed?.text, "helo wrld")
    XCTAssertEqual(PromptShortcut.parse("/fix this", in: all)?.shortcut.prompt, "x")
    XCTAssertNil(PromptShortcut.parse("/fixing", in: all))
    XCTAssertNil(PromptShortcut.parse("/usr/bin", in: all))
  }

  @MainActor func testShortcutsAreSaved() {
    let d = UserDefaults(suiteName: "kitbag.shortcuts.test")!
    d.removePersistentDomain(forName: "kitbag.shortcuts.test")
    let s = DictationSettings(defaults: d)
    XCTAssertEqual(s.shortcuts, PromptShortcut.builtIn)
    XCTAssertEqual(Set(s.shortcuts.map(\.id)).count, s.shortcuts.count)
    s.shortcuts = [PromptShortcut(name: "Standup", prompt: "Write my standup.")]
    XCTAssertEqual(DictationSettings(defaults: d).shortcuts, s.shortcuts)
    s.shortcuts = []
    XCTAssertTrue(DictationSettings(defaults: d).shortcuts.isEmpty)
    d.removePersistentDomain(forName: "kitbag.shortcuts.test")
  }

  @MainActor func testShortcutMenu() {
    let s = HelpMeWriteState()
    s.shortcuts = PromptShortcut.builtIn
    XCTAssertTrue(s.menu.isEmpty)
    s.input = "/"
    s.moveInMenu(-1)
    XCTAssertEqual(s.menuIndex, s.menu.count - 1)
    s.input = "/f"
    XCTAssertEqual(s.menuIndex, 0)
    s.menuClosed = true
    XCTAssertTrue(s.menu.isEmpty)
    s.input = "/fi"
    XCTAssertEqual(s.menu.map(\.title), ["Fix typo"])
    s.phase = .writing
    XCTAssertTrue(s.menu.isEmpty)
  }

  func testTextAroundTheCursorCountsUTF16() {
    let (before, after) = ContextReader.around("😀 hello world", range: CFRange(location: 3, length: 5))
    XCTAssertEqual(before, "😀 ")
    XCTAssertEqual(after, " world")
    XCTAssertEqual(ContextReader.around("ab", range: CFRange(location: 99, length: 5)).before, "ab")
  }

  @MainActor func testSettingsDefaults() {
    let d = UserDefaults(suiteName: "kitbag.helpmewrite.test")!
    d.removePersistentDomain(forName: "kitbag.helpmewrite.test")
    let s = DictationSettings(defaults: d)
    XCTAssertEqual(s.speakKeys, .rightCommandOption)
    XCTAssertEqual(s.typeKeys, .rightOption)
    XCTAssertEqual(s.writeProvider, "claude")
    XCTAssertTrue(s.writeSeesScreen)
    XCTAssertFalse(s.writeInsertsSpoken)
    s.typeKeys = .off
    XCTAssertEqual(DictationSettings(defaults: d).typeKeys, .off)
    d.removePersistentDomain(forName: "kitbag.helpmewrite.test")
    d.set("off", forKey: "dictation.provider")
    XCTAssertEqual(DictationSettings(defaults: d).writeProvider, "local")
  }
}
