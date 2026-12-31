import Foundation

/// A saved prompt, picked by typing "/" in Help Me Write.
struct PromptShortcut: Codable, Identifiable, Equatable {
  var id = UUID()
  var name: String
  var prompt: String

  /// The name as it is typed after the slash.
  var title: String {
    let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
    return name.hasPrefix("/") ? String(name.dropFirst()) : name
  }

  var isUsable: Bool {
    !title.isEmpty && !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
  }

  static let builtIn: [PromptShortcut] = [
    make(1, "Fix typo", "Proofread it. Correct every spelling, grammar and punctuation mistake, even in casual text (\"a email\" becomes \"an email\"). Don't rephrase what is already correct."),
    make(2, "Shorter", "Make it shorter and clearer."),
    make(3, "Formal", "Rewrite it in a more formal tone."),
    make(4, "Friendly", "Rewrite it in a warmer, friendlier tone."),
    make(5, "Reply", "Write a reply to this."),
    make(6, "Summarize", "Summarize it in a few short sentences."),
    make(7, "Translate to English", "Translate it into natural English."),
  ]

  /// Fixed ids, so a deleted built-in can be told apart from one that is still there.
  private static func make(_ n: UInt8, _ name: String, _ prompt: String) -> PromptShortcut {
    let id = UUID(uuid: (0x4B, 0x69, 0x74, 0x62, 0x61, 0x67, 0x40, 0, 0x80, 0, 0, 0, 0, 0, 0, n))
    return PromptShortcut(id: id, name: name, prompt: prompt)
  }

  // MARK: Typing "/"

  /// The slash being typed at the end of the text: where it starts, and what follows it. A slash
  /// inside a word ("and/or", a web address) doesn't count.
  static func slash(in text: String) -> (start: String.Index, query: String)? {
    guard let start = text.lastIndex(of: "/") else { return nil }
    if start > text.startIndex, !text[text.index(before: start)].isWhitespace { return nil }
    let query = text[text.index(after: start)...]
    if query.first?.isWhitespace == true || query.contains(where: \.isNewline) { return nil }
    return (start, String(query))
  }

  /// Shortcuts whose name has the text in it; those starting with it come first.
  static func matches(_ query: String, in all: [PromptShortcut]) -> [PromptShortcut] {
    let query = query.trimmingCharacters(in: .whitespaces)
    guard !query.isEmpty else { return all }
    func at(_ s: PromptShortcut) -> Bool? {
      s.title.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]).map {
        $0.lowerBound == s.title.startIndex
      }
    }
    return all.filter { at($0) == true } + all.filter { at($0) == false }
  }

  /// "/fix typo some text" typed in full, without picking from the list.
  static func parse(_ text: String, in all: [PromptShortcut]) -> (shortcut: PromptShortcut, text: String)? {
    guard text.hasPrefix("/") else { return nil }
    let body = text.dropFirst()
    for shortcut in all.sorted(by: { $0.title.count > $1.title.count }) {
      guard let found = body.range(of: shortcut.title, options: [.caseInsensitive, .anchored]) else { continue }
      let rest = body[found.upperBound...]
      guard rest.first?.isWhitespace ?? true else { continue }
      return (shortcut, rest.trimmingCharacters(in: .whitespacesAndNewlines))
    }
    return nil
  }
}
