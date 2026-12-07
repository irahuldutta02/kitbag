import Foundation

/// A keyword and the text it turns into, stored and shared as
/// `[{"name": "...", "text": "...", "keyword": ":..."}]`.
struct Snippet: Identifiable, Equatable {
  var id = UUID()
  var name: String
  var text: String
  /// What you type to get the text. Empty for a snippet that is only kept in the list.
  var keyword: String

  struct Unreadable: LocalizedError {
    var errorDescription: String? {
      String(localized: "That file isn't a list of snippets with a name, text and keyword.")
    }
  }

  private struct Record: Codable {
    var name: String?
    var text: String
    var keyword: String?
  }

  static func read(_ data: Data) throws -> [Snippet] {
    guard let records = try? JSONDecoder().decode([Record].self, from: data) else {
      throw Unreadable()
    }
    return records.map {
      let keyword = ($0.keyword ?? "").trimmingCharacters(in: .whitespaces)
      return Snippet(name: $0.name ?? keyword, text: $0.text, keyword: keyword)
    }
  }

  /// Written by hand to keep the fields in the order name, text, keyword.
  static func json(_ snippets: [Snippet]) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = .withoutEscapingSlashes
    func quoted(_ s: String) throws -> String {
      String(decoding: try encoder.encode(s), as: UTF8.self)
    }
    let entries = try snippets.map { s in
      var fields = [
        "    \"name\": \(try quoted(s.name))", "    \"text\": \(try quoted(s.text))",
      ]
      if !s.keyword.isEmpty { fields.append("    \"keyword\": \(try quoted(s.keyword))") }
      return "  {\n" + fields.joined(separator: ",\n") + "\n  }"
    }
    return Data((entries.isEmpty ? "[]\n" : "[\n" + entries.joined(separator: ",\n") + "\n]\n").utf8)
  }
}
