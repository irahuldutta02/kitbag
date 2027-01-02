import Foundation
import KitbagCore

struct RestoreSummary: Equatable {
  var added = 0
  var skipped = 0  // already in the app
  var invalid = 0
  /// False if the file wasn't a backup at all.
  var recognized = true
  /// Set when accounts couldn't be saved (locked, or a Keychain error), as opposed to already being here.
  var failure: String?
}

/// The saved list of accounts and the backup file: readable JSON with every account's secret and its
/// standard `otpauth://` link. Written and read by Rust/core/src/accounts.rs.
enum Backup {
  static func save(_ entries: [AuthEntry]) -> Data { encodeAccounts(accounts: entries.map(Account.init)) }
  static func load(_ data: Data) throws -> [AuthEntry] {
    try backend { try decodeAccounts(data: data) }.map(AuthEntry.init)
  }

  static func encode(_ entries: [AuthEntry]) -> Data {
    encodeAccountBackup(accounts: entries.map(Account.init), links: entries.map(\.uri))
  }

  /// Accepts this app's backup, a bare list of accounts, or text containing `otpauth://` links.
  /// Returns the usable accounts and how many entries were unusable; nil if not recognized.
  static func decode(_ data: Data) -> (entries: [AuthEntry], invalid: Int)? {
    decodeAccountBackup(data: data).map { ($0.accounts.map(AuthEntry.init), Int($0.invalid)) }
  }
}

extension Account {
  init(_ e: AuthEntry) {
    self.init(
      id: e.id.uuidString, title: e.title, issuer: e.issuer, secret: e.secret, digits: Int64(e.digits),
      period: Int64(e.period), hash: e.algorithm.hash, steam: e.kind == .steam, pinned: e.pinned,
      created: e.created.timeIntervalSince1970, copies: Int64(e.copies))
  }
}

extension AuthEntry {
  init(_ a: Account) {
    self.init(
      id: UUID(uuidString: a.id) ?? UUID(), title: a.title, issuer: a.issuer, secret: a.secret,
      digits: Int(a.digits), period: Int(a.period), algorithm: OTPAlgorithm(a.hash),
      kind: a.steam ? .steam : .totp, pinned: a.pinned, created: Date(timeIntervalSince1970: a.created),
      copies: Int(a.copies))
  }
}
