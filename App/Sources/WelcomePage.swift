import KitbagCore
import SwiftUI

/// First thing a new user sees, and always available from the sidebar: a short welcome and every
/// permission Kitbag can use, with its status, in one place.
struct WelcomePage: View {
  @ObservedObject var nav: SettingsNav
  @ObservedObject private var center = PermissionCenter.shared
  @ObservedObject private var menu = MenuShortcut.shared

  var body: some View {
    hero
    gettingStarted
    permissions
    Section {
      HStack {
        VStack(alignment: .leading, spacing: 2) {
          Text("Back up your settings").font(.callout.weight(.medium))
          Text("Protect your tools' settings and data, and move them to another Mac.")
            .font(.caption).foregroundStyle(.secondary)
        }
        Spacer()
        Button("Set Up Backups…") { nav.page = "general" }.controlSize(.small)
      }
    }
  }

  // MARK: Getting started

  private var gettingStarted: some View {
    Section {
      step("1.circle.fill", "Pick your tools", "Switch on the ones you want in the sidebar.")
      step(
        "2.circle.fill", "Find the menu bar icon",
        "Click the Kitbag icon at the top of your screen. On a crowded menu bar, use the shortcut below.")
      step(
        "3.circle.fill", "Try the shortcut",
        menu.shortcut.map { String(localized: "Press \($0.display) from anywhere to open Kitbag.") }
          ?? String(localized: "The open-menu shortcut is off. Turn it on under General."))
    } header: {
      Text("Getting started")
    }
  }

  private func step(_ symbol: String, _ title: LocalizedStringKey, _ detail: String) -> some View {
    HStack(spacing: 12) {
      Image(systemName: symbol).font(.title3).foregroundStyle(Color.accentColor)
      VStack(alignment: .leading, spacing: 2) {
        Text(title).font(.callout.weight(.medium))
        Text(detail).font(.caption).foregroundStyle(.secondary)
      }
    }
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
