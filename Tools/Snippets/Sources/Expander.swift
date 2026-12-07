import Foundation

/// Watches what has been typed and says when it ends in a keyword.
struct TriggerMatcher {
  private(set) var buffer = ""
  private static let limit = 100

  mutating func reset() { buffer = "" }

  mutating func backspace() {
    if !buffer.isEmpty { buffer.removeLast() }
  }

  /// The snippet whose keyword was just completed; the longest if several end here.
  mutating func type(_ text: String, snippets: [Snippet]) -> Snippet? {
    var found: Snippet?
    for character in text {
      buffer.append(character)
      if buffer.count > Self.limit { buffer.removeFirst(buffer.count - Self.limit) }
      let match = snippets.filter { !$0.keyword.isEmpty && buffer.hasSuffix($0.keyword) }
        .max { $0.keyword.count < $1.keyword.count }
      if let match {
        found = match
        buffer = ""
      }
    }
    return found
  }
}

/// Fills in the placeholders: `{date}`, `{time}`, `{datetime}`, `{day}` (each taking
/// `format="dd/MM/yyyy"` and `offset="+1d"`), `{clipboard}`, `{uuid}` and `{cursor}`.
/// Any other braces are left as they are.
struct SnippetRenderer {
  var now = Date()
  var clipboard = ""

  private static let placeholder = try! NSRegularExpression(
    pattern: #"\{(date|time|datetime|day|clipboard|cursor|uuid)((?:\s+\w+="[^"]*")*)\s*\}"#)
  private static let attribute = try! NSRegularExpression(pattern: #"(\w+)="([^"]*)""#)

  /// The text, and how far to move the cursor left afterwards (for `{cursor}`).
  func render(_ text: String) -> (text: String, cursorBack: Int) {
    let source = text as NSString
    var out = ""
    var cursor: Int?
    var end = 0
    for match in Self.placeholder.matches(in: text, range: NSRange(location: 0, length: source.length))
    {
      out += source.substring(with: NSRange(location: end, length: match.range.location - end))
      end = NSMaxRange(match.range)
      let kind = source.substring(with: match.range(at: 1))
      let options = Self.attributes(source.substring(with: match.range(at: 2)))
      switch kind {
      case "clipboard": out += clipboard
      case "uuid": out += UUID().uuidString
      case "cursor": cursor = out.count
      default: out += date(kind, options)
      }
    }
    out += source.substring(from: end)
    return (out, cursor.map { max(0, out.count - $0) } ?? 0)
  }

  private static func attributes(_ text: String) -> [String: String] {
    let source = text as NSString
    var out: [String: String] = [:]
    for m in attribute.matches(in: text, range: NSRange(location: 0, length: source.length)) {
      out[source.substring(with: m.range(at: 1))] = source.substring(with: m.range(at: 2))
    }
    return out
  }

  private func date(_ kind: String, _ options: [String: String]) -> String {
    let formats = [
      "date": "d MMM yyyy", "time": "h:mm a", "datetime": "d MMM yyyy 'at' h:mm a", "day": "EEEE",
    ]
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = options["format"] ?? formats[kind]
    return formatter.string(from: Self.shift(now, by: options["offset"] ?? ""))
  }

  /// "+2d -1M": minutes (m), hours (h), days (d), months (M), years (y).
  static func shift(_ date: Date, by offset: String) -> Date {
    let units: [Character: Calendar.Component] = [
      "m": .minute, "h": .hour, "d": .day, "M": .month, "y": .year,
    ]
    return offset.split(separator: " ").reduce(date) { result, step in
      guard let last = step.last, let unit = units[last], let n = Int(step.dropLast()) else {
        return result
      }
      return Calendar.current.date(byAdding: unit, value: n, to: result) ?? result
    }
  }
}
