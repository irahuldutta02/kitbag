import AVFoundation
import Foundation

#if canImport(CTinyASR)
  import CTinyASR
#endif

/// Records into memory, then transcribes on this Mac with the TinyASR library. The model is loaded for
/// each recording and freed again, which takes about a tenth of a second and keeps memory low.
@MainActor
final class TinyASRCapture: Recorder {
  enum TinyError: LocalizedError {
    case notReady
    case failed(String)
    var errorDescription: String? {
      switch self {
      case .notReady: return String(localized: "TinyASR isn't set up yet.")
      case .failed(let reason): return String(localized: "TinyASR couldn't transcribe: \(reason)")
      }
    }
  }

  /// 16 kHz mono samples; filled on the capture queue.
  private final class Samples: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Float] = []
    func append(_ buffer: AVAudioPCMBuffer) {
      guard let data = buffer.floatChannelData?[0] else { return }
      lock.lock()
      values.append(contentsOf: UnsafeBufferPointer(start: data, count: Int(buffer.frameLength)))
      lock.unlock()
    }
    func take() -> [Float] {
      lock.lock()
      defer {
        values = []
        lock.unlock()
      }
      return values
    }
  }

  var onLevel: ((Float) -> Void)?
  private(set) var failure: Error?
  private let mic = MicSource()
  private var samples = Samples()
  private var languages = ["en"]

  /// `language` is one code or several joined by commas; those not downloaded yet are left out.
  func start(language: String) throws {
    let ready = language.split(separator: ",").map(String.init).filter { TinyASRSetup.isReady(language: $0) }
    guard !ready.isEmpty,
      let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)
    else { throw TinyError.notReady }
    languages = ready
    failure = nil
    let samples = Samples()
    self.samples = samples
    try mic.start(
      WhisperCapture.makeTap(write: { samples.append($0) }, outFormat: format) { [weak self] level in
        Task { @MainActor in self?.onLevel?(level) }
      })
  }

  func stop() async -> String {
    mic.stop()
    let audio = samples.take()
    let languages = languages
    guard audio.count > 6_400 else { return "" }  // under 0.4 s is a tap
    do {
      return try await Task.detached(priority: .userInitiated) {
        try Self.transcribe(audio, languages: languages, directory: TinyASRSetup.directory)
      }.value
    } catch {
      failure = error
      return ""
    }
  }

  func cancel() {
    mic.stop()
    _ = samples.take()
  }

  /// The model's own code for a language: it may name variants, such as "uz-Latn" for "uz".
  nonisolated static func code(for language: String, in codes: [String]) -> String {
    codes.first { $0.caseInsensitiveCompare(language) == .orderedSame }
      ?? codes.first { $0.lowercased().hasPrefix(language.lowercased() + "-") }
      ?? language
  }

  /// Words as TinyASR returns them, made into text.
  nonisolated static func text(from words: [(text: String, join: Bool)]) -> String {
    var out = ""
    for word in words {
      if !out.isEmpty && !word.join && !out.hasSuffix("\n") && !word.text.hasPrefix("\n") { out += " " }
      out += word.text
    }
    // "..." on the last word is the model's sign that the sentence sounded unfinished, not something said.
    if out.hasSuffix("...") { out = String(out.dropLast(3)) + "." }
    return out.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private nonisolated static var threads: UInt32 {
    UInt32(max(1, min(4, ProcessInfo.processInfo.activeProcessorCount - 2)))
  }

  /// Transcribes in whichever of the languages is spoken. The recording is looked at in stretches
  /// between pauses, so the language can change from one sentence to the next.
  nonisolated static func transcribe(_ audio: [Float], languages: [String], directory: URL) throws -> String {
    #if canImport(CTinyASR)
      let engine = Engine(directory: directory)
      let detector = languages.count > 1 ? Detector(directory: directory) : nil
      guard let detector else { return try engine.transcribe(audio[...], in: languages[0]) }
      let overall = detector.rank(audio[...], languages)
      guard !overall.isEmpty else { return "" }  // nobody spoke
      let pieces = TinyASRSegments.split(audio)
      let guesses = pieces.map { detector.rank(audio[$0], languages) }
      var parts: [String] = []
      for run in TinyASRSegments.runs(pieces, guesses: guesses, overall: overall) {
        // The wrong model mostly returns nothing, so an empty answer means: try the next likeliest.
        for language in run.languages {
          let text = try engine.transcribe(audio[run.range], in: language)
          if !text.isEmpty {
            parts.append(text)
            break
          }
        }
      }
      return parts.joined(separator: " ")
    #else
      throw TinyError.notReady
    #endif
  }

  #if canImport(CTinyASR)
    /// Hears which language is spoken.
    private final class Detector {
      private let model: OpaquePointer
      private let names: [String]

      init?(directory: URL) {
        guard let file = try? Data(contentsOf: directory.appendingPathComponent("tinylid.bin")),
          let vad = try? Data(contentsOf: directory.appendingPathComponent("silero_vad.onnx")),
          let model = file.withUnsafeBytes({ tinylid_load($0.bindMemory(to: UInt8.self).baseAddress, $0.count) })
        else { return nil }
        self.model = model
        _ = vad.withUnsafeBytes { tinylid_set_vad(model, $0.bindMemory(to: UInt8.self).baseAddress, $0.count) }
        tinylid_set_threads(model, TinyASRCapture.threads)
        names = (0..<tinylid_num_languages(model)).map { tinylid_language(model, $0).map { String(cString: $0) } ?? "" }
      }

      deinit { tinylid_free(model) }

      /// The languages, likeliest first, with shares that add up to 1. Empty when there is no speech.
      func rank(_ audio: ArraySlice<Float>, _ languages: [String]) -> [TinyASRSegments.Guess] {
        var speech = [Float](repeating: 0, count: audio.count)
        let count = audio.withUnsafeBufferPointer { tinylid_speech(model, $0.baseAddress, $0.count, &speech) }
        guard count > 4_000 else { return [] }
        var odds = [Float](repeating: 0, count: names.count)
        guard tinylid_predict_parallel(model, speech, Int(count), 16_000, 0, &odds) == 0 else { return [] }
        let scores = languages.map { language in
          zip(names, odds).filter { $0.0 == language || $0.0.hasPrefix(language + "-") }.reduce(0) { $0 + $1.1 }
        }
        let total = max(scores.reduce(0, +), .leastNormalMagnitude)
        return zip(languages, scores).map { .init(language: $0, share: $1 / total) }.sorted { $0.share > $1.share }
      }
    }

    /// The speech models, each loaded when first needed and freed at the end.
    private final class Engine {
      private let directory: URL
      private var loaded: [String: OpaquePointer] = [:]

      init(directory: URL) { self.directory = directory }
      deinit { loaded.values.forEach { tinyasr_free($0) } }

      func transcribe(_ audio: ArraySlice<Float>, in language: String) throws -> String {
        guard let pack = TinyASR.pack(for: language) else { throw TinyError.notReady }
        var message = [CChar](repeating: 0, count: 512)
        func reason() -> TinyError {
          .failed(String(decoding: message.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self))
        }
        if loaded[pack.id] == nil {
          let model = directory.appendingPathComponent("\(pack.id).tzf").path
          let vad = directory.appendingPathComponent("silero_vad.onnx").path
          guard let models = tinyasr_load_file(model, vad, &message, message.count) else { throw reason() }
          tinyasr_set_threads(models, TinyASRCapture.threads)
          loaded[pack.id] = models
        }
        guard let models = loaded[pack.id] else { throw TinyError.notReady }
        let codes = (0..<tinyasr_lang_count(models)).compactMap { tinyasr_lang(models, $0).map { String(cString: $0) } }
        guard let file = tinyasr_file_new(models, code(for: language, in: codes), 0, &message, message.count) else {
          throw reason()
        }
        defer { tinyasr_file_free(file) }
        var words: [(text: String, join: Bool)] = []
        func drain() {
          while let json = tinyasr_file_next(file) {
            let list = try? JSONSerialization.jsonObject(with: Data(String(cString: json).utf8)) as? [[String: Any]]
            for word in list ?? [] {
              if let text = word["text"] as? String { words.append((text, word["join"] as? Bool == true)) }
            }
          }
        }
        audio.withUnsafeBufferPointer { tinyasr_file_push(file, $0.baseAddress, $0.count) }
        drain()
        tinyasr_file_finish(file)
        drain()
        return text(from: words)
      }
    }
  #endif
}

