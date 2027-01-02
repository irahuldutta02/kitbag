import Foundation

/// What can go wrong reading or writing a backup file.
public enum BackupError: LocalizedError {
  case notABackup
  case newerVersion
  case needsPassword
  case wrongPassword
  case deviceKeyMissing
  case weakPassword
  case keychainLocked
  case failed(String)

  public var errorDescription: String? {
    switch self {
    case .notABackup: return String(localized: "That file isn't a Kitbag backup.")
    case .newerVersion: return String(localized: "This backup was made by a newer version of Kitbag. Update Kitbag and try again.")
    case .needsPassword: return String(localized: "This backup is protected with a password.")
    case .wrongPassword: return String(localized: "Wrong password, or the file is damaged.")
    case .deviceKeyMissing:
      return String(localized: "This backup was made without a password on another Mac (or before a reset), so it can only be opened on the Mac that made it.")
    case .keychainLocked: return String(localized: "Waiting for you to allow Keychain access.")
    case .weakPassword: return String(localized: "Use a password of at least 8 characters.")
    case .failed(let m): return m
    }
  }
}

/// The `.kbak` file, encrypted and compressed by Rust/core/src/sealed.rs: with a password (opens on
/// any Mac) or with a key kept on this Mac (opens only here).
public enum BackupFormat {
  public static func mode(of file: Data) -> BackupMode? { backupMode(file: file) }

  public static func seal(_ plain: Data, password: String?, interactive: Bool = true) throws -> Data {
    let key = password == nil ? try DeviceKey.get(create: true, interactive: interactive) : nil
    if password == nil, key == nil { throw BackupError.keychainLocked }
    return try mapped { try sealBackup(plain: plain, password: password, deviceKey: key) }
  }

  public static func open(_ file: Data, password: String?) throws -> Data {
    let isDevice = mode(of: file) == .device
    let key = isDevice ? try DeviceKey.get(create: false) : nil
    if isDevice, key == nil { throw BackupError.deviceKeyMissing }
    return try mapped(locked: isDevice ? .deviceKeyMissing : .wrongPassword) {
      try openBackup(file: file, password: password, deviceKey: key)
    }
  }

  private static func mapped(locked: BackupError = .wrongPassword, _ work: () throws -> Data) throws -> Data {
    do { return try work() } catch let e as SealError {
      switch e {
      case .NotRecognized: throw BackupError.notABackup
      case .Newer: throw BackupError.newerVersion
      case .NeedsPassword: throw BackupError.needsPassword
      case .WeakPassword: throw BackupError.weakPassword
      case .Locked: throw locked
      case .Failed(let message): throw BackupError.failed(message)
      }
    }
  }
}

/// The random key behind backups made without a password. It never leaves this Mac's encrypted secrets file.
enum DeviceKey {
  static func get(create: Bool, interactive: Bool = true) throws -> Data? {
    let keychain = KitbagKeychain.shared
    do {
      if let data = try keychain.get(.backupDeviceKey, interactive: interactive), data.count == 32 {
        return data
      }
      guard create else { return nil }
      // Reaching here means the key is missing (a denied or failed read throws above) or is
      // damaged and wrong-sized, so it is safe to replace.
      let key = try newKey()
      try keychain.set(.backupDeviceKey, key, interactive: interactive)
      return key
    } catch is KitbagKeychain.Locked {
      throw BackupError.keychainLocked
    } catch let e as KitbagKeychain.Failure {
      throw BackupError.failed(e.localizedDescription)
    }
  }
}
