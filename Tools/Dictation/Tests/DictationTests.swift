import Carbon.HIToolbox
import XCTest

@testable import Dictation

final class DictationTests: XCTestCase {
  func testShortcutDisplay() {
    XCTAssertEqual(Shortcut.default.display, "⌃⌥Space")
    XCTAssertEqual(Shortcut.fn.display, "🌐 fn")
    let s = Shortcut(keyCode: 2, modifiers: UInt32(cmdKey | shiftKey), label: "D")
    XCTAssertEqual(s.display, "⇧⌘D")
  }

  func testCleanStripsQuotesAndWhitespace() {
    XCTAssertEqual(ClaudeCLI.clean("  \"Hello there.\"\n"), "Hello there.")
    XCTAssertEqual(ClaudeCLI.clean("It's fine."), "It's fine.")
    XCTAssertEqual(ClaudeCLI.clean("\n"), "")
  }

  func testWhisperLanguageDetectionHelpers() {
    XCTAssertEqual(WhisperCapture.parseDetected("x\nwhisper_full_with_state: auto-detected language: xx (p = 0.93)\n"), "xx")
    XCTAssertNil(WhisperCapture.parseDetected("nothing here"))
    XCTAssertEqual(WhisperCapture.resolve("xx", allowed: ["aa"]), "aa")
    XCTAssertEqual(WhisperCapture.resolve("bb", allowed: ["aa", "bb"]), "bb")
    XCTAssertEqual(WhisperCapture.resolve("cc", allowed: ["aa", "bb"]), "cc")
    XCTAssertEqual(WhisperCapture.resolve("cc", allowed: []), "cc")
  }

  func testWhisperTidyDropsMarkers() {
    XCTAssertEqual(WhisperCapture.tidy(" [BLANK_AUDIO]\n"), "")
    XCTAssertEqual(WhisperCapture.tidy("Hello there.\n [MUSIC] How are you?"), "Hello there. How are you?")
  }

  func testAppleNewModelJoinsPhrases() {
    guard #available(macOS 26, *) else { return }
    XCTAssertEqual(AnalyzerCapture.join(["Hello there. ", "", " How are you?"]), "Hello there. How are you?")
  }

  func testAppleModelRejectsRepliesAndTranslations() {
    let said = "um what is the capital of france"
    XCTAssertTrue(AppleModel.isFaithful("What is the capital of France?", to: said))
    XCTAssertFalse(AppleModel.isFaithful("Paris", to: said))
    XCTAssertFalse(AppleModel.isFaithful("Good morning.", to: "translate good morning into hindi"))
    XCTAssertFalse(AppleModel.isFaithful("", to: said))
    XCTAssertFalse(
      AppleModel.isFaithful("Tomorrow, remind me of the meeting.", to: "कल मुझे मीटिंग की याद दिलाना"))
  }

  @MainActor func testDefaultsAndModelChoices() {
    let d = UserDefaults(suiteName: "kitbag.dictation.test")!
    d.removePersistentDomain(forName: "kitbag.dictation.test")
    let s = DictationSettings(defaults: d)
    XCTAssertEqual(s.model, "claude-haiku-5-5")
    XCTAssertEqual(s.provider, "claude")
    XCTAssertEqual(s.engine, "apple")
    s.shortcut = Shortcut(keyCode: 2, modifiers: UInt32(cmdKey), label: "D")
    XCTAssertEqual(DictationSettings(defaults: d).shortcut.label, "D")
  }

  // MARK: Editable prompt and new providers

  @MainActor private func freshSettings(_ name: String) -> (DictationSettings, UserDefaults) {
    let d = UserDefaults(suiteName: name)!
    d.removePersistentDomain(forName: name)
    return (DictationSettings(defaults: d), d)
  }

  @MainActor func testCleanupPromptPersistsFallsBackAndResets() {
    let (s, d) = freshSettings("kitbag.dictation.prompt.test")
    XCTAssertFalse(s.isCustomPrompt)
    XCTAssertEqual(s.effectivePrompt, ClaudeCLI.instructions.trimmingCharacters(in: .whitespacesAndNewlines))
    s.cleanupPrompt = "  Fix typos only.  "
    XCTAssertTrue(s.isCustomPrompt)
    XCTAssertEqual(s.effectivePrompt, "Fix typos only.")
    XCTAssertEqual(DictationSettings(defaults: d).cleanupPrompt, "  Fix typos only.  ")
    s.cleanupPrompt = "   \n "
    XCTAssertEqual(s.effectivePrompt, ClaudeCLI.instructions)
    s.cleanupPrompt = "custom"
    s.resetPrompt()
    XCTAssertFalse(s.isCustomPrompt)
  }

  @MainActor func testSavedCleanupChoicesMigrate() {
    XCTAssertEqual(DictationSettings.migrated(provider: "gemma", appleSupported: true), "local")
    XCTAssertEqual(DictationSettings.migrated(provider: "claude", appleSupported: true), "claude")
    XCTAssertEqual(DictationSettings.migrated(provider: "apple", appleSupported: true), "apple")
    XCTAssertEqual(DictationSettings.migrated(provider: "apple", appleSupported: false), "off")
    XCTAssertEqual(DictationSettings.migrated(provider: "codex", appleSupported: true), "off")
    XCTAssertEqual(DictationSettings.migrated(provider: "antigravity", appleSupported: true), "off")
    let (_, d) = freshSettings("kitbag.dictation.migrate.test")
    d.set("gemma", forKey: "dictation.provider")
    d.set("qwen3.5:4b", forKey: "dictation.gemmaModel")
    let s = DictationSettings(defaults: d)
    XCTAssertEqual(s.provider, "local")
    XCTAssertEqual(s.localModel, "qwen3.5:4b")
  }

