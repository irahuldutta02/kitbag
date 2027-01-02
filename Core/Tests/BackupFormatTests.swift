import Foundation
import Testing

@testable import KitbagCore

@Suite struct BackupFormatTests {
  private let secret = Data("otpauth://totp/x?secret=JBSWY3DPEHPK3PXP".utf8)

  @Test func passwordRoundTripHidesTheContent() throws {
    let sealed = try BackupFormat.seal(secret, password: "correct horse")
    #expect(BackupFormat.mode(of: sealed) == .password)
    #expect(sealed.range(of: Data("otpauth".utf8)) == nil)  // nothing readable in the file
    #expect(try BackupFormat.open(sealed, password: "correct horse") == secret)
  }

  @Test func wrongOrMissingPasswordIsRefused() throws {
    let sealed = try BackupFormat.seal(secret, password: "correct horse")
    #expect(throws: BackupError.self) { try BackupFormat.open(sealed, password: "wrong horse") }
    #expect(throws: BackupError.self) { try BackupFormat.open(sealed, password: nil) }
  }

  @Test func tamperedFilesAreRefused() throws {
    var sealed = try BackupFormat.seal(secret, password: "correct horse")
    sealed[sealed.count - 3] ^= 0xFF
    #expect(throws: BackupError.self) { try BackupFormat.open(sealed, password: "correct horse") }
    #expect(throws: BackupError.self) { try BackupFormat.open(Data("hello world".utf8), password: nil) }
  }

  @Test func shortPasswordsAreRefused() {
    #expect(throws: BackupError.self) { try BackupFormat.seal(secret, password: "short") }
  }

  @MainActor @Test func snapshotLeavesOutBackupSettingsAndSystemKeys() {
    #expect(BackupCenter.isBackedUp("kitbag.enabled.dictation"))
    #expect(BackupCenter.isBackedUp("dictation.model"))
    #expect(!BackupCenter.isBackedUp("kitbag.backup.folder"))
    #expect(!BackupCenter.isBackedUp("NSWindow Frame x"))
    #expect(!BackupCenter.isBackedUp("kitbag.welcomeShown"))
  }
}
