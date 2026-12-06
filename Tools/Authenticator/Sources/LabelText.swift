import Foundation

/// Cleans account names that arrive from other apps and links. Exports often keep text in the form
/// it had inside a link: spaces as `+`, special characters as `%26`, or HTML such as `&amp;`.
/// `Amazon+Web+Services+(AWS)` should read `Amazon Web Services (AWS)`.
enum LabelText {
  static func clean(_ text: String) -> String {
    var s = text.trimmingCharacters(in: .whitespacesAndNewlines)
    s = decodeEntities(s)
    if s.range(of: "%[0-9A-Fa-f]{2}", options: .regularExpression) != nil, let d = s.removingPercentEncoding {
      s = d
    }
    // A `+` standing in for a space: no real spaces, not an email address, and a `+` between words
    // (so "C++" and "name+tag@example.com" are left alone).
    if !s.contains(" "), !s.contains("@"), s.range(of: "[^+\\s]\\+[^+\\s]", options: .regularExpression) != nil {
      s = s.replacingOccurrences(of: "+", with: " ")
    }
    while s.contains("  ") { s = s.replacingOccurrences(of: "  ", with: " ") }
    return s.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  /// `&amp;`, `&lt;`, `&gt;`, `&quot;`, `&apos;`, and numeric forms such as `&#39;` or `&#x27;`.
  static func decodeEntities(_ s: String) -> String {
    guard s.contains("&") else { return s }
    var out = s
    let named = ["&quot;": "\"", "&apos;": "'", "&lt;": "<", "&gt;": ">", "&nbsp;": " "]
    for (k, v) in named { out = out.replacingOccurrences(of: k, with: v) }
    if let regex = try? NSRegularExpression(pattern: "&#([xX]?)([0-9A-Fa-f]+);") {
      let ns = out as NSString
      var result = ""
      var last = 0
      for m in regex.matches(in: out, range: NSRange(location: 0, length: ns.length)) {
        result += ns.substring(with: NSRange(location: last, length: m.range.location - last))
        let hex = ns.substring(with: m.range(at: 1)).isEmpty == false
        let digits = ns.substring(with: m.range(at: 2))
        if let n = UInt32(digits, radix: hex ? 16 : 10), let u = Unicode.Scalar(n) {
          result += String(Character(u))
        } else {
          result += ns.substring(with: m.range)
        }
        last = m.range.location + m.range.length
      }
      result += ns.substring(from: last)
      out = result
    }
    return out.replacingOccurrences(of: "&amp;", with: "&")
  }

  /// Both names of an account, cleaned.
  static func cleaned(_ e: AuthEntry) -> AuthEntry {
    var e = e
    e.issuer = clean(e.issuer)
    let title = clean(e.title)
    e.title = title.isEmpty ? (e.issuer.isEmpty ? "Account" : e.issuer) : title
    return e
  }
}
