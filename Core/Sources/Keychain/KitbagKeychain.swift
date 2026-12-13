import Foundation
import LocalAuthentication
import Security

/// All of Kitbag's secrets (Authenticator accounts, the backup key, the backup password) in ONE
/// Keychain item, read once and then kept in memory while Kitbag runs.
///
/// macOS ties a login-keychain item to the exact build that may read it, so after an update it asks
/// for the Mac password per item, per read. One item read once means one question per update, and
/// only when you open something that needs it: silent reads never show a prompt.
public final class KitbagKeychain: @unchecked Sendable {
  public static let shared = KitbagKeychain()

  public enum Key: String, CaseIterable, Sendable {
    case authenticatorVault, backupDeviceKey, backupPassword

    /// Where the secret lived before, in an item of its own. Moved into the shared item on first unlock.
    var legacy: (service: String, account: String) {
      switch self {
      case .authenticatorVault: return ("com.irahuldutta.Kitbag.authenticator", "vault")
      case .backupDeviceKey: return ("Kitbag Backup Key", "device")
      case .backupPassword: return ("Kitbag Backup Password", "backup")
      }
    }
  }

  /// macOS wants the user's password first, and this read wasn't allowed to ask (or the user said no).
  public struct Locked: Error {}

  public struct Failure: LocalizedError {
    public let status: OSStatus
    public var errorDescription: String? {
      "Keychain: " + (SecCopyErrorMessageString(status, nil) as String? ?? "error \(status)")
    }
  }

  /// Marks that the old one-item-per-secret entries were already moved over.
  private static let migratedKey = "_migrated"

  private let service: String
  private let account = "secrets"
  private let lock = NSRecursiveLock()
  /// nil until the item has been read.
  private var cache: [String: Data]?

  init(service: String = "com.irahuldutta.Kitbag.secrets") { self.service = service }

  private var base: [String: Any] {
    [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
  }

  public var isUnlocked: Bool { lock.withLock { cache != nil } }

  /// Whether a secret is stored. Reads only the item's labels, never a secret, so it never prompts.
  public func contains(_ key: Key) -> Bool {
    lock.withLock {
      if let cache { return cache[key.rawValue] != nil }
      let names = storedNames()
      if names?.contains(Self.migratedKey) == true { return names!.contains(key.rawValue) }
      return names?.contains(key.rawValue) == true || Self.exists(key.legacy.service, key.legacy.account)
    }
  }

  /// Reads every secret at once. With `interactive: false` it never shows a prompt and throws `Locked`
  /// if one would be needed.
  public func unlock(interactive: Bool) throws {
    try lock.withLock {
      guard cache == nil else { return }
      var dict = try read(interactive: interactive) ?? [:]
      if dict[Self.migratedKey] == nil {
        var moved: [Key] = []
        for key in Key.allCases where dict[key.rawValue] == nil && Self.exists(key.legacy.service, key.legacy.account) {
          if let data = try Self.readItem(key.legacy.service, key.legacy.account, interactive: interactive) {
            dict[key.rawValue] = data
            moved.append(key)
          }
        }
        dict[Self.migratedKey] = Data([1])
        try write(dict, interactive: interactive)
        // The old items are copies now; drop them if macOS lets us without asking.
        for key in moved { Self.silently { _ = Self.deleteItem(key.legacy.service, key.legacy.account) } }
      }
      cache = dict
    }
  }

  public func get(_ key: Key, interactive: Bool) throws -> Data? {
    try lock.withLock {
      try unlock(interactive: interactive)
      return cache?[key.rawValue]
    }
  }

  /// Stores (or with `nil` removes) a secret. Unlocks first, so secrets that couldn't be read are
  /// never overwritten.
  public func set(_ key: Key, _ value: Data?, interactive: Bool = true) throws {
    try lock.withLock {
      try unlock(interactive: interactive)
      var next = cache ?? [:]
      next[key.rawValue] = value
      try write(next, interactive: interactive)
      cache = next
    }
  }

  // MARK: The shared item

  private func read(interactive: Bool) throws -> [String: Data]? {
    guard let data = try Self.readItem(service, account, interactive: interactive) else { return nil }
    let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)
    guard let dict = plist as? [String: Data] else { throw Failure(status: errSecDecode) }
    return dict
  }

  private func write(_ dict: [String: Data], interactive: Bool) throws {
    let data = try PropertyListSerialization.data(fromPropertyList: dict, format: .binary, options: 0)
    // The names (not the values) go in a plain attribute so `contains` can answer without a prompt.
    let names = Data(dict.keys.sorted().joined(separator: ",").utf8)
    let attrs: [String: Any] = [kSecValueData as String: data, kSecAttrGeneric as String: names]
    let status = Self.run(interactive: interactive) { () -> OSStatus in
      var status = SecItemUpdate(base as CFDictionary, attrs as CFDictionary)
      if status == errSecItemNotFound {
        var add = base.merging(attrs) { $1 }
        add[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        add[kSecAttrLabel as String] = "Kitbag"
        status = SecItemAdd(add as CFDictionary, nil)
      }
      return status
    }
    try Self.check(status)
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
    let status = run(interactive: interactive) { SecItemCopyMatching(q as CFDictionary, &out) }
    if status == errSecItemNotFound { return nil }
    try check(status)
    guard let data = out as? Data else { throw Failure(status: errSecDecode) }
    return data
  }

  private static func deleteItem(_ service: String, _ account: String) -> OSStatus {
    SecItemDelete(
      [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
        as CFDictionary)
  }

  private static func check(_ status: OSStatus) throws {
    switch status {
    case errSecSuccess: return
    case errSecInteractionNotAllowed, errSecInteractionRequired, errSecAuthFailed, errSecUserCanceled: throw Locked()
    default: throw Failure(status: status)
    }
  }

  private static func run<T>(interactive: Bool, _ body: () -> T) -> T {
    interactive ? body() : silently(body)
  }

  /// Runs a Keychain call that must not show a password prompt. The login keychain ignores
  /// `LAContext.interactionNotAllowed`; only this switch keeps its "allow access" dialog from appearing.
  /// It is process-wide, which is fine because every Keychain call in Kitbag goes through `lock`.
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
