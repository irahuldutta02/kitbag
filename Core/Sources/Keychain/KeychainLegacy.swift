import Foundation
import LocalAuthentication
import Security

/// Where Kitbag's secrets used to live, so they can be moved into the encrypted file.
protocol LegacySecrets: Sendable {
  /// Whether an old item holds this secret. Never prompts.
  func contains(_ key: KitbagKeychain.Key) -> Bool
  /// Every old secret, or nil if there are none. With `interactive: false` it never prompts and
  /// throws `Locked` instead. Throws too if the user declines, so nothing is ever read as "empty".
  func load(interactive: Bool) throws -> [String: Data]?
  /// Deletes the old items, if macOS lets it without asking.
  func removeAll()
}

/// The login Keychain: Kitbag's shared item (v1.11) and the older one-item-per-secret entries.
///
/// macOS ties a login-keychain item to the exact build that may read it, so each read after an update
/// shows a password prompt. That is why the secrets are moved out, once.
struct KeychainLegacy: LegacySecrets {
  private let service = "com.irahuldutta.Kitbag.secrets"
  private let account = "secrets"
  /// Marks that the one-item-per-secret entries were already folded into the shared item.
  private static let migratedKey = "_migrated"

  private var base: [String: Any] {
    [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
  }

  func contains(_ key: KitbagKeychain.Key) -> Bool {
    let names = storedNames()
    if names?.contains(Self.migratedKey) == true { return names!.contains(key.rawValue) }
    return names?.contains(key.rawValue) == true || Self.exists(key.legacy.service, key.legacy.account)
  }

  func load(interactive: Bool) throws -> [String: Data]? {
    var dict: [String: Data]?
    if let data = try Self.readItem(service, account, interactive: interactive) {
      let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)
      guard let shared = plist as? [String: Data] else { throw KitbagKeychain.Failure(status: errSecDecode) }
      dict = shared
    }
    if dict?[Self.migratedKey] == nil {
      for key in KitbagKeychain.Key.allCases where dict?[key.rawValue] == nil {
        guard Self.exists(key.legacy.service, key.legacy.account),
          let data = try Self.readItem(key.legacy.service, key.legacy.account, interactive: interactive)
        else { continue }
        dict = (dict ?? [:]).merging([key.rawValue: data]) { $1 }
      }
    }
    return dict?.filter { $0.key != Self.migratedKey }
  }

  func removeAll() {
    Self.silently { _ = Self.deleteItem(service, account) }
    for key in KitbagKeychain.Key.allCases {
      Self.silently { _ = Self.deleteItem(key.legacy.service, key.legacy.account) }
    }
  }

  private func storedNames() -> Set<String>? {
    var q = base
    q[kSecReturnAttributes as String] = true
    var out: CFTypeRef?
    guard Self.silently({ SecItemCopyMatching(q as CFDictionary, &out) }) == errSecSuccess else { return nil }
    let generic = (out as? [String: Any])?[kSecAttrGeneric as String] as? Data ?? Data()
    return Set(String(decoding: generic, as: UTF8.self).split(separator: ",").map(String.init))
  }

  // MARK: Keychain calls

  private static func exists(_ service: String, _ account: String) -> Bool {
    let q: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
      kSecAttrAccount as String: account, kSecReturnAttributes as String: true,
    ]
    return silently { SecItemCopyMatching(q as CFDictionary, nil) } == errSecSuccess
  }

  /// nil only when the item is genuinely missing; a denied read throws, so it is never mistaken for "empty".
  private static func readItem(_ service: String, _ account: String, interactive: Bool) throws -> Data? {
    var q: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
      kSecAttrAccount as String: account, kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne,
    ]
    if !interactive {
      let ctx = LAContext()
      ctx.interactionNotAllowed = true
      q[kSecUseAuthenticationContext as String] = ctx
    }
    var out: CFTypeRef?
    let status = interactive ? SecItemCopyMatching(q as CFDictionary, &out) : silently { SecItemCopyMatching(q as CFDictionary, &out) }
    if status == errSecItemNotFound { return nil }
    switch status {
    case errSecSuccess: break
    case errSecInteractionNotAllowed, errSecInteractionRequired, errSecAuthFailed, errSecUserCanceled: throw KitbagKeychain.Locked()
    default: throw KitbagKeychain.Failure(status: status)
    }
    guard let data = out as? Data else { throw KitbagKeychain.Failure(status: errSecDecode) }
    return data
  }

  private static func deleteItem(_ service: String, _ account: String) -> OSStatus {
    SecItemDelete(
      [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
        as CFDictionary)
  }

  /// Runs a Keychain call that must not show a password prompt. The login keychain ignores
  /// `LAContext.interactionNotAllowed`; only this switch keeps its "allow access" dialog from appearing.
  /// It is process-wide, so every legacy Keychain call is made under `KitbagKeychain`'s lock.
  @discardableResult
  private static func silently<T>(_ body: () -> T) -> T {
    guard let get = interactionGet, let set = interactionSet else { return body() }
    var was: DarwinBoolean = true
    _ = get(&was)
    _ = set(false)
    defer { _ = set(was.boolValue) }
    return body()
  }

  // Looked up by name: Apple deprecated these without offering a replacement for the login keychain,
  // and calling them directly only adds build warnings.
  private typealias GetInteraction = @convention(c) (UnsafeMutablePointer<DarwinBoolean>) -> OSStatus
  private typealias SetInteraction = @convention(c) (Bool) -> OSStatus
  private static let interactionGet: GetInteraction? = symbol("SecKeychainGetUserInteractionAllowed")
  private static let interactionSet: SetInteraction? = symbol("SecKeychainSetUserInteractionAllowed")
  private static func symbol<T>(_ name: String) -> T? {
    dlsym(UnsafeMutableRawPointer(bitPattern: -2), name).map { unsafeBitCast($0, to: T.self) }  // RTLD_DEFAULT
  }
}
