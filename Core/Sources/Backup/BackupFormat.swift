import CommonCrypto
import CryptoKit
import Foundation
import Security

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

/// The `.kbak` file: a small header followed by the whole backup, compressed and sealed with
/// AES-256-GCM. The header is authenticated too, so it can't be altered without being noticed.
///
///     "KBAK" | version (1) | mode (1) | [password mode: iterations (4, big endian) | salt (16)] | sealed box
///
/// Two modes, both encrypted:
/// - password: the key comes from the password with PBKDF2-HMAC-SHA256 (600,000 rounds, random salt).
///   Works on any Mac, and nobody can open it without the password, including us.
/// - this Mac: a random key kept in this Mac's encrypted secrets file. Needs no password, but the file opens only here.
public enum BackupFormat {
  public enum Mode: UInt8 { case device = 0, password = 1 }

  static let magic = Array("KBAK".utf8)
  static let version: UInt8 = 1
  static let iterations: UInt32 = 600_000
  static let saltLength = 16

  public static func mode(of file: Data) -> Mode? {
    let b = [UInt8](file.prefix(6))
    guard b.count == 6, Array(b[0..<4]) == magic else { return nil }
    return Mode(rawValue: b[5])
  }

  public static func seal(_ plain: Data, password: String?, interactive: Bool = true) throws -> Data {
    var header = magic + [version]
    let key: SymmetricKey
    if let password {
      guard password.count >= 8 else { throw BackupError.weakPassword }
      var salt = [UInt8](repeating: 0, count: saltLength)
      guard SecRandomCopyBytes(kSecRandomDefault, saltLength, &salt) == errSecSuccess else {
        throw BackupError.failed("No random numbers available.")
      }
      header += [Mode.password.rawValue]
      header += withUnsafeBytes(of: iterations.bigEndian) { Array($0) }
      header += salt
      key = try derive(password, salt: salt, iterations: iterations)
    } else {
      header += [Mode.device.rawValue]
      guard let k = try DeviceKey.get(create: true, interactive: interactive) else {
        throw BackupError.keychainLocked
      }
      key = k
    }
    let compressed = try (plain as NSData).compressed(using: .lzfse) as Data
    let box = try AES.GCM.seal(compressed, using: key, authenticating: Data(header))
    return Data(header) + box.combined!
  }

  public static func open(_ file: Data, password: String?) throws -> Data {
    let bytes = [UInt8](file)
    guard bytes.count > 6, Array(bytes[0..<4]) == magic, let mode = Mode(rawValue: bytes[5]) else {
      throw BackupError.notABackup
    }
    guard bytes[4] <= version else { throw BackupError.newerVersion }
    let headerLength = mode == .password ? 6 + 4 + saltLength : 6
    guard bytes.count > headerLength else { throw BackupError.notABackup }
    let header = Data(bytes[0..<headerLength])
    let key: SymmetricKey
    switch mode {
    case .password:
      guard let password else { throw BackupError.needsPassword }
      let rounds = bytes[6..<10].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
      guard (100_000...10_000_000).contains(rounds) else { throw BackupError.notABackup }
      key = try derive(password, salt: Array(bytes[10..<26]), iterations: rounds)
    case .device:
      guard let k = try DeviceKey.get(create: false) else { throw BackupError.deviceKeyMissing }
      key = k
    }
    do {
      let box = try AES.GCM.SealedBox(combined: Data(bytes[headerLength...]))
      let compressed = try AES.GCM.open(box, using: key, authenticating: header)
      return try (compressed as NSData).decompressed(using: .lzfse) as Data
    } catch {
      throw mode == .password ? BackupError.wrongPassword : BackupError.deviceKeyMissing
    }
  }

  private static func derive(_ password: String, salt: [UInt8], iterations: UInt32) throws -> SymmetricKey {
    var out = [UInt8](repeating: 0, count: 32)
    let pw = Array(password.utf8)
    let status = CCKeyDerivationPBKDF(
      CCPBKDFAlgorithm(kCCPBKDF2), pw.map { Int8(bitPattern: $0) }, pw.count, salt, salt.count,
      CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), iterations, &out, out.count)
    guard status == kCCSuccess else { throw BackupError.failed("Couldn't prepare the password.") }
    return SymmetricKey(data: out)
  }
}

/// The random key behind backups made without a password. It never leaves this Mac's encrypted secrets file.
enum DeviceKey {
  static func get(create: Bool, interactive: Bool = true) throws -> SymmetricKey? {
    let keychain = KitbagKeychain.shared
    do {
      if let data = try keychain.get(.backupDeviceKey, interactive: interactive), data.count == 32 {
        return SymmetricKey(data: data)
      }
      guard create else { return nil }
      // Reaching here means the key is missing (a denied or failed read throws above) or is
      // damaged and wrong-sized, so it is safe to replace.
      let key = SymmetricKey(size: .bits256)
      try keychain.set(.backupDeviceKey, key.withUnsafeBytes { Data($0) }, interactive: interactive)
      return key
    } catch is KitbagKeychain.Locked {
      throw BackupError.keychainLocked
    } catch let e as KitbagKeychain.Failure {
      throw BackupError.failed(e.localizedDescription)
    }
  }
}
