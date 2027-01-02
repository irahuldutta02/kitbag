import AppKit
import Foundation
import KitbagCore

/// Installs and tracks the two local helpers: whisper.cpp (speech to text) and Ollama (runs local clean-up models).
@MainActor
final class LocalSetup: ObservableObject {
  struct Option: Identifiable, Hashable {
    let id: String
    let name: String
  }

  static let whisperModels = [
    Option(id: "large-v3-q5_0", name: "Large v3 (most accurate, about 1.1 GB)"),
    Option(id: "large-v3-turbo-q5_0", name: "Large v3 Turbo (faster, about 570 MB)"),
    Option(id: "small-q5_1", name: "Small (about 180 MB)"),
    Option(id: "base-q5_1", name: "Base (about 60 MB, least accurate)"),
  ]

  private static let whisperCodes = """
    en zh de es ru ko fr ja pt tr pl ca nl ar sv it id hi fi vi he uk el ms cs ro da hu ta no th ur hr bg \
    lt la mi ml cy sk te fa lv bn sr az sl kn et mk br eu is hy ne mn bs kk sq sw gl mr pa si km sn yo so \
    af oc ka be tg sd gu am yi lo uz fo ht ps tk nn mt sa lb my bo tl mg as tt haw ln ha ba jw su
    """.split(separator: " ").map(String.init)

  /// Every language Whisper knows, by name, after "Auto-detect". All are treated alike.
  static let whisperLanguages: [Option] = {
    let current = Locale.current
    let all = whisperCodes.map { Option(id: $0, name: current.localizedString(forLanguageCode: $0)?.capitalized ?? $0) }
    return [Option(id: "auto", name: "Auto-detect")] + all.sorted { $0.name.localizedCompare($1.name) == .orderedAscending }
  }()

  /// Small models that can clean up text, from several makers. Any other Ollama tag can be typed in.
  static let localModels = [
    Option(id: "gemma3:4b", name: "Gemma 3 4B · Google (about 3.3 GB)"),
    Option(id: "gemma3:12b", name: "Gemma 3 12B · Google (about 8 GB)"),
    Option(id: "gemma3:1b", name: "Gemma 3 1B · Google (about 0.8 GB)"),
    Option(id: "gemma3n:e4b", name: "Gemma 3n E4B · Google (about 7 GB)"),
    Option(id: "qwen3.5:4b", name: "Qwen 3.5 4B · Alibaba (about 3.3 GB)"),
    Option(id: "llama3.2:3b", name: "Llama 3.2 3B · Meta (about 2 GB)"),
    Option(id: "phi4-mini:3.8b", name: "Phi-4 Mini · Microsoft (about 2.5 GB)"),
    Option(id: "ministral-3:3b", name: "Ministral 3 3B · Mistral AI (about 3 GB)"),
    Option(id: "granite4.1:3b", name: "Granite 4.1 3B · IBM (about 2.1 GB)"),
  ]

  @Published private(set) var whisperBinary: String?
  @Published private(set) var whisperModelReady = false
  @Published private(set) var whisperBusy: String?
  @Published private(set) var whisperProgress: Double?
  /// Identifies the running download; progress reports from a finished one are ignored.
  private var whisperToken = UUID()
  private var ollamaToken = UUID()
  @Published private(set) var ollamaPath: String?
  @Published private(set) var localReady = false
  @Published private(set) var ollamaBusy: String?
  @Published var error: String?

  private let settings: DictationSettings
  let server = OllamaServer()

  init(settings: DictationSettings) { self.settings = settings }

  // MARK: Where things live

  static var whisperDir: URL {
    FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
      .appendingPathComponent("Kitbag/whisper")
  }

  /// Nil until it has been downloaded.
  static func whisperModelPath(_ id: String) -> String? { whisperModel(folder: whisperDir.path, id: id) }

  func refresh() {
    whisperBinary = whisperPath()
    ollamaPath = KitbagRust.ollamaPath()
    whisperModelReady = Self.whisperModelPath(settings.whisperModel) != nil
    localReady = ollamaHasModel(tag: settings.localModel)
  }

