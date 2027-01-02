import Foundation
import KitbagCore

/// The languages TinyASR can be used for. Its model files are looked after in Rust (speech.rs).
enum TinyASR {
  #if canImport(CTinyASR)
  static let isBuiltIn = true
  #else
  static let isBuiltIn = false
  #endif

  /// The model file for a language.
  static func pack(for language: String) -> SpeechPack? { speechPack(language: language) }

  static func name(_ language: String) -> String { languages.first { $0.id == language }?.name ?? language }

  static let languages: [(id: String, name: String)] = Set(speechPacks().flatMap(\.languages))
    .map { (id: $0, name: Locale.current.localizedString(forLanguageCode: $0) ?? $0) }
    .sorted { $0.name.localizedCompare($1.name) == .orderedAscending }

  static func defaultLanguage(_ locale: Locale = .current) -> String {
    let code = locale.language.languageCode?.identifier ?? "en"
    return pack(for: code) == nil ? "en" : code
  }
}