/// Divides a recording by language.
enum TinyASRSegments {
  struct Guess: Equatable {
    var language: String
    var share: Float
  }
  struct Run: Equatable {
    var range: Range<Int>
    /// Languages to try, likeliest first.
    var languages: [String]
  }

  /// Cuts 16 kHz audio in the middle of every pause of 0.4 s or more. Together the pieces are the whole
  /// recording.
  static func split(_ audio: [Float]) -> [Range<Int>] {
    let frame = 320  // 20 ms
    let levels = stride(from: 0, to: audio.count, by: frame).map { start -> Float in
      let part = audio[start..<min(start + frame, audio.count)]
      return (part.reduce(0) { $0 + $1 * $1 } / Float(part.count)).squareRoot()
    }
    let sorted = levels.sorted()
    guard let loudest = sorted.last, loudest > 0 else { return audio.isEmpty ? [] : [0..<audio.count] }
    // Well above the room's noise, but never so high that quiet speech counts as a pause.
    let quiet = min(max(sorted[sorted.count / 10] * 3, 0.002), sorted[sorted.count * 9 / 10] * 0.15)
    var cuts = [0]
    var silentSince: Int?
    var spoken = false
    for (i, level) in levels.enumerated() {
      if level <= quiet {
        if silentSince == nil { silentSince = i }
      } else {
        if let since = silentSince, spoken, i - since >= 20 { cuts.append((since + i) / 2 * frame) }
        silentSince = nil
        spoken = true
      }
    }
    cuts.append(audio.count)
    return zip(cuts, cuts.dropFirst()).map { $0..<$1 }
  }

  /// Joins neighbouring pieces of the same language. A piece that is short or unclear goes with the
  /// language of the recording as a whole, as a word or two is not enough to tell.
  static func runs(_ pieces: [Range<Int>], guesses: [[Guess]], overall: [Guess]) -> [Run] {
    var runs: [Run] = []
    for (piece, guess) in zip(pieces, guesses) {
      let clear = piece.count >= 16_000 && (guess.first?.share ?? 0) >= 0.65
      let languages = (clear ? guess : overall).map(\.language)
      // Silence belongs to whatever is around it.
      if let last = runs.last, guess.isEmpty || last.languages.first == languages.first {
        runs[runs.count - 1].range = last.range.lowerBound..<piece.upperBound
      } else {
        runs.append(Run(range: piece, languages: languages))
      }
    }
    return runs
  }
}
