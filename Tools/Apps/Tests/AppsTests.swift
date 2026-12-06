import Carbon.HIToolbox
import Foundation
import KitbagCore
import Testing

@testable import Apps

@MainActor @Suite struct AppsTests {
  private func withIsolatedDefaults(_ body: (UserDefaults) -> Void) {
    let suite = "kitbag.apps.tests.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defaults.removePersistentDomain(forName: suite)
    defer { defaults.removePersistentDomain(forName: suite) }
    body(defaults)
  }

  @Test func catalogHasUniqueIDs() {
    let ids = AppsModel.catalog.map(\.id)
    #expect(Set(ids).count == ids.count)
    #expect(ids == ["gdrive", "pdrive", "wispr", "openwhispr", "finetune"])
  }

  @Test func observesOnlyWhileActive() throws {
    let tool = AppsTool()
    try tool.start()
    #expect(tool.makeSettingsView() != nil)
    tool.stop()
    #expect(tool.makeSettingsView() == nil)
  }

  @Test func groupsAppsByCategory() {
    withIsolatedDefaults { defaults in
      let model = AppsModel(defaults: defaults)
      let groups = model.grouped(apps: AppsModel.catalog)
      #expect(groups.map(\.id) == ["dictation", "cloudStorage", "audio"])
      #expect(groups[0].apps.map(\.id) == ["wispr", "openwhispr"])
      #expect(groups[1].apps.map(\.id) == ["gdrive", "pdrive"])
      #expect(groups[2].apps.map(\.id) == ["finetune"])
    }
  }

  @Test func groupingOmitsEmptyCategories() {
    withIsolatedDefaults { defaults in
      let model = AppsModel(defaults: defaults)
      #expect(model.grouped(apps: []).isEmpty)
    }
  }

  @Test func defaultShortcutAndPersistenceAndClearing() {
    withIsolatedDefaults { defaults in
      let initial = AppsModel(defaults: defaults)
      #expect(initial.shortcut == AppsModel.defaultShortcut)
      #expect(initial.shortcut?.display == "⌃⌥A")

      let custom = KeyShortcut(
        keyCode: UInt32(kVK_ANSI_P), modifiers: UInt32(controlKey | shiftKey), label: "P")
      #expect(initial.setShortcut(custom))
      #expect(initial.shortcut == custom)
      #expect(AppsModel(defaults: defaults).shortcut == custom)

      #expect(initial.setShortcut(nil))
      #expect(initial.shortcut == nil)
      #expect(AppsModel(defaults: defaults).shortcut == nil)

      #expect(initial.setShortcut(AppsModel.defaultShortcut))
      #expect(AppsModel(defaults: defaults).shortcut == AppsModel.defaultShortcut)
    }
  }
}
