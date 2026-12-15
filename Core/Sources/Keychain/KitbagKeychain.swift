import CryptoKit
import Foundation
import IOKit

/// All of Kitbag's secrets (Authenticator accounts, the backup key, the backup password) in ONE
/// encrypted file in Application Support, read once and then kept in memory while Kitbag runs.
///
/// The file is sealed with AES-256-GCM under a key derived from this Mac's hardware ID, so reading
/// it never shows a password prompt, however often Kitbag is updated. It can't be opened on another
/// Mac (use a password backup to move). The name is historical: secrets used to live in the Keychain,
/// which asks for the Mac password after every update; they are moved out of it on first unlock.
public final class KitbagKeychain: @unchecked Sendable {
  public static let shared = KitbagKeychain()

  public enum Key: String, CaseIterable, Sendable {
    case authenticatorVault, backupDeviceKey, backupPassword

    /// Where the secret lived before the shared Keychain item, in an item of its own.
    var legacy: (service: String, account: String) {
      switch self {
      case .authenticatorVault: return ("com.irahuldutta.Kitbag.authenticator", "vault")
      case .backupDeviceKey: return ("Kitbag Backup Key", "device")
      case .backupPassword: return ("Kitbag Backup Password", "backup")
      }
    }
  }

  /// An old Keychain item needs the user's password first, and this read wasn't allowed to ask
  /// (or the user said no). Only the one-time move out of the Keychain can throw it.
  public struct Locked: Error {}

  public struct Failure: LocalizedError {
    public let status: OSStatus
    let message: String?
    init(status: OSStatus, message: String? = nil) {
      self.status = status
      self.message = message
    }
    public var errorDescription: String? {
      message ?? "Keychain: " + (SecCopyErrorMessageString(status, nil) as String? ?? "error \(status)")
    }
  }

  private static let magic = Array("KSEC".utf8)
  private static let version: UInt8 = 1

  private let fileURL: URL
  private let machineID: @Sendable () -> String?
  private let legacy: LegacySecrets
  private let lock = NSRecursiveLock()
  /// nil until the secrets have been read.
  private var cache: [String: Data]?

  init(
    fileURL: URL = KitbagKeychain.defaultFile,
    machineID: @escaping @Sendable () -> String? = { KitbagKeychain.hardwareID() },
    legacy: LegacySecrets = KeychainLegacy()
  ) {
    self.fileURL = fileURL
    self.machineID = machineID
    self.legacy = legacy
  }

  static var defaultFile: URL {
    FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
      .appendingPathComponent("Kitbag", isDirectory: true).appendingPathComponent("secrets.kbs")
  }

  public var isUnlocked: Bool { lock.withLock { cache != nil } }

  /// Whether a secret is stored. Never prompts.
  public func contains(_ key: Key) -> Bool {
    lock.withLock {
      if let cache { return cache[key.rawValue] != nil }
      if let dict = try? readFile() { return dict[key.rawValue] != nil }
      if FileManager.default.fileExists(atPath: fileURL.path) { return false }
      return legacy.contains(key)
    }
  }

  /// Reads every secret at once. If they still live in the old Keychain items, moves them into the
  /// file first (the only time macOS can ask for the Mac password). With `interactive: false` it never
  /// shows a prompt and throws `Locked` if one would be needed.
  public func unlock(interactive: Bool) throws {
    try lock.withLock {
      guard cache == nil else { return }
      if let dict = try readFile() {
        cache = dict
        return
      }
      guard let old = try legacy.load(interactive: interactive) else {
        cache = [:]
        return
      }
      // Keep the old items until the file is written and reads back identically.
      try writeFile(old)
      guard try readFile() == old else { throw Failure(status: errSecDecode, message: "Couldn't save Kitbag's secrets.") }
      cache = old
      legacy.removeAll()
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
      try writeFile(next)
      cache = next
    }
  }

  // MARK: The file

  private func fileKey() throws -> SymmetricKey {
    guard let id = machineID(), !id.isEmpty else {
      throw Failure(status: errSecDecode, message: "This Mac's identity couldn't be read.")
    }
    return HKDF<SHA256>.deriveKey(
      inputKeyMaterial: SymmetricKey(data: Data(id.utf8)),
      salt: Data("com.irahuldutta.Kitbag.secrets.v1".utf8), info: Data("file".utf8), outputByteCount: 32)
  }

  /// nil only when there is no file; a file that can't be opened throws, so it is never mistaken for "empty".
  private func readFile() throws -> [String: Data]? {
    guard let file = try? Data(contentsOf: fileURL) else { return nil }
    let bytes = [UInt8](file)
    guard bytes.count > 5, Array(bytes[0..<4]) == Self.magic else {
      throw Failure(status: errSecDecode, message: "Kitbag's saved secrets are damaged.")
    }
    guard bytes[4] <= Self.version else {
      throw Failure(status: errSecDecode, message: "Kitbag's saved secrets were made by a newer version. Update Kitbag.")
    }
    do {
      let box = try AES.GCM.SealedBox(combined: Data(bytes[5...]))
      let plain = try AES.GCM.open(box, using: try fileKey(), authenticating: Data(bytes[0..<5]))
      guard let dict = try PropertyListSerialization.propertyList(from: plain, options: [], format: nil) as? [String: Data] else {
        throw Failure(status: errSecDecode)
      }
      return dict
    } catch let e as Failure {
      throw e
    } catch {
      throw Failure(
        status: errSecDecode,
        message: "Kitbag's saved secrets can't be opened on this Mac. Restore from a password backup.")
    }
  }

  private func writeFile(_ dict: [String: Data]) throws {
    do {
      let header = Data(Self.magic + [Self.version])
      let plain = try PropertyListSerialization.data(fromPropertyList: dict, format: .binary, options: 0)
      let box = try AES.GCM.seal(plain, using: try fileKey(), authenticating: header)
      let fm = FileManager.default
      try fm.createDirectory(
        at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700])
      try (header + box.combined!).write(to: fileURL, options: .atomic)
      try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
      // Tied to this Mac's hardware, so a copy in Time Machine or a sync folder is no use anywhere else.
      var url = fileURL
      var values = URLResourceValues()
      values.isExcludedFromBackup = true
      try? url.setResourceValues(values)
    } catch let e as Failure {
      throw e
    } catch {
      throw Failure(status: errSecIO, message: "Couldn't save Kitbag's secrets: \(error.localizedDescription)")
    }
  }

  /// The Mac's hardware UUID: the same across updates and macOS reinstalls, different on every Mac.
  static func hardwareID() -> String? {
    let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPlatformExpertDevice"))
    guard service != 0 else { return nil }
    defer { IOObjectRelease(service) }
    return IORegistryEntryCreateCFProperty(service, "IOPlatformUUID" as CFString, kCFAllocatorDefault, 0)?
      .takeRetainedValue() as? String
  }
}
