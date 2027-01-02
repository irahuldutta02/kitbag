import Foundation
import Testing

@testable import Snippets

private let sample = #"""
  [
    {
      "name": "Website",
      "text": "https://example.com/projects",
      "keyword": ":site"
    },
    {
      "name": "Signature",
      "text": "Best regards,\nAda \"A\" Lovelace",
      "keyword": ":sign"
    },
    {
      "name": "Date",
      "text": "{date format=\"MM/dd/yyyy\"}",
      "keyword": ":date"
    }
  ]

  """#

@Test func readsAndWritesTheSameJSON() throws {
  let snippets = try Snippet.read(Data(sample.utf8))
  #expect(snippets.map(\.keyword) == [":site", ":sign", ":date"])
  #expect(snippets[1].text == "Best regards,\nAda \"A\" Lovelace")
  #expect(String(decoding: try Snippet.json(snippets), as: UTF8.self) == sample)
}

@Test func refusesOtherFiles() {
  #expect(throws: (any Error).self) { try Snippet.read(Data(#"{"a":1}"#.utf8)) }
}

@Test func matchesTypedKeywords() {
  let all = [
    Snippet(name: "a", text: "Ada", keyword: ":name"),
    Snippet(name: "b", text: "longer", keyword: "x:name"),
    Snippet(name: "c", text: "never", keyword: ""),
  ]
  var m = TriggerMatcher()
  #expect(m.type("hello :nam", snippets: all) == nil)
  #expect(m.type("e", snippets: all)?.text == "Ada")
  _ = m.type(":naX", snippets: all)
  m.backspace()
  #expect(m.type("me", snippets: all)?.text == "Ada")
  m.reset()
  #expect(m.type("x:name", snippets: all)?.text == "longer")
}

@Test func fillsInPlaceholders() {
  var renderer = SnippetRenderer(now: Date(timeIntervalSince1970: 86_400 * 200 + 43_200))
  renderer.clipboard = "{date}"  // pasted as it is, not filled in again
  #expect(renderer.render(#"{date format="MM/dd/yyyy"}"#).text == "07/20/1970")
  #expect(renderer.render(#"{date format="dd" offset="+1d"}"#).text == "21")
  #expect(renderer.render("a {clipboard} b").text == "a {date} b")
  #expect(renderer.render("${HOME} {x} {}").text == "${HOME} {x} {}")
  let cursor = renderer.render("<b>{cursor}</b>")
  #expect(cursor.text == "<b></b>")
  #expect(cursor.cursorBack == 4)
}

@Test @MainActor func importReplacesAndRestoreOnlyAdds() throws {
  let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).json")
  defer { try? FileManager.default.removeItem(at: url) }
  let store = SnippetStore(url: url)
  store.upsert(Snippet(name: "a", text: "old", keyword: ":a"))
  let other = [
    Snippet(name: "a", text: "new", keyword: ":a"), Snippet(name: "b", text: "b", keyword: ":b"),
  ]
  #expect(store.merge(other, replacing: false) == (added: 1, updated: 0))
  #expect(store.snippets.first?.text == "old")
  #expect(store.merge(other, replacing: true) == (added: 0, updated: 1))
  #expect(store.snippets.first?.text == "new")
  #expect(SnippetStore(url: url).snippets.count == 2)
}

@Test func datesMatchAppleFormats() {
  let apple = DateFormatter()
  apple.locale = Locale(identifier: "en_US_POSIX")
  let patterns = [
    "d MMM yyyy", "h:mm a", "d MMM yyyy 'at' h:mm a", "EEEE", "EEE, dd/MM/yy", "yyyy-MM-dd'T'HH:mm:ssZ", "MMMM d, y",
    "YYYY ww w", "D DDD", "QQQ yyyy", "kk K hh H", "ss.SSS", "XXX", "xx", "''yy", "e EEEEE", "LLLL", "MMMMM",
  ]
  for day in stride(from: 0.0, to: 900, by: 17.37) {
    let date = Date(timeIntervalSince1970: 1_767_000_000 + day * 86_400)
    for pattern in patterns {
      apple.dateFormat = pattern
      let ours = SnippetRenderer(now: date).render("{date format=\"\(pattern)\"}").text
      #expect(ours == apple.string(from: date), "\(pattern)")
    }
  }
}
