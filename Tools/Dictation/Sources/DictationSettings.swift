import AppKit
import Carbon.HIToolbox
import Foundation
import Speech

/// A global keyboard shortcut: a key plus Carbon modifier flags.
struct Shortcut: Equatable {
  var keyCode: UInt32
  var modifiers: UInt32
  var label: String

  static let `default` = Shortcut(
    keyCode: UInt32(kVK_Space), modifiers: UInt32(controlKey | optionKey), label: "Space")

  /// The Globe / fn key on its own. It can't be a Carbon hot key, so it is watched separately.
  static let fn = Shortcut(keyCode: UInt32(kVK_Function), modifiers: 0, label: "fn")
  var isFn: Bool { keyCode == UInt32(kVK_Function) && modifiers == 0 }

  var display: String {
    if isFn { return "🌐 fn" }
    var s = ""
    if modifiers & UInt32(controlKey) != 0 { s += "⌃" }
    if modifiers & UInt32(optionKey) != 0 { s += "⌥" }
    if modifiers & UInt32(shiftKey) != 0 { s += "⇧" }
    if modifiers & UInt32(cmdKey) != 0 { s += "⌘" }
    return s + label
  }

  static func carbonModifiers(_ flags: NSEvent.ModifierFlags) -> UInt32 {
    var m: UInt32 = 0
    if flags.contains(.control) { m |= UInt32(controlKey) }
    if flags.contains(.option) { m |= UInt32(optionKey) }
    if flags.contains(.shift) { m |= UInt32(shiftKey) }
    if flags.contains(.command) { m |= UInt32(cmdKey) }
    return m
  }

  /// A readable name for the key of a key-down event.
  static func label(for event: NSEvent) -> String {
    let named: [Int: String] = [
      kVK_Space: "Space", kVK_Return: "Return", kVK_Tab: "Tab", kVK_Delete: "Delete",
      kVK_LeftArrow: "←", kVK_RightArrow: "→", kVK_UpArrow: "↑", kVK_DownArrow: "↓",
      kVK_F1: "F1", kVK_F2: "F2", kVK_F3: "F3", kVK_F4: "F4", kVK_F5: "F5", kVK_F6: "F6",
      kVK_F7: "F7", kVK_F8: "F8", kVK_F9: "F9", kVK_F10: "F10", kVK_F11: "F11", kVK_F12: "F12",
    ]
    if let n = named[Int(event.keyCode)] { return n }
    return (event.charactersIgnoringModifiers ?? "?").uppercased()
  }
}

/// What the person picked for dictation; saved in UserDefaults.
@MainActor
final class DictationSettings: ObservableObject {
  struct ModelChoice: Identifiable {
    let id: String
    let name: String
  }

  static let models = [
    ModelChoice(id: "claude-haiku-5-5", name: "Haiku 5.5 (fastest)"),
    ModelChoice(id: "claude-haiku-4-5", name: "Haiku 4.5"),
    ModelChoice(id: "claude-sonnet-5-5", name: "Sonnet 5.5"),
    ModelChoice(id: "claude-opus-5-5", name: "Opus 5.5"),
  ]

  /// Effort levels Claude Code accepts; "" leaves the model's own default.
  static let efforts = [
    ModelChoice(id: "low", name: "Low (fastest)"),
    ModelChoice(id: "medium", name: "Medium"),
    ModelChoice(id: "high", name: "High"),
    ModelChoice(id: "xhigh", name: "Extra high"),
    ModelChoice(id: "max", name: "Max"),
    ModelChoice(id: "", name: "Model default"),
  ]

  /// Languages Apple's speech recognizer can listen for, by name.
  static let languages: [ModelChoice] = {
    let current = Locale.current
    return SFSpeechRecognizer.supportedLocales().map {
      ModelChoice(id: $0.identifier, name: current.localizedString(forIdentifier: $0.identifier) ?? $0.identifier)
    }.sorted { $0.name < $1.name }
  }()

  /// A locale's name in the Mac's language, for the language pickers.
  static func languageName(_ id: String) -> String {
    Locale.current.localizedString(forIdentifier: id) ?? id
  }

  private let defaults: UserDefaults

  @Published var shortcut: Shortcut { didSet { save() } }
  /// The hands-free (lock) shortcut: nil means double-tapping the Globe key, otherwise a key combination
  /// that switches dictation on and off.
  @Published var lockShortcut: Shortcut? {
    didSet {
      if let l = lockShortcut {
        defaults.set(Int(l.keyCode), forKey: "dictation.lockKey")
        defaults.set(Int(l.modifiers), forKey: "dictation.lockMods")
        defaults.set(l.label, forKey: "dictation.lockLabel")
      } else {
        for k in ["dictation.lockKey", "dictation.lockMods", "dictation.lockLabel"] { defaults.removeObject(forKey: k) }
      }
    }
  }
  /// Who cleans the transcript up: "claude", "local" (a model in Ollama), "apple" (the model built
  /// into macOS) or "off".
  @Published var provider: String { didSet { defaults.set(provider, forKey: "dictation.provider") } }
  /// Who turns speech into text: "apple" (the classic recognizer), "analyzer" (Apple's newer model,
  /// macOS 26 and later) or "whisper" (whisper.cpp on this Mac).
  @Published var engine: String {
    didSet {
      defaults.set(engine, forKey: "dictation.engine")
      if engine != "whisper" { appleEngine = engine }
    }
  }
  /// The Apple recognizer used last, so coming back from Whisper keeps it.
  private(set) var appleEngine: String { didSet { defaults.set(appleEngine, forKey: "dictation.appleEngine") } }
  @Published var whisperModel: String { didSet { defaults.set(whisperModel, forKey: "dictation.whisperModel") } }
  @Published var whisperLanguage: String { didSet { defaults.set(whisperLanguage, forKey: "dictation.whisperLanguage") } }
  /// Languages you picked, as Whisper codes joined by commas. Empty means any language.
  @Published var whisperAllowed: String { didSet { defaults.set(whisperAllowed, forKey: "dictation.whisperAllowed") } }
  /// An Ollama model tag, for example "gemma3:4b". Saved under its old name so a chosen model is kept.
  @Published var localModel: String { didSet { defaults.set(localModel, forKey: "dictation.gemmaModel") } }
  @Published var model: String { didSet { defaults.set(model, forKey: "dictation.model") } }
  /// Language the recognizer listens for (a locale id such as "hi-IN"); "" follows the system language.
  @Published var language: String { didSet { defaults.set(language, forKey: "dictation.language") } }
  @Published var effort: String { didSet { defaults.set(effort, forKey: "dictation.effort") } }
  /// The instructions clean-up providers get (all but Apple's, which needs its own). Empty falls back
  /// to the built-in default.
  @Published var cleanupPrompt: String { didSet { defaults.set(cleanupPrompt, forKey: "dictation.cleanupPrompt") } }

