import Foundation
import Testing
import os

@testable import KitbagCore

private let sampleRelease = """
  {
    "tag_name": "v1.2.0", "name": "Kitbag 1.2.0", "body": "- Faster\\n- Fixes",
    "html_url": "https://github.com/o/r/releases/tag/v1.2.0", "published_at": "2026-11-16T10:00:00Z",
    "assets": [
      {"name": "Kitbag-1.2.0.dmg", "browser_download_url": "https://github.com/o/r/releases/download/v1.2.0/Kitbag-1.2.0.dmg", "size": 5000000,
       "digest": "sha256:\(String(repeating: "ab", count: 32))"},
      {"name": "Kitbag-1.2.0.dmg.sha256", "browser_download_url": "https://github.com/o/r/releases/download/v1.2.0/Kitbag-1.2.0.dmg.sha256", "size": 90}
    ]
  }
  """

@MainActor @Suite struct UpdaterTests {
  let dir = FileManager.default.temporaryDirectory.appendingPathComponent("kitbag-upd-\(UUID().uuidString)")
  let suite = "kitbag.upd.tests.\(UUID().uuidString)"

  /// One whose GitHub gives this answer.
  private func updater(current: String = "1.0.0", status: UInt16 = 200, _ answer: String = sampleRelease) -> Updater {
    Updater(
      defaults: UserDefaults(suiteName: suite)!,
      latest: { _ in try backend { try readRelease(status: status, answer: Data(answer.utf8)) } }, workRoot: dir,
      requirement: .some(nil), currentVersion: current, repo: "o/r", appURL: URL(fileURLWithPath: "/Applications/Kitbag.app"))
  }

  // MARK: Checking (with a fake GitHub)

  @Test func findsANewerVersion() async {
    let u = updater()
    await u.check(userInitiated: true)
    guard case .available(let r) = u.state else { Issue.record("expected an update, got \(u.state)"); return }
    #expect(r.version == "1.2.0" && u.lastChecked != nil)
  }

  @Test func sameOrOlderMeansUpToDate() async {
    let same = updater(current: "1.2.0")
    await same.check(userInitiated: true)
    #expect(same.state == .upToDate)
    let newer = updater(current: "2.0.0")
    await newer.check(userInitiated: true)
    #expect(newer.state == .upToDate)
  }

  @Test func skippedVersionStaysQuietButManualCheckStillShowsIt() async {
    let u = updater()
    await u.check(userInitiated: false)
    u.skip()
    #expect(u.state == .upToDate && u.skippedVersion == "1.2.0")
    await u.check(userInitiated: false)
    #expect(u.state == .upToDate)  // background check: not shown again
    await u.check(userInitiated: true)
    if case .available = u.state {} else { Issue.record("a manual check should still offer it") }
  }

  @Test func problemsAreShownOnlyWhenYouAskedForTheCheck() async {
    let none = updater(status: 404)
    await none.check(userInitiated: false)
    #expect(none.state == .idle)
    await none.check(userInitiated: true)
    #expect(none.state == .failed("No release has been published yet."))
    struct Offline: Error {}
    let offline = Updater(
      defaults: UserDefaults(suiteName: suite)!, latest: { _ in throw Offline() }, workRoot: dir, requirement: .some(nil),
      currentVersion: "1.0.0", repo: "o/r")
    await offline.check(userInitiated: true)
    if case .failed = offline.state {} else { Issue.record("offline should fail a manual check") }
    let bad = Updater(defaults: UserDefaults(suiteName: suite)!, workRoot: dir, currentVersion: "1.0.0", repo: "a/../b")
    await bad.check(userInitiated: true)
    if case .failed = bad.state {} else { Issue.record("only owner/name may become part of an address") }
  }

