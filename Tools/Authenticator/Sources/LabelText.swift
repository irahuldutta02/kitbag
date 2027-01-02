import KitbagCore

/// Cleans account names that arrive from other apps and links. Exports often keep text in the form
/// it had inside a link: spaces as `+`, special characters as `%26`, or HTML such as `&amp;`.
/// `Amazon+Web+Services+(AWS)` should read `Amazon Web Services (AWS)`.
enum LabelText {
  static func clean(_ text: String) -> String { cleanLabel(text: text) }

  /// Both names of an account, cleaned.
  static func cleaned(_ e: AuthEntry) -> AuthEntry {
    var e = e
    e.issuer = clean(e.issuer)
    let title = clean(e.title)
    e.title = title.isEmpty ? (e.issuer.isEmpty ? "Account" : e.issuer) : title
    return e
  }
}
