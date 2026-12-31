import CryptoKit
import Foundation
import KitbagCore

/// Downloads and removes TinyASR's model files.
@MainActor
final class TinyASRSetup: ObservableObject {
  /// How far each download is, by pack; waiting ones are at 0.
  @Published private(set) var progress: [String: Double] = [:]
  @Published private(set) var error: String?

  nonisolated static var directory: URL {
    FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
      .appendingPathComponent("Kitbag/tinyasr")
  }

  nonisolated static func modelURL(_ pack: TinyASR.Pack) -> URL { directory.appendingPathComponent("\(pack.id).tzf") }
  nonisolated static var vadURL: URL { directory.appendingPathComponent("silero_vad.onnx") }

  nonisolated static var lidURL: URL { directory.appendingPathComponent("tinylid.bin") }

  /// Everything these languages need, including telling them apart.
  static func isReady(all languages: [String]) -> Bool {
    !languages.isEmpty && languages.allSatisfy { isReady(language: $0) }
      && (languages.count < 2 || FileManager.default.fileExists(atPath: lidURL.path))
  }

  /// The languages already on this Mac, for someone who used a version with one at a time. A shared
  /// pack doesn't say which of its languages was wanted, except for English.
  static func downloaded() -> [String] {
    TinyASR.packs.filter { FileManager.default.fileExists(atPath: modelURL($0).path) }.compactMap {
      $0.languages.count == 1 ? $0.languages[0] : $0 == TinyASR.pack(for: "en") ? "en" : nil
    }
  }

  static func isReady(language: String) -> Bool {
    guard TinyASR.isBuiltIn, let pack = TinyASR.pack(for: language) else { return false }
    let files = FileManager.default
    return files.fileExists(atPath: modelURL(pack).path) && files.fileExists(atPath: vadURL.path)
  }

  private var queue: Task<Void, Never>?

  /// Downloads whatever these languages still need, one file after another.
  func download(_ languages: [String]) {
    error = nil
    var packs: [TinyASR.Pack] = []
    for language in languages where !Self.isReady(language: language) {
      if let pack = TinyASR.pack(for: language), progress[pack.id] == nil, !packs.contains(pack) { packs.append(pack) }
    }
    for pack in packs { progress[pack.id] = 0 }
    let several = languages.count > 1
    let before = queue
    queue = Task {
      await before?.value
      do {
        let files = FileManager.default
        try files.createDirectory(at: Self.directory, withIntermediateDirectories: true)
        if !files.fileExists(atPath: Self.vadURL.path) {
          try await fetch(TinyASR.vadFile, sha256: TinyASR.vadSHA256, to: Self.vadURL) { _ in }
        }
        for pack in packs {
          try await fetch(pack.file, sha256: pack.sha256, to: Self.modelURL(pack)) { p in
            Task { @MainActor in if self.progress[pack.id] != nil { self.progress[pack.id] = p } }
          }
          progress[pack.id] = nil
        }
        if several && !files.fileExists(atPath: Self.lidURL.path) {
          try await fetch(TinyASR.lidFile, sha256: TinyASR.lidSHA256, to: Self.lidURL) { _ in }
        }
      } catch {
        self.error = error.localizedDescription
      }
      for pack in packs { progress[pack.id] = nil }
      objectWillChange.send()
    }
  }

  private struct Failure: LocalizedError {
    let errorDescription: String?
  }

  /// Downloads a gzipped model file, checks it is exactly the published one, and unpacks it.
  private func fetch(
    _ file: String, sha256: String, to destination: URL, progress: @escaping @Sendable (Double) -> Void
  ) async throws {
    let base = "https://huggingface.co/TelegramMessenger/TinyASR/resolve/\(TinyASR.revision)/models/"
    guard let url = URL(string: base + file) else { return }
    let packed = destination.appendingPathExtension("gz")
    defer { try? FileManager.default.removeItem(at: packed) }
    if let problem = await LocalSetup.download(url, to: packed, progress: progress) {
      throw Failure(errorDescription: problem)
    }
    let digest = SHA256.hash(data: try Data(contentsOf: packed, options: .mappedIfSafe))
    guard digest.map({ String(format: "%02x", $0) }).joined() == sha256 else {
      throw Failure(errorDescription: String(localized: "The downloaded model doesn't match the published one."))
    }
    // gunzip writes beside the input, without ".gz": exactly `destination`.
    guard await Shell.run("/usr/bin/gunzip", ["-f", packed.path])?.ok == true else {
      throw Failure(errorDescription: String(localized: "Couldn't unpack the model."))
    }
  }

  /// Deletes a language's file, unless one of the `kept` languages shares it. False when the person
  /// said no.
  func delete(language: String, keeping kept: [String]) -> Bool {
    guard let pack = TinyASR.pack(for: language), !kept.contains(where: { TinyASR.pack(for: $0) == pack }),
      FileManager.default.fileExists(atPath: Self.modelURL(pack).path)
    else { return true }
    guard
      Shell.confirm(
        String(localized: "Remove \(TinyASR.name(language))?"),
        String(localized: "Its file is deleted from this Mac. You can download it again later."),
        action: String(localized: "Remove"))
    else { return false }
    try? FileManager.default.removeItem(at: Self.modelURL(pack))
    objectWillChange.send()
    return true
  }
}
