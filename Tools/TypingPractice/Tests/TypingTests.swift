import Foundation
import KitbagCore
import Testing

@testable import TypingPractice

struct TypingTests {
  private func typing(_ text: String, words: [String]) -> TypingTest {
    var test = TypingTest(words: words)
    text.forEach { test.type($0) }
    return test
  }

  @Test func correctTypingCountsWordsAndSpaces() {
    let test = typing("the cat ", words: ["the", "cat", "sat"])
    #expect(test.index == 2)
    #expect(test.correctCharacters == 8)
    #expect(test.accuracy == 100)
    #expect(test.wpm(seconds: 60) == 2)
  }

  @Test func wrongWordDoesNotCountAndCorrectionStaysAMistake() {
    var test = typing("tha", words: ["the", "cat"])
    test.deleteBackward()
    test.type("e")
    #expect(test.current == "the")
    #expect(test.mistakes == 1)
    #expect(test.accuracy == 75)
    #expect(typing("thx ", words: ["the", "cat"]).correctCharacters == 0)
  }

  @Test func backspaceReturnsOnlyToAWrongWord() {
    var right = typing("the ", words: ["the", "cat"])
    right.deleteBackward()
    #expect(right.index == 1)
    var wrong = typing("teh ", words: ["the", "cat"])
    wrong.deleteBackward()
    #expect(wrong.index == 0)
    #expect(wrong.current == "teh")
  }

  @Test func deleteWordClearsTheCurrentOrTheWrongPreviousWord() {
    var test = typing("the ca", words: ["the", "cat"])
    test.deleteWord()
    #expect(test.current == "" && test.index == 1)
    var wrong = typing("teh ", words: ["the", "cat"])
    wrong.deleteWord()
    #expect(wrong.current == "" && wrong.index == 0)
  }

  @Test func leadingSpaceIsIgnored() {
    #expect(typing(" ", words: ["the"]).keystrokes == 0)
  }

  @Test func linesFitTheWidth() {
    let words = ["aaaa", "bbbb", "cccc", "dd"]
    #expect(TypingTest.lines(words, width: 9) == [0..<2, 2..<4])
    #expect(TypingTest.lines(["toolongword"], width: 4) == [0..<1])
  }

  @MainActor @Test func bestSpeedIsKept() {
    let model = TypingModel(defaults: UserDefaults(suiteName: "kitbag.tests.\(UUID().uuidString)")!)
    model.test.words[0].forEach { model.type($0) }
    model.finish(after: 6)
    #expect(model.result?.isBest == true)
    #expect(model.best == model.result?.wpm)
    model.restart()
    #expect(model.result == nil)
  }
}
