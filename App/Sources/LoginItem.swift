import ServiceManagement
import KitbagCore
import SwiftUI

/// Reads the real status from the system each time; no stored flag.
@MainActor
final class LoginItem: ObservableObject {
  @Published private(set) var status = SMAppService.mainApp.status
  @Published var error: String?

  func refresh() { status = SMAppService.mainApp.status }

  var isOn: Bool { status == .enabled || status == .requiresApproval }

  func set(_ on: Bool) {
    error = nil
    do {
      if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
    } catch {
      self.error = error.localizedDescription
    }
    refresh()
  }
}

struct LoginItemSection: View {
  @StateObject private var login = LoginItem()
  @ObservedObject private var dock = DockPreference.shared

  var body: some View {
    Section("General") {
      Toggle(
        "Start at login",
        isOn: Binding(get: { login.isOn }, set: { login.set($0) }))
      if login.status == .requiresApproval {
        HStack {
          Text("Approval needed in System Settings.").font(.caption).foregroundStyle(.secondary)
          Button("Open Login Items") { SMAppService.openSystemSettingsLoginItems() }
        }
      }
      if login.status == .notFound {
        Text("Login item unavailable for this build location. Move Kitbag to Applications.")
          .font(.caption).foregroundStyle(.secondary)
      }
      if let e = login.error { Text(e).font(.caption).foregroundStyle(KitbagUI.danger) }
      Toggle("Show Kitbag in the Dock", isOn: $dock.on)
      Text("Handy when the menu bar is crowded and Kitbag's icon is hidden behind the notch.")
        .font(.caption).foregroundStyle(.secondary)
    }
    .onAppear { login.refresh() }
  }
}

/// Whether Kitbag keeps its Dock icon while no window is open. Off by default (menu bar only).
@MainActor
final class DockPreference: ObservableObject {
  static let shared = DockPreference()
  private static let key = "kitbag.showInDock"

  @Published var on: Bool {
    didSet {
      UserDefaults.standard.set(on, forKey: Self.key)
      apply(windowOpen: true)
    }
  }

  private init() { on = UserDefaults.standard.bool(forKey: Self.key) }

  /// The Dock icon shows while the Kitbag window is open, and afterwards only if switched on.
  func apply(windowOpen: Bool) {
    NSApp.setActivationPolicy(windowOpen || on ? .regular : .accessory)
  }
}