  /// Dictation is off: free the models. A server Kitbag started is shut down; one that was already
  /// running (or the Ollama app) stays up, but the models Kitbag loaded are unloaded from memory.
  func stop() { server.stop() }

  /// Makes sure the Ollama server is answering, starting it if needed.
  func ensureServer() async -> Bool {
    let server = server
    return await Shell.work("ollama serve") { _ in server.ensure() }
  }

  /// Installs or removes a helper with Homebrew.
  private func brew(
    _ busy: ReferenceWritableKeyPath<LocalSetup, String?>, install: Bool, _ name: String
  ) {
    perform(busy, install ? String(localized: "Installing…") : String(localized: "Removing…")) {
      try brewTool(install: install, name: name)
    }
  }

  private func perform(
    _ busy: ReferenceWritableKeyPath<LocalSetup, String?>, _ label: String, _ work: @escaping @Sendable () throws -> Void
  ) {
    guard self[keyPath: busy] == nil else { return }
    error = nil
    self[keyPath: busy] = label
    Task {
      do { try await background(work) } catch { self.error = error.localizedDescription }
      self[keyPath: busy] = nil
      refresh()
    }
  }

  // MARK: Whisper

  func installWhisper() { brew(\.whisperBusy, install: true, "whisper-cpp") }

  func downloadWhisperModel() {
    guard whisperBusy == nil else { return }
    let id = settings.whisperModel, folder = Self.whisperDir.path
    whisperProgress = 0
    let token = UUID()
    whisperToken = token
    let progress = ProgressRelay { [weak self] p in
      // A report still on its way must not bring the busy state back.
      if self?.whisperToken == token, self?.whisperBusy != nil { self?.whisperProgress = p }
    }
    perform(\.whisperBusy, String(localized: "Downloading…")) { [weak self] in
      defer { DispatchQueue.main.async { MainActor.assumeIsolated { self?.whisperProgress = nil } } }
      try KitbagRust.downloadWhisperModel(folder: folder, id: id, listener: progress)
    }
  }

  func deleteWhisperModel() {
    guard whisperBusy == nil,
      Shell.confirm(
        String(localized: "Delete the Whisper model?"),
        String(localized: "The file is removed from this Mac. You can download it again later."),
        action: String(localized: "Delete"))
    else { return }
    KitbagRust.deleteWhisperModel(folder: Self.whisperDir.path, id: settings.whisperModel)
    refresh()
  }

  func uninstallWhisper() {
    guard whisperBusy == nil,
      Shell.confirm(
        String(localized: "Uninstall Whisper?"),
        String(localized: "whisper-cpp is removed with Homebrew. Downloaded models stay until you delete them."),
        action: String(localized: "Uninstall"))
    else { return }
    brew(\.whisperBusy, install: false, "whisper-cpp")
  }

  // MARK: Ollama and local models

  func installOllama() { brew(\.ollamaBusy, install: true, "ollama") }

  func uninstallOllama() {
    guard ollamaBusy == nil,
      Shell.confirm(
        String(localized: "Uninstall Ollama?"),
        String(localized: "Ollama is removed with Homebrew. Models you downloaded stay in ~/.ollama until you delete them first."),
        action: String(localized: "Uninstall"))
    else { return }
    stop()
    brew(\.ollamaBusy, install: false, "ollama")
  }

  func deleteLocalModel() {
    let tag = settings.localModel, server = server
    guard ollamaBusy == nil,
      Shell.confirm(
        String(localized: "Delete \(tag)?"),
        String(localized: "The model is removed from Ollama and frees its disk space. You can download it again later."),
        action: String(localized: "Delete"))
    else { return }
    perform(\.ollamaBusy, String(localized: "Removing…")) { try server.remove(model: tag) }
  }

  func downloadLocalModel() {
    guard ollamaBusy == nil else { return }
    let tag = settings.localModel, server = server
    let token = UUID()
    ollamaToken = token
    let progress = Shell.Listener { [weak self] line in
      if self?.ollamaToken == token, self?.ollamaBusy != nil { self?.ollamaBusy = line }
    }
    perform(\.ollamaBusy, String(localized: "Starting…")) { try server.download(model: tag, listener: progress) }
  }
}
