import Foundation

/// Works out what still stands between someone and a working dictation, so the settings page can ask
/// for exactly that and nothing else.
struct DictationReadiness {
  enum Issue: String, Identifiable {
    case microphone, speechRecognition, accessibility, voice, cleanup, helpMeWrite, globeKey
    var id: String { rawValue }
    /// Dictation works without these, only not as well.
    var isOptional: Bool { self == .cleanup || self == .helpMeWrite || self == .globeKey }
  }

  var microphone = true
  var speechRecognition = true
  var accessibility = true
  var engine = "apple"
  var voiceReady = true
  var cleanupReady = true
  /// Help Me Write has a shortcut, so it should be able to write.
  var helpMeWriteOn = false
  var helpMeWriteReady = true
  /// It writes with the same service as clean-up, which would then be reported twice.
  var helpMeWriteSharesCleanup = false
  var usesGlobeKey = false
  var globeKeyIsFree = true

  /// The most important first.
  var issues: [Issue] {
    var list: [Issue] = []
    if !microphone { list.append(.microphone) }
    if engine == "apple" && !speechRecognition { list.append(.speechRecognition) }
    if !accessibility { list.append(.accessibility) }
    if !voiceReady { list.append(.voice) }
    if !cleanupReady { list.append(.cleanup) }
    if helpMeWriteOn && !helpMeWriteReady && !(helpMeWriteSharesCleanup && !cleanupReady) {
      list.append(.helpMeWrite)
    }
    if usesGlobeKey && !globeKeyIsFree { list.append(.globeKey) }
    return list
  }

  /// Whether macOS leaves the Globe key alone (System Settings > Keyboard > "Press 🌐 key to: Do
  /// Nothing"). Not being set counts as busy: macOS then opens the emoji picker or switches language.
  static func globeKeyIsFree() -> Bool {
    let domain = "com.apple.HIToolbox" as CFString
    CFPreferencesAppSynchronize(domain)
    return (CFPreferencesCopyAppValue("AppleFnUsageType" as CFString, domain) as? Int) == 0
  }
}
