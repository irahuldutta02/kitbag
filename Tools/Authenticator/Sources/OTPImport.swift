import Foundation
import KitbagCore

/// Turns what a QR code or a pasted link says into accounts: `otpauth://` links, and the
/// `otpauth-migration://` export of Google Authenticator (which holds many accounts at once).
enum OTPImport {
  static func parse(_ text: String) -> [AuthEntry] { readOtpLinks(text: text).map(AuthEntry.init) }
  static func entry(_ link: String) -> AuthEntry? { parse(link).first }
}

extension AuthEntry {
  init(_ a: ImportedAccount) {
    self.init()
    title = a.title
    issuer = a.issuer
    secret = a.secret
    digits = Int(a.digits)
    period = Int(a.period)
    algorithm = OTPAlgorithm(a.hash)
    kind = a.steam ? .steam : .totp
  }
}
