import AVFoundation
import Foundation
import Network
import Speech

/// Records to a WAV file, then transcribes it with Apple's newer on-device model (macOS 26 and later).
@available(macOS 26, *)
@MainActor
final class AnalyzerCapture: Recorder {
  enum AnalyzerError: LocalizedError {
    case unsupportedLanguage
    var errorDescription: String? { String(localized: "Apple's new model doesn't support this language.") }
  }

  var onLevel: ((Float) -> Void)?
  /// Set when the last `stop()` failed, as opposed to hearing nothing.
  private(set) var failure: Error?

  private let mic = MicSource()
  private let sink = WavSink()
  private var wav: URL?
  private var language = ""

  /// `language` is a locale id such as "en-IN"; "" follows the system language.
  func start(language: String) throws {
    self.language = language
    failure = nil
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("kitbag-\(UUID().uuidString).wav")
    try sink.open(url)
    wav = url
    guard
      let outFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)
    else {
      sink.close()
      cleanup()
      throw MicSource.MicError.noMicrophone
    }
    do {
      try mic.start(
        WhisperCapture.makeTap(write: { [sink] in sink.write($0) }, outFormat: outFormat) { [weak self] level in
          Task { @MainActor in self?.onLevel?(level) }
        })
    } catch {
      sink.close()
      cleanup()
      throw error
    }
  }

  func stop() async -> String {
    mic.stop()
    guard let wav else { return "" }
    let seconds = sink.seconds
    sink.close()
    self.wav = nil  // a new recording may start while this one is being read
    defer { try? FileManager.default.removeItem(at: wav) }
    guard seconds > 0.4 else { return "" }  // a tap, not speech
    do {
      return try await Self.transcribe(wav, language: language)
    } catch {
      failure = error
      return ""
    }
  }

  func cancel() {
    mic.stop()
    sink.close()
    cleanup()
  }

  private func cleanup() {
    if let wav { try? FileManager.default.removeItem(at: wav) }
    wav = nil
  }

  /// The model's locale for a language id, or nil when the model doesn't cover it.
  nonisolated static func locale(for language: String) async -> Locale? {
    let wanted = language.isEmpty ? Locale.current : Locale(identifier: language)
    return await SpeechTranscriber.supportedLocale(equivalentTo: wanted)
  }

  nonisolated static func transcriber(_ locale: Locale) -> SpeechTranscriber {
    SpeechTranscriber(locale: locale, preset: .transcription)
  }

  /// Turns a recorded file into text. The language's model must already be installed.
  nonisolated static func transcribe(_ url: URL, language: String) async throws -> String {
    guard let locale = await locale(for: language) else { throw AnalyzerError.unsupportedLanguage }
    let module = transcriber(locale)
    let analyzer = SpeechAnalyzer(modules: [module])
    let collect = Task {
      var pieces: [String] = []
      for try await result in module.results where result.isFinal {
        pieces.append(String(result.text.characters))
      }
      return join(pieces)
    }
    do {
      let file = try AVAudioFile(forReading: url)
      if let last = try await analyzer.analyzeSequence(from: file) {
        try await analyzer.finalizeAndFinish(through: last)
      } else {
        await analyzer.cancelAndFinishNow()
      }
    } catch {
      collect.cancel()
      await analyzer.cancelAndFinishNow()
      throw error
    }
    return try await collect.value
  }

  /// Joins the phrases the model returns, whatever spacing they carry.
  nonisolated static func join(_ pieces: [String]) -> String {
    pieces.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
      .filter { !$0.isEmpty }.joined(separator: " ")
  }
}

/// Notices a download that has stopped moving. macOS reports no error for one it is holding back.
struct StallDetector {
  /// How many readings in a row may pass without progress.
  let limit: Int
  private var best = 0.0
  private var quiet = 0

  init(limit: Int) { self.limit = limit }

  mutating func isStalled(_ progress: Double) -> Bool {
    // Once everything has arrived, installing may take a while without the number changing.
    if progress > best || progress >= 1 {
      best = progress
      quiet = 0
    } else {
      quiet += 1
    }
    return quiet >= limit
  }
}

/// Whether the new model for the chosen language is on this Mac, and downloading it.
@MainActor
final class AppleSpeechAssets: ObservableObject {
  enum State: Equatable { case checking, unsupported, missing, downloading, ready }
  typealias Check = (_ language: String) async -> State
  /// Downloads one language's model, handing over the progress to watch once there is one.
  typealias Install = (_ language: String, _ track: @MainActor (Progress) -> Void) async throws -> Void

  /// False before macOS 26 and on Macs that can't run the model.
  static var isSupported: Bool {
    if #available(macOS 26, *) { return SpeechTranscriber.isAvailable }
    return false
  }

  @Published private(set) var state = State.checking
  @Published private(set) var progress = 0.0
  /// Locale ids the model covers.
  @Published private(set) var languages: [String] = []
  /// Why the last download of the chosen language didn't finish.
  @Published private(set) var error: String?

