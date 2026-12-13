import Foundation
import KitbagCore

/// Where the accounts are kept. Production uses the Keychain; tests use a file.
protocol VaultStorage {
  func load() throws -> Data?
  /// `interactive: false` must never show a system password prompt: it throws `VaultLocked` instead.
  func load(interactive: Bool) throws -> Data?
  func save(_ data: Data) throws
  /// `interactive: false` must never show a system password prompt either.
  func save(_ data: Data, interactive: Bool) throws
}

extension VaultStorage {
  func load(interactive: Bool) throws -> Data? { try load() }
  func save(_ data: Data, interactive: Bool) throws { try save(data) }
}

/// The Keychain item exists but macOS wants the user's password before handing it over
/// (typical right after the app was reinstalled or updated).
struct VaultLocked: Error {}

struct VaultError: LocalizedError {
  let message: String
  var errorDescription: String? { message }
}

/// The accounts live in Kitbag's shared Keychain item (with the backup secrets), so macOS asks
/// for the Mac password at most once per update for all of them.
struct KeychainVault: VaultStorage {
  var keychain = KitbagKeychain.shared

  func load() throws -> Data? { try load(interactive: true) }

  func load(interactive: Bool) throws -> Data? {
    try mapped { try keychain.get(.authenticatorVault, interactive: interactive) }
  }

  func save(_ data: Data) throws { try save(data, interactive: true) }

  func save(_ data: Data, interactive: Bool) throws {
    try mapped { try keychain.set(.authenticatorVault, data, interactive: interactive) }
  }

  private func mapped<T>(_ body: () throws -> T) throws -> T {
    do {
      return try body()
    } catch is KitbagKeychain.Locked {
      throw VaultLocked()
    } catch {
      throw VaultError(message: error.localizedDescription)
    }
  }
}

struct FileVault: VaultStorage {
  let url: URL
  func load() throws -> Data? { try? Data(contentsOf: url) }
  func save(_ data: Data) throws { try data.write(to: url, options: .atomic) }
}
