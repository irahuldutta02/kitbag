import KitbagCore
import SwiftUI

/// Two-factor codes (TOTP and Steam Guard) in the menu bar. Accounts are kept in the Keychain.
@MainActor
public final class AuthenticatorTool: KitbagTool {
  public static let descriptor = ToolDescriptor(
    id: "authenticator", name: "Authenticator", symbol: "lock.shield.fill", make: { AuthenticatorTool() })

  private var model: AuthenticatorModel?
  public init() {}

  public func start() throws {
    let m = AuthenticatorModel()
    m.start(readVault: false)
    model = m
  }

  public func stop() {
    EntryEditor.close()
    QRCodeWindow.close()
    AccountDeleter.close()
    model?.stop()
    model = nil
  }

  /// Accounts go into the app-wide backup. Left out while still locked (a backup that runs by itself
  /// must not trigger a Keychain password prompt); a backup you start yourself may unlock them.
  public var backupSections: [BackupSection] {
    guard let model else { return [] }
    return [
      BackupSection(
        id: "authenticator", title: "Authenticator accounts",
        export: { interactive in
          if model.locked && interactive { model.unlock(interactive: true) }
          return model.locked || model.entries.isEmpty ? nil : try model.exportBackup()
        },
        restore: { data in
          if model.locked { model.unlock(interactive: true) }
          guard !model.locked else { throw BackupError.keychainLocked }
          let r = model.restore(from: data)
          guard r.recognized else { throw BackupError.notABackup }
          if let failure = r.failure { throw BackupError.failed(failure) }
          return "added \(r.added), \(r.skipped) already here"
        })
    ]
  }

  public func makeMenuView() -> AnyView {
    guard let model else { return AnyView(EmptyView()) }
    return AnyView(AuthenticatorView(model: model))
  }

  public func makeSettingsView() -> AnyView? {
    guard let model else { return nil }
    return AnyView(AuthenticatorSettingsView(model: model))
  }
}
