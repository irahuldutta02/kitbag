import Foundation

/// The rules of one typing run, with no clock or UI. A "word" in WPM is five characters.
struct TypingTest {
  let words: [String]
  /// What was typed for each finished word; its count is the index of the current word.
  private(set) var typed: [String] = []
  private(set) var current = ""
  private(set) var keystrokes = 0
  private(set) var mistakes = 0

  init(words: [String]) { self.words = words }

  var index: Int { typed.count }
  var finished: Bool { index >= words.count }

  /// Adds one character. A space finishes the current word.
  mutating func type(_ character: Character) {
    guard !finished else { return }
    let word = words[index]
    if character == " " {
      guard !current.isEmpty else { return }
      keystrokes += 1
      if current != word { mistakes += 1 }
      typed.append(current)
      current = ""
      return
    }
    guard current.count < word.count + 8 else { return }  // don't run off the line
    let position = current.count
    keystrokes += 1
    if position >= word.count || Array(word)[position] != character { mistakes += 1 }
    current.append(character)
  }

  /// Removes one character. At the start of a word it goes back only to a word that was wrong.
  mutating func deleteBackward() {
    if !current.isEmpty {
      current.removeLast()
    } else if let last = typed.last, last != words[index - 1] {
      current = typed.removeLast()
    }
  }

  /// Clears the current word, first going back to a wrong one if the current word is empty.
  mutating func deleteWord() {
    if current.isEmpty { deleteBackward() }
    current = ""
  }

  /// Characters that count: finished words typed exactly (with their space), and the right start of
  /// the current word.
  var correctCharacters: Int {
    var total = 0
    for (i, entry) in typed.enumerated() where entry == words[i] { total += entry.count + 1 }
    if !finished, words[index].hasPrefix(current) { total += current.count }
    return total
  }

  func wpm(seconds: Double) -> Int {
    seconds > 0 ? Int((Double(correctCharacters) / 5 / (seconds / 60)).rounded()) : 0
  }

  /// Every key counted, right or wrong.
  func rawWPM(seconds: Double) -> Int {
    seconds > 0 ? Int((Double(keystrokes) / 5 / (seconds / 60)).rounded()) : 0
  }

  /// Share of keys that were right the first time; fixing a mistake doesn't undo it.
  var accuracy: Int {
    keystrokes > 0 ? Int((Double(keystrokes - mistakes) / Double(keystrokes) * 100).rounded()) : 100
  }

  /// Splits the words into lines of at most `width` characters, as ranges of word indices.
  static func lines(_ words: [String], width: Int) -> [Range<Int>] {
    var lines: [Range<Int>] = []
    var start = 0
    var length = 0
    for (i, word) in words.enumerated() {
      let added = length == 0 ? word.count : length + 1 + word.count
      if added > width, i > start {
        lines.append(start..<i)
        start = i
        length = word.count
      } else {
        length = added
      }
    }
    if start < words.count { lines.append(start..<words.count) }
    return lines
  }
}

/// Common English words, the usual material for a typing test.
enum WordList {
  static let common = """
    the be of and a to in he have it that for they with as not on she at by this we you do but from or
    which one would all will there say who make when can more if no man out other so what time up go
    about than into could state only new year some take come these know see use get like then first
    any work now may such give over think most even find day also after way many must look before
    great back through long where much should well people down own just because good each those feel
    seem how high too place little world very still nation hand old life tell write become here show
    house both between need mean call develop under last right move thing general school never same
    another begin while number part turn real leave might want point form off child few small since
    against ask late home interest large person end open public follow during present without again
    hold govern around possible head consider word program problem however lead system set order eye
    plan run keep face fact group play stand increase early course change help line
    """.split(whereSeparator: \.isWhitespace).map(String.init)

  static func random(_ count: Int) -> [String] {
    var words: [String] = []
    while words.count < count {
      let next = common.randomElement()!
      if next != words.last { words.append(next) }
    }
    return words
  }
}