  /// How many recent dictations are kept to look at again (0 keeps none).
  static let historyChoices = [0, 10, 25, 50, 100, 200]
  @Published var historyLimit: Int {
    didSet {
      defaults.set(historyLimit, forKey: DictationStats.historyLimitKey)
      DictationStats.shared.limitChanged()
    }
  }

  init(defaults: UserDefaults = .standard) {
    self.defaults = defaults
    historyLimit = defaults.object(forKey: DictationStats.historyLimitKey) as? Int ?? DictationStats.defaultHistoryLimit
    let wasOff = defaults.object(forKey: "dictation.refine") as? Bool == false  // older versions
    let savedProvider = defaults.string(forKey: "dictation.provider") ?? (wasOff ? "off" : "claude")
    provider = Self.migrated(provider: savedProvider, appleSupported: AppleModel.status != .unsupported)
    let savedEngine = defaults.string(forKey: "dictation.engine") ?? "apple"
    let usable = savedEngine == "analyzer" && !AppleSpeechAssets.isSupported ? "apple" : savedEngine
    engine = usable
    let savedApple = defaults.string(forKey: "dictation.appleEngine")
    appleEngine =
      usable != "whisper"
      ? usable : (savedApple == "analyzer" && AppleSpeechAssets.isSupported ? "analyzer" : "apple")
    whisperModel = defaults.string(forKey: "dictation.whisperModel") ?? "large-v3-turbo-q5_0"
    whisperLanguage = defaults.string(forKey: "dictation.whisperLanguage") ?? "auto"
    whisperAllowed = defaults.string(forKey: "dictation.whisperAllowed") ?? ""
    localModel = defaults.string(forKey: "dictation.gemmaModel") ?? "gemma3:4b"
    model = defaults.string(forKey: "dictation.model") ?? Self.models[0].id
    effort = defaults.string(forKey: "dictation.effort") ?? "low"
    language = defaults.string(forKey: "dictation.language") ?? ""
    cleanupPrompt = defaults.string(forKey: "dictation.cleanupPrompt") ?? ClaudeCLI.instructions
    if let code = defaults.object(forKey: "dictation.lockKey") as? Int,
      let mods = defaults.object(forKey: "dictation.lockMods") as? Int,
      let label = defaults.string(forKey: "dictation.lockLabel")
    {
      lockShortcut = Shortcut(keyCode: UInt32(code), modifiers: UInt32(mods), label: label)
    } else {
      lockShortcut = nil
    }
    if let code = defaults.object(forKey: "dictation.key") as? Int,
      let mods = defaults.object(forKey: "dictation.mods") as? Int,
      let label = defaults.string(forKey: "dictation.label")
    {
      shortcut = Shortcut(keyCode: UInt32(code), modifiers: UInt32(mods), label: label)
    } else {
      shortcut = .fn
    }
  }

  /// A saved clean-up choice as this version knows it. Gemma became "local"; choices that were removed
  /// (Antigravity, Codex) turn clean-up off, so words are never sent to a service that wasn't picked.
  static func migrated(provider: String, appleSupported: Bool) -> String {
    switch provider {
    case "claude", "local", "off": return provider
    case "gemma": return "local"
    case "apple": return appleSupported ? "apple" : "off"
    default: return "off"
    }
  }

  /// The speech tab shown: "apple" (either recognizer) or "whisper".
  var speechTab: String {
    get { engine == "whisper" ? "whisper" : "apple" }
    set {
      guard newValue != speechTab else { return }
      engine = newValue == "whisper" ? "whisper" : appleEngine
    }
  }

  /// The prompt to send: what the person wrote, or the default when it is blank.
  var effectivePrompt: String {
    let t = cleanupPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
    return t.isEmpty ? ClaudeCLI.instructions : t
  }

  var isCustomPrompt: Bool { effectivePrompt != ClaudeCLI.instructions.trimmingCharacters(in: .whitespacesAndNewlines) }

  func resetPrompt() { cleanupPrompt = ClaudeCLI.instructions }

  var allowedLanguages: [String] { whisperAllowed.split(separator: ",").map(String.init) }

  func setAllowed(_ code: String, _ on: Bool) {
    var set = allowedLanguages.filter { $0 != code }
    if on { set.append(code) }
    whisperAllowed = set.joined(separator: ",")
  }

  private func save() {
    defaults.set(Int(shortcut.keyCode), forKey: "dictation.key")
    defaults.set(Int(shortcut.modifiers), forKey: "dictation.mods")
    defaults.set(shortcut.label, forKey: "dictation.label")
  }
}