  @MainActor func testSpeechTabRemembersTheAppleRecognizer() {
    let (s, d) = freshSettings("kitbag.dictation.speech.test")
    XCTAssertEqual(s.speechTab, "apple")
    let apple = AppleSpeechAssets.isSupported ? "analyzer" : "apple"
    s.engine = apple
    s.speechTab = "whisper"
    XCTAssertEqual(s.engine, "whisper")
    let again = DictationSettings(defaults: d)
    XCTAssertEqual(again.speechTab, "whisper")
    again.speechTab = "apple"
    XCTAssertEqual(again.engine, apple)
  }

  func testClaudeStatusParsers() {
    XCTAssertEqual(ClaudeCLI.parseVersion("2.1.330 (Claude Code)"), "v2.1.330")
    XCTAssertNil(ClaudeCLI.parseVersion("no digits"))

    let claude = ClaudeCLI.parseAuthStatus(
      #"{"loggedIn":true,"authMethod":"claude.ai","subscriptionType":"pro","planTier":"pro"}"#)
    XCTAssertTrue(claude.signedIn)
    XCTAssertEqual(claude.summary, "Signed in · Claude Pro subscription")
    XCTAssertFalse(ClaudeCLI.parseAuthStatus(#"{"loggedIn":false}"#).signedIn)
    XCTAssertEqual(ClaudeCLI.parseAuthStatus("garbage").summary, "Not signed in")
  }

  func testStallDetectorCountsOnlyQuietReadings() {
    var detector = StallDetector(limit: 2)
    XCTAssertFalse(detector.isStalled(0))
    XCTAssertFalse(detector.isStalled(0.4))  // progress starts the count again
    XCTAssertFalse(detector.isStalled(0.4))
    XCTAssertTrue(detector.isStalled(0.4))
    var installing = StallDetector(limit: 1)
    XCTAssertFalse(installing.isStalled(1))
    XCTAssertFalse(installing.isStalled(1))  // fully downloaded, still installing
  }

  /// A download that macOS holds back must end with a message and be retryable.
  @MainActor func testStuckModelDownloadFailsAndCanBeRetried() async throws {
    var installs = 0
    var arrives = false
    var installed = false
    let assets = AppleSpeechAssets(
      check: { _ in installed ? .ready : .missing },
      install: { _, _ in
        installs += 1
        if !arrives { try await Task.sleep(for: .seconds(60)) }
        installed = true
      },
      tick: .milliseconds(5), stallAfter: .milliseconds(50))
    await assets.refresh(language: "bn_IN")
    assets.download()
    XCTAssertEqual(assets.state, .downloading)
    try await wait { assets.state == .missing }
    XCTAssertNotNil(assets.error)

    arrives = true
    assets.download()
    XCTAssertNil(assets.error)
    try await wait { assets.state == .ready }
    XCTAssertEqual(installs, 2)
  }

  @MainActor func testModelDownloadBelongsToItsLanguage() async throws {
    struct Offline: LocalizedError { var errorDescription: String? { "offline" } }
    var fail = false
    let assets = AppleSpeechAssets(
      check: { $0 == "en_IN" ? .ready : .missing },
      install: { _, _ in
        while !fail { try await Task.sleep(for: .milliseconds(5)) }
        throw Offline()
      },
      tick: .milliseconds(5), stallAfter: .seconds(60))
    await assets.refresh(language: "bn_IN")
    assets.download()
    await assets.refresh(language: "en_IN")
    XCTAssertEqual(assets.state, .ready)
    await assets.refresh(language: "bn_IN")
    XCTAssertEqual(assets.state, .downloading)
    await assets.refresh(language: "en_IN")
    fail = true
    try await Task.sleep(for: .milliseconds(100))
    XCTAssertNil(assets.error)  // the failure isn't English's
    await assets.refresh(language: "bn_IN")
    XCTAssertEqual(assets.state, .missing)
    XCTAssertEqual(assets.error, "offline")
  }

  @MainActor func testModelDownloadCanBeCancelled() async throws {
    let progress = Progress(totalUnitCount: 10)
    let assets = AppleSpeechAssets(
      check: { _ in .missing },
      install: { _, track in
        track(progress)
        try await Task.sleep(for: .seconds(60))
      },
      tick: .milliseconds(5), stallAfter: .seconds(60))
    await assets.refresh(language: "bn_IN")
    assets.download()
    try await Task.sleep(for: .milliseconds(30))
    assets.cancel()
    XCTAssertEqual(assets.state, .missing)
    XCTAssertTrue(progress.isCancelled)
    try await Task.sleep(for: .milliseconds(30))
    XCTAssertNil(assets.error)  // cancelling isn't a failure
    assets.download()
    XCTAssertEqual(assets.state, .downloading)
    assets.cancel()
  }

  @MainActor private func wait(_ done: () -> Bool) async throws {
    for _ in 0..<400 where !done() { try await Task.sleep(for: .milliseconds(5)) }
    XCTAssertTrue(done())
  }
}
