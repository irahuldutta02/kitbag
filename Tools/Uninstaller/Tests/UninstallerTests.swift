import Foundation
import KitbagCore
import Testing

@testable import Uninstaller

@MainActor @Suite struct UninstallerTests {
  private func file(_ path: String, _ size: UInt64?) -> AppFile {
    AppFile(path: path, kind: .data, size: size, needsPassword: false)
  }

  @Test func totalSaysWhenSomethingWasNotMeasured() {
    #expect(UninstallerModel.total([file("/a", 2_000_000)]) == UninstallerModel.bytes(2_000_000))
    #expect(UninstallerModel.total([file("/a", 2_000_000), file("/b", nil)]).hasSuffix("+"))
  }

  @Test func findsAnAppsFilesAndPicksThemAll() async throws {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent("kitbag-uninstall-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: home) }
    let id = "test.kitbag.\(UUID().uuidString)"
    let app = home.appendingPathComponent("Fake.app")
    let support = home.appendingPathComponent("Library/Application Support/\(id)")
    for folder in [app.appendingPathComponent("Contents"), support] {
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    let info = try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": id], format: .xml, options: 0)
    try info.write(to: app.appendingPathComponent("Contents/Info.plist"))

    let model = UninstallerModel(home: home.path, load: false)
    model.open(path: app.path)
    for _ in 0..<200 where model.files == nil { try await Task.sleep(nanoseconds: 20_000_000) }
    #expect(model.files?.map(\.path) == [app.path, support.path])
    #expect(model.picked.count == 2)
    model.back()
    model.open(path: "/etc/hosts")
    #expect(model.selected == nil && model.notice != nil)
  }
}
