import KitbagCore
import SwiftUI

/// First thing a new user sees, and always available from the sidebar: a short welcome and every
/// permission Kitbag can use, with its status, in one place.
struct WelcomePage: View {
  @ObservedObject var nav: SettingsNav
  @ObservedObject private var center = PermissionCenter.shared

  var body: some View {
    hero
    permissions
    BackupSettingsSections()
  }

  // MARK: Hero

  private var hero: some View {
    Section {
      HStack(spacing: 16) {
        Image(nsImage: NSWorkspace.shared.icon(forFile: Bundle.main.bundleURL.path))
          .resizable()
          .frame(width: 56, height: 56)
        VStack(alignment: .leading, spacing: 3) {
          Text("Welcome to Kitbag").font(.title2.weight(.semibold))
          Text("A small bag of tools that lives in your menu bar.")
            .font(.callout)
            .foregroundStyle(.secondary)
        }
        Spacer()
      }
      .padding(.vertical, 4)
    }
  }

  // MARK: Permissions

  private var permissions: some View {
    Section {
      ForEach(Permission.allCases) { row($0) }
    } header: {
      HStack {
        Text("Permissions")
        Spacer()
        Text("\(center.grantedCount) of \(Permission.allCases.count) allowed")
          .foregroundStyle(center.allGranted ? KitbagUI.success : .secondary)
          .textCase(nil)
        if !center.allGranted {
          Button("Allow all") { Task { await center.requestAll() } }
            .controlSize(.small)
            .textCase(nil)
        }
      }
    } footer: {
      Text(
        "All optional. Each one is used only by the apps named above, and you can change them any time in System Settings ▸ Privacy & Security. Nothing is recorded or sent anywhere."
      )
    }
    .onAppear { center.startWatching() }
    .onDisappear { center.stopWatching() }
  }

  private func row(_ p: Permission) -> some View {
    let state = center.state(p)
    return HStack(spacing: 12) {
      Look.tile(Image(systemName: p.symbol).font(.system(size: 13, weight: .medium)), tint(p), size: 30)
      VStack(alignment: .leading, spacing: 2) {
        Text(p.title).font(.callout.weight(.medium))
        Text(p.purpose)
          .font(.caption)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
      }
      Spacer(minLength: 12)
      switch state {
      case .granted:
        Label("Allowed", systemImage: "checkmark.circle.fill")
          .font(.caption.weight(.semibold))
          .foregroundStyle(KitbagUI.success)
      case .notDetermined:
        Button("Allow") { Task { await center.request(p) } }.controlSize(.small)
      case .denied:
        Button("Open Settings") { center.openSettings(p) }.controlSize(.small)
      }
    }
    .padding(.vertical, 3)
  }

  private func tint(_ p: Permission) -> Color {
    switch p {
    case .accessibility: return .blue
    case .inputMonitoring: return .gray
    case .microphone: return .red
    case .speechRecognition: return .pink
    case .camera: return .green
    case .screenRecording: return .purple
    }
  }
}
