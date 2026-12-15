import Foundation
import Testing

@testable import KitbagCore

private final class FakeLegacy: LegacySecrets, @unchecked Sendable {
  var secrets: [String: Data]?
  var locked = false
  var removed = false
  init(_ secrets: [String: Data]? = nil) { self.secrets = secrets }
  func contains(_ key: KitbagKeychain.Key) -> Bool { secrets?[key.rawValue] != nil }
  func load(interactive: Bool) throws -> [String: Data]? {
    if locked && !interactive { throw KitbagKeychain.Locked() }
    return secrets
  }
  func removeAll() { removed = true; secrets = nil }
}

@Suite struct SecretStoreTests {
  private func makeURL() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent("secrets.kbs")
  }
  private func store(_ url: URL, id: String = "MAC-1", legacy: LegacySecrets = FakeLegacy()) -> KitbagKeychain {
    KitbagKeychain(fileURL: url, machineID: { id }, legacy: legacy)
  }

  @Test func storesAndSurvivesARestart() throws {
    let url = makeURL()
    try store(url).set(.backupPassword, Data("hunter22".utf8))
    let again = store(url)
    #expect(again.contains(.backupPassword))
    #expect(try again.get(.backupPassword, interactive: false) == Data("hunter22".utf8))
    #expect(try again.get(.backupDeviceKey, interactive: false) == nil)
  }

  @Test func fileHoldsNothingReadable() throws {
    let url = makeURL()
    try store(url).set(.authenticatorVault, Data("JBSWY3DPEHPK3PXP".utf8))
    let raw = try Data(contentsOf: url)
    #expect(raw.range(of: Data("JBSWY3DPEHPK3PXP".utf8)) == nil)
  }

  @Test func anotherMacCannotOpenItAndNeverOverwritesIt() throws {
    let url = makeURL()
    try store(url, id: "MAC-1").set(.backupPassword, Data("a".utf8))
    let other = store(url, id: "MAC-2")
    #expect(throws: KitbagKeychain.Failure.self) { try other.get(.backupPassword, interactive: true) }
    #expect(throws: KitbagKeychain.Failure.self) { try other.set(.backupPassword, Data("b".utf8)) }
    #expect(try store(url, id: "MAC-1").get(.backupPassword, interactive: true) == Data("a".utf8))
  }

  @Test func tamperedFileIsRefused() throws {
    let url = makeURL()
    try store(url).set(.backupPassword, Data("a".utf8))
    var raw = try Data(contentsOf: url)
    raw[raw.count - 2] ^= 0xFF
    try raw.write(to: url)
    #expect(throws: KitbagKeychain.Failure.self) { try store(url).get(.backupPassword, interactive: true) }
  }

  @Test func movesOldKeychainSecretsIntoTheFileOnce() throws {
    let url = makeURL()
    let legacy = FakeLegacy(["authenticatorVault": Data("vault".utf8), "backupDeviceKey": Data(repeating: 7, count: 32)])
    let first = store(url, legacy: legacy)
    #expect(first.contains(.authenticatorVault))  // answered from the old item, no prompt
    #expect(try first.get(.authenticatorVault, interactive: true) == Data("vault".utf8))
    #expect(legacy.removed)

    // A fresh start reads the file; the Keychain is no longer asked.
    legacy.locked = true
    let second = store(url, legacy: legacy)
    #expect(try second.get(.backupDeviceKey, interactive: false) == Data(repeating: 7, count: 32))
    #expect(try second.get(.authenticatorVault, interactive: false) == Data("vault".utf8))
  }

  @Test func quietReadsDoNotTouchLockedKeychainItems() throws {
    let url = makeURL()
    let legacy = FakeLegacy(["authenticatorVault": Data("vault".utf8)])
    legacy.locked = true
    let s = store(url, legacy: legacy)
    #expect(throws: KitbagKeychain.Locked.self) { try s.get(.authenticatorVault, interactive: false) }
    #expect(!FileManager.default.fileExists(atPath: url.path))
    #expect(!legacy.removed)
    // Once the user allows it, the move happens.
    #expect(try s.get(.authenticatorVault, interactive: true) == Data("vault".utf8))
    #expect(FileManager.default.fileExists(atPath: url.path))
  }

  @Test func brandNewInstallNeedsNoKeychain() throws {
    let s = store(makeURL())
    #expect(!s.contains(.backupPassword))
    #expect(try s.get(.backupPassword, interactive: false) == nil)
  }

  @Test func removingASecretSticks() throws {
    let url = makeURL()
    let s = store(url)
    try s.set(.backupPassword, Data("a".utf8))
    try s.set(.backupPassword, nil)
    #expect(!store(url).contains(.backupPassword))
  }
}