  private struct Attempt {
    let id = UUID()
    let language: String
    var progress: Progress?
    var tasks: [Task<Void, Never>] = []
  }

  private var language = ""
  private var attempt: Attempt?
  private var failures: [String: String] = [:]
  private let check: Check
  private let install: Install
  private let tick: Duration
  private let stallLimit: Int
  private let network = NWPathMonitor()

  /// A download fails after `stallAfter` without progress, looked at every `tick`.
  init(
    check: @escaping Check = AppleSpeechAssets.systemCheck,
    install: @escaping Install = AppleSpeechAssets.systemInstall,
    tick: Duration = .milliseconds(300), stallAfter: Duration = .seconds(90)
  ) {
    self.check = check
    self.install = install
    self.tick = tick
    stallLimit = max(1, Int(stallAfter / tick))
    network.start(queue: .global(qos: .utility))
  }

  deinit { network.cancel() }

  func refresh(language: String) async {
    self.language = language
    error = failures[language]
    if #available(macOS 26, *), Self.isSupported, languages.isEmpty {
      languages = await SpeechTranscriber.supportedLocales.map(\.identifier)
    }
    // The language may have changed while we were asking.
    guard language == self.language else { return }
    if attempt?.language == language {
      state = .downloading
      return
    }
    // Another language's state must not stay on screen while this one is looked up.
    if state == .downloading { state = .checking }
    let new = await check(language)
    // The language may have changed, or a download started, while we were asking.
    if language == self.language && attempt?.language != language { state = new }
  }

  /// Downloads the chosen language's model, replacing any download still going for another one.
  func download() {
    guard state == .missing else { return }
    cancelAttempt()
    let language = language
    var new = Attempt(language: language)
    let id = new.id
    failures[language] = nil
    error = nil
    progress = 0
    state = .downloading
    let work = Task { [weak self, install] in
      var message: String?
      do {
        try await install(language) { progress in
          if self?.attempt?.id == id { self?.attempt?.progress = progress }
        }
      } catch {
        message = error.localizedDescription
      }
      await self?.finish(id, message)
    }
    // Watched separately: a download macOS holds back neither returns nor throws.
    let watch = Task { [weak self, tick, stallLimit] in
      var detector = StallDetector(limit: stallLimit)
      while (try? await Task.sleep(for: tick)) != nil {
        guard let self, self.attempt?.id == id else { return }
        let fraction = self.attempt?.progress?.fractionCompleted ?? 0
        if self.language == language { self.progress = fraction }
        if detector.isStalled(fraction) {
          let path = self.network.currentPath
          await self.finish(
            id, Self.stallMessage(lowData: path.isConstrained, metered: path.isExpensive))
          return
        }
      }
    }
    new.tasks = [work, watch]
    attempt = new
  }

  /// Stops the chosen language's download and offers it again.
  func cancel() {
    guard state == .downloading else { return }
    cancelAttempt()
    state = .missing
  }

  private func cancelAttempt() {
    attempt?.progress?.cancel()
    attempt?.tasks.forEach { $0.cancel() }
    attempt = nil
  }

  /// Ends the attempt `id`, unless it has already ended.
  private func finish(_ id: UUID, _ message: String?) async {
    guard let ended = attempt, ended.id == id else { return }
    if message == nil { attempt?.progress = nil }  // it finished: nothing left to cancel
    cancelAttempt()
    failures[ended.language] = message
    guard ended.language == language else { return }
    state = .checking
    await refresh(language: language)
  }

  nonisolated static func stallMessage(lowData: Bool, metered: Bool) -> String {
    if lowData {
      return String(
        localized:
          "The download isn't moving. This network is in Low Data Mode, which can hold it back. Turn that off in Wi-Fi settings or use another network, then try again.")
    }
    if metered {
      return String(
        localized:
          "The download isn't moving. macOS can hold it back on a phone hotspot or metered network. Use another network, then try again.")
    }
    return String(localized: "The download isn't moving. Check your internet connection, then try again.")
  }

  nonisolated static func systemCheck(_ language: String) async -> State {
    guard #available(macOS 26, *), SpeechTranscriber.isAvailable,
      let locale = await AnalyzerCapture.locale(for: language)
    else { return .unsupported }
    let status = await AssetInventory.status(forModules: [AnalyzerCapture.transcriber(locale)])
    return status == .installed ? .ready : .missing
  }

  static func systemInstall(_ language: String, track: @MainActor (Progress) -> Void) async throws {
    guard #available(macOS 26, *), let locale = await AnalyzerCapture.locale(for: language) else { return }
    // macOS lets an app hold only a few languages at once, so make room for this one.
    let held = await AssetInventory.reservedLocales
    if held.count >= AssetInventory.maximumReservedLocales,
      !held.contains(where: { $0.identifier == locale.identifier }), let oldest = held.first
    {
      await AssetInventory.release(reservedLocale: oldest)
    }
    let module = AnalyzerCapture.transcriber(locale)
    guard let request = try await AssetInventory.assetInstallationRequest(supporting: [module]) else { return }
    track(request.progress)
    try await request.downloadAndInstall()
  }
}
