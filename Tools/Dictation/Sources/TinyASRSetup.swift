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

  /// Everything these languages need, including telling them apart.
  nonisolated static func isReady(all languages: [String]) -> Bool {
    TinyASR.isBuiltIn && speechReady(folder: directory.path, languages: languages)
  }

  nonisolated static func isReady(language: String) -> Bool { isReady(all: [language]) }

  /// The languages already on this Mac, for someone who used a version with one at a time.
  static func downloaded() -> [String] { speechLanguagesHere(folder: directory.path) }

  private var queue: Task<Void, Never>?

  /// Downloads whatever these languages still need, one file after another.
  func download(_ languages: [String]) {
    error = nil
    var packs: [SpeechPack] = []
    for language in languages where !Self.isReady(language: language) {
      if let pack = TinyASR.pack(for: language), progress[pack.id] == nil, !packs.contains(pack) { packs.append(pack) }
    }
    for pack in packs { progress[pack.id] = 0 }
    let several = languages.count > 1
    let before = queue
    queue = Task {
      await before?.value
      do {
        let folder = Self.directory.path
        try await background { try downloadSpeechTools(folder: folder, severalLanguages: false) }
        for pack in packs {
          let progress = ProgressRelay { [self] p in
            if self.progress[pack.id] != nil { self.progress[pack.id] = p }
          }
          try await background { try downloadSpeechPack(folder: folder, id: pack.id, listener: progress) }
          self.progress[pack.id] = nil
        }
        try await background { try downloadSpeechTools(folder: folder, severalLanguages: several) }
      } catch {
        self.error = error.localizedDescription
      }
      for pack in packs { progress[pack.id] = nil }
      objectWillChange.send()
    }
  }

  /// Deletes a language's file, unless one of the `kept` languages shares it. False when the person
  /// said no.
  func delete(language: String, keeping kept: [String]) -> Bool {
    guard let pack = TinyASR.pack(for: language), !kept.contains(where: { TinyASR.pack(for: $0) == pack }),
      FileManager.default.fileExists(atPath: Self.directory.appendingPathComponent("\(pack.id).tzf").path)
    else { return true }
    guard
      Shell.confirm(
        String(localized: "Remove \(TinyASR.name(language))?"),
        String(localized: "Its file is deleted from this Mac. You can download it again later."),
        action: String(localized: "Remove"))
    else { return false }
    deleteSpeechPack(folder: Self.directory.path, id: pack.id)
    objectWillChange.send()
    return true
  }
}
