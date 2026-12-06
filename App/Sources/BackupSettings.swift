import KitbagCore
import SwiftUI

/// Backup and restore for the whole app: shown on the General page and on the Welcome page.
struct BackupSettingsSections: View {
  @ObservedObject private var backup = BackupCenter.shared

  var body: some View {
    Section {
      LabeledContent("Last backup") {
        if let d = backup.lastBackup {
          Text(d, format: .dateTime.day().month().year().hour().minute())
        } else {
          Text("Never").foregroundStyle(.orange)
        }
      }
      if let m = backup.lastMessage {
        Text(m).font(.caption).foregroundStyle(backup.lastFailed ? KitbagUI.danger : .secondary)
      }
      HStack {
        Button { backup.backUpNow() } label: { Label("Back Up Now", systemImage: "externaldrive.badge.timemachine") }
          .disabled(backup.busy || backup.nothingSelected)
        Button("Back Up To…") { backup.backUpAs() }.disabled(backup.busy || backup.nothingSelected)
        Button { backup.restoreFromFile() } label: { Label("Restore…", systemImage: "square.and.arrow.down") }
      }
      VStack(alignment: .leading, spacing: 6) {
        HStack {
          Text("What to back up")
          Spacer()
          Button(backup.excluded.isEmpty ? "Select None" : "Select All") {
            backup.setAllIncluded(backup.excluded.isEmpty ? false : true)
          }
          .controlSize(.small)
        }
        ForEach(backup.items) { item in
          Toggle(item.title, isOn: Binding(
            get: { backup.isIncluded(item.id) }, set: { backup.setIncluded(item.id, $0) }))
        }
        .toggleStyle(.checkbox)
        .padding(.leading, 4)
      }
      Toggle("Back up automatically every day", isOn: $backup.autoEnabled)
      LabeledContent("Backup folder") {
        HStack(spacing: 6) {
          Text(backup.folderDisplay).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
          Button("Choose…") { backup.chooseFolder() }.controlSize(.small)
          Button { backup.showFolder() } label: { Image(systemName: "folder") }
            .controlSize(.small).help("Show in Finder")
        }
      }
      if backup.autoEnabled {
        Picker("Keep", selection: $backup.keepCount) {
          ForEach(BackupCenter.keepChoices, id: \.self) { Text("Last \($0) backups").tag($0) }
        }
      }
      LabeledContent("Protection") {
        Text(backup.protectionText).font(.callout).foregroundStyle(.secondary)
          .multilineTextAlignment(.trailing)
      }
      HStack {
        Button(backup.hasPassword ? "Change Password…" : "Set Password…") { backup.promptSetPassword() }
        if backup.hasPassword {
          Button("Remove Password", role: .destructive) { try? backup.setPassword(nil) }
        }
      }
    } header: {
      Text("Backup and Restore")
    } footer: {
      Text("Saves Kitbag's settings, and your Authenticator accounts in one .kbak file, in Documents ▸ Kitbag Backups unless you choose another folder. Restoring brings your settings back and adds accounts you don't have yet. Every backup is encrypted, so the file is useless to anyone who finds it. With a password it can be restored on any Mac, and nobody, including us, can recover it if you forget it. Without one, it opens only on this Mac. Automatic backups use the password saved in your Keychain.")
    }
  }
}
