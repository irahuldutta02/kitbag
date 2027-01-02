import Foundation
import KitbagCore

/// One account. The title is the name you gave it (often the login), the issuer is the service.
struct AuthEntry: Identifiable, Equatable {
  var id = UUID()
  var title = ""
  var issuer = ""
  /// Normalized Base32 secret.
  var secret = ""
  var digits = 6
  var period = 30
  var algorithm = OTPAlgorithm.sha1
  var kind = OTPKind.totp
  var pinned = false
  var created = Date()
  /// How many times the code was copied; the most used accounts are listed first.
  var copies = 0

  var secretData: Data? { Base32.decode(secret) }
  var isValid: Bool { secretData != nil && !title.trimmingCharacters(in: .whitespaces).isEmpty }

  /// The big line in lists: the service if known, otherwise the title.
  var primary: String { issuer.isEmpty ? title : issuer }
  /// The small line: the account, when it adds something.
  var secondary: String? { issuer.isEmpty || title.caseInsensitiveCompare(issuer) == .orderedSame ? nil : title }

  func code(at date: Date = Date()) -> String {
    guard let data = secretData else { return "" }
    return OTP.code(secret: data, algorithm: algorithm, digits: digits, period: period, kind: kind, at: date)
  }

  func remaining(at date: Date = Date()) -> Double { OTP.remaining(period: period, at: date) }

  /// The code that takes over when the current one runs out.
  func nextCode(at date: Date = Date()) -> String { code(at: date.addingTimeInterval(remaining(at: date) + 0.5)) }

  /// The standard link other authenticator apps understand.
  var uri: String {
    accountLink(
      a: AccountLink(
        title: title, issuer: issuer, secret: secret, steam: kind == .steam, algorithm: algorithm.rawValue,
        digits: Int64(digits), period: Int64(period)))
  }

  func sameAccount(as other: AuthEntry) -> Bool {
    Base32.normalize(secret) == Base32.normalize(other.secret)
  }
}
