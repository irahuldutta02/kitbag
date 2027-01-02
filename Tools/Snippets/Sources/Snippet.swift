import Foundation
import KitbagCore

/// A keyword and the text it turns into, stored and shared as
/// `[{"name": "...", "text": "...", "keyword": ":..."}]` (Rust/core/src/snippets.rs).
struct Snippet: Identifiable, Equatable {
  var id = UUID()
  var name: String
  var text: String
  /// What you type to get the text. Empty for a snippet that is only kept in the list.
  var keyword: String

  static func read(_ data: Data) throws -> [Snippet] {
    try backend { try readSnippets(data: data) }.map(Snippet.init)
  }

  static func json(_ snippets: [Snippet]) -> Data {
    Data(writeSnippets(snippets: snippets.map(SnippetText.init)).utf8)
  }
}

extension Snippet {
  init(_ s: SnippetText) { self.init(name: s.name, text: s.text, keyword: s.keyword) }
}

extension SnippetText {
  init(_ s: Snippet) { self.init(name: s.name, text: s.text, keyword: s.keyword) }
}
