import Foundation
import KitbagCore

enum OTPAlgorithm: String, CaseIterable, Identifiable {
  case sha1 = "SHA1", sha256 = "SHA256", sha512 = "SHA512"
  var id: String { rawValue }

  init(_ hash: CodeHash) {
    self =
      switch hash {
      case .sha1: .sha1
      case .sha256: .sha256
      case .sha512: .sha512
      }
  }

  var hash: CodeHash {
    switch self {
    case .sha1: .sha1
    case .sha256: .sha256
    case .sha512: .sha512
    }
  }
}

enum OTPKind: String, CaseIterable, Identifiable {
  case totp = "TOTP", steam = "STEAM"
  var id: String { rawValue }
}

/// RFC 4648 Base32, the format authenticator secrets are written in.
enum Base32 {
  /// Upper case, without the spaces, dashes and padding people copy along with a secret.
  static func normalize(_ s: String) -> String { base32Normalize(text: s) }
  static func decode(_ s: String) -> Data? { base32Decode(text: s) }
  static func encode(_ data: Data) -> String { base32Encode(data: data) }
}

/// One-time codes: TOTP (RFC 6238) and Steam Guard.
enum OTP {
  static let steamAlphabet = Array("23456789BCDFGHJKMNPQRTVWXY")

  static func code(
    secret: Data, algorithm: OTPAlgorithm, digits: Int, period: Int, kind: OTPKind, at date: Date
  ) -> String {
    oneTimeCode(
      secret: secret, hash: algorithm.hash, digits: UInt32(clamping: digits), period: UInt32(clamping: period),
      steam: kind == .steam, unixTime: date.timeIntervalSince1970)
  }

  /// Seconds until the current code changes.
  static func remaining(period: Int, at date: Date) -> Double {
    codeTimeLeft(period: Int64(period), time: date.timeIntervalSince1970)
  }

  /// "123456" -> "123 456", "12345678" -> "1234 5678"; Steam codes stay whole.
  static func grouped(_ code: String, kind: OTPKind) -> String {
    kind == .totp ? groupedCode(code: code) : code
  }
}
