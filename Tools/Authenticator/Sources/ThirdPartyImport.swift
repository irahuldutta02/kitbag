import Foundation
import KitbagCore

/// Reading the export files of other authenticator apps, plain or protected with a password.
/// The formats are described in Rust/core/src/account_import.rs.
enum ThirdPartyImport {
  typealias Failure = ImportError

  struct Result {
    var entries: [AuthEntry]
    /// Entries in the file that can't be used here (counter-based codes, damaged entries).
    var unusable: Int
  }

  static func parse(_ data: Data, as source: ImportSource, password: String?) throws -> Result {
    let kind: AccountSource =
      switch source {
      case .proton: .proton
      case .twoFAS: .twoFas
      case .google: .google
      }
    let found = try readAccountsFile(data: data, source: kind, password: password)
    return Result(entries: found.accounts.map(AuthEntry.init), unusable: Int(found.unusable))
  }
}

enum ImportSource: String, CaseIterable, Identifiable {
  case proton, twoFAS, google
  var id: String { rawValue }

  var name: String {
    switch self {
    case .proton: return "Proton Authenticator"
    case .twoFAS: return "2FAS Auth"
    case .google: return "Google Authenticator"
    }
  }

  var symbol: String {
    switch self {
    case .proton: return "shield.lefthalf.filled"
    case .twoFAS: return "2.circle.fill"
    case .google: return "g.circle.fill"
    }
  }

  /// Shown under the button: how to get the file out of the other app.
  var howTo: String {
    switch self {
    case .proton:
      return "In Proton Authenticator open Settings ▸ Export and choose a plain-text file or one protected with a password."
    case .twoFAS:
      return "In 2FAS open Settings ▸ 2FAS Backup ▸ Export to file (a .2fas file, with or without a password)."
    case .google:
      return "In Google Authenticator tap ⋮ ▸ Transfer accounts ▸ Export accounts. Scan the QR code(s) it shows with this Mac."
    }
  }
}
