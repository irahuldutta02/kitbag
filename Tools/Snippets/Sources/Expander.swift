import Foundation
import KitbagCore

/// Watches what has been typed and says when it ends in a keyword.
struct TriggerMatcher {
  private let typed = KeywordWatcher()

  func reset() { typed.reset() }
  func backspace() { typed.backspace() }

  /// The snippet whose keyword was just completed; the longest if several end here.
  func type(_ text: String, snippets: [Snippet]) -> Snippet? {
    typed.type(text: text, keywords: snippets.map(\.keyword)).map { snippets[Int($0)] }
  }
}

/// Fills in the placeholders: `{date}`, `{time}`, `{datetime}`, `{day}` (each taking
/// `format="dd/MM/yyyy"` and `offset="+1d"`), `{clipboard}`, `{uuid}` and `{cursor}`.
struct SnippetRenderer {
  var now = Date()
  var clipboard = ""

  /// The text, and how far to move the cursor left afterwards (for `{cursor}`).
  func render(_ text: String) -> (text: String, cursorBack: Int) {
    let filled = fillSnippet(text: text, clipboard: clipboard, now: now.timeIntervalSince1970)
    return (filled.text, Int(filled.cursorBack))
  }
}