  @Test func automaticChecksRunOncePerDayAtMost() async {
    let calls = OSAllocatedUnfairLock(initialState: 0)
    let u = Updater(
      defaults: UserDefaults(suiteName: suite)!,
      latest: { _ in
        calls.withLock { $0 += 1 }
        return try readRelease(status: 200, answer: Data(sampleRelease.utf8))
      }, workRoot: dir, requirement: .some(nil), currentVersion: "9.9.9", repo: "o/r")
    u.checkIfDue()
    try? await Task.sleep(nanoseconds: 300_000_000)
    #expect(calls.withLock { $0 } == 1)
    u.checkIfDue()
    try? await Task.sleep(nanoseconds: 300_000_000)
    #expect(calls.withLock { $0 } == 1)  // checked a moment ago
    u.automatic = false
    #expect(!u.automatic)
  }

  @Test func cannotInstallIntoAFolderItCannotWriteTo() {
    let locked = Updater(
      defaults: UserDefaults(suiteName: suite)!, workRoot: dir, requirement: .some(nil), currentVersion: "1.0.0",
      repo: "o/r", appURL: URL(fileURLWithPath: "/System/Applications/Kitbag.app"))
    #expect(locked.installBlocker != nil)
    let dev = Updater(
      defaults: UserDefaults(suiteName: suite)!, workRoot: dir, requirement: .some(nil), currentVersion: "1.0.0",
      repo: "o/r", appURL: URL(fileURLWithPath: "/x/.build/debug/Kitbag"))
    #expect(dev.installBlocker != nil)
  }

  // MARK: The checks a downloaded app must pass (real signed apps)

  private func makeApp(_ at: URL, id: String, version: String, sign: Bool = true) throws {
    let macos = at.appendingPathComponent("Contents/MacOS")
    try FileManager.default.createDirectory(at: macos, withIntermediateDirectories: true)
    let exe = macos.appendingPathComponent("Kitbag")
    try Data("#!/bin/sh\nexit 0\n".utf8).write(to: exe)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: exe.path)
    let plist: [String: Any] = [
      "CFBundleIdentifier": id, "CFBundleExecutable": "Kitbag", "CFBundleShortVersionString": version,
      "CFBundleVersion": "1", "CFBundlePackageType": "APPL",
    ]
    try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
      .write(to: at.appendingPathComponent("Contents/Info.plist"))
    if sign {
      let p = Process()
      p.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
      p.arguments = ["--force", "--sign", "-", at.path]
      p.standardError = FileHandle.nullDevice
      try p.run()
      p.waitUntilExit()
    }
  }

  @Test func downloadedAppMustBeSignedByTheSamePeople() throws {
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let good = dir.appendingPathComponent("good.app")
    try makeApp(good, id: "com.test.kitbag", version: "1.1.0")
    try checkUpdateApp(app: good.path, bundleId: "com.test.kitbag", current: "1.0.0")
    try CodeIdentity.verify(good, requirement: nil)
    #expect(throws: BackendFailure.self) {
      try CodeIdentity.verify(good, requirement: #"identifier "com.someone.else""#)
    }
    // An unsigned app, or one changed after signing: refused.
    let unsigned = dir.appendingPathComponent("unsigned.app")
    try makeApp(unsigned, id: "com.test.kitbag", version: "1.1.0", sign: false)
    #expect(throws: BackendFailure.self) { try CodeIdentity.verify(unsigned, requirement: nil) }
    try Data("#!/bin/sh\necho tampered\n".utf8).write(to: good.appendingPathComponent("Contents/MacOS/Kitbag"))
    #expect(throws: BackendFailure.self) { try CodeIdentity.verify(good, requirement: nil) }
  }

  @Test func identityPinningOnlyAppliesToCertificateSignedApps() {
    #expect(!CodeIdentity.isPinned(nil))
    #expect(!CodeIdentity.isPinned(#"cdhash H"abcdef0123""#))  // ad-hoc: nothing to compare
    #expect(CodeIdentity.isPinned(#"identifier "x" and certificate leaf = H"abcdef""#))
    #expect(CodeIdentity.isPinned(#"identifier "x" and anchor apple generic and certificate leaf[subject.OU] = "TEAM""#))
  }
}
