import KitbagCore

/// One typing run; its rules are in Rust (typing.rs).
extension TypingTest {
  init(words: [String]) { self.init(words: words, typed: [], current: "", keystrokes: 0, mistakes: 0) }

  var index: Int { typed.count }
  var finished: Bool { index >= words.count }
  var correctCharacters: Int { Int(typingCorrect(test: self)) }
  var accuracy: Int { Int(typingScore(test: self, seconds: 0).accuracy) }

  mutating func type(_ character: Character) { self = typingKey(test: self, key: String(character)) }
  mutating func deleteBackward() { self = typingBackspace(test: self) }
  mutating func deleteWord() { self = typingDeleteWord(test: self) }

  func wpm(seconds: Double) -> Int { Int(typingScore(test: self, seconds: seconds).wpm) }
  func rawWPM(seconds: Double) -> Int { Int(typingScore(test: self, seconds: seconds).raw) }

  /// The words in lines of at most `width` characters, as ranges of word indices.
  static func lines(_ words: [String], width: Int) -> [Range<Int>] {
    typingLines(words: words, width: UInt32(width)).map { Int($0.start)..<Int($0.end) }
  }
}
