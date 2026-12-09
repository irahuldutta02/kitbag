import AppKit
import UniformTypeIdentifiers

/// Your snippets, kept in `Application Support/Kitbag/snippets.json`. Shared, so Import, Export and
/// Backup work whether or not expanding is switched on.
@MainActor
final class SnippetStore: ObservableObject {
  static let shared = SnippetStore()

  @Published private(set) var snippets: [Snippet] = []
  /// The result of the last import, export or save, shown under the list.
  @Published var message: String?
  /// The saved file exists but can't be read: don't write over it.
  private var damaged = false
  private let url: URL

  init(url: URL? = nil) {
    self.url =
      url
      ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
      .appendingPathComponent("Kitbag/snippets.json")
    // No file yet is normal. A file that exists but can't be read is damaged: never write over it.
    guard FileManager.default.fileExists(atPath: self.url.path) else { return }
    do { snippets = try Snippet.read(try Data(contentsOf: self.url)) } catch {
      damaged = true
      message = String(localized: "Your saved snippets couldn't be read. They are left untouched.")
    }
  }

  /// True while the saved file couldn't be read; changes are refused so it isn't overwritten.
  var isDamaged: Bool { damaged }

  private func refuseWhileDamaged() -> Bool {
    guard damaged else { return false }
    message = String(localized: "Your saved snippets couldn't be read, so changes can't be saved. The file is left untouched.")
    return true
  }

  func json() throws -> Data { try Snippet.json(snippets) }

  /// True if another snippet already uses the keyword.
  func isTaken(_ keyword: String, except: UUID?) -> Bool {
    !keyword.isEmpty && snippets.contains { $0.id != except && $0.keyword == keyword }
  }

  func upsert(_ s: Snippet) {
    guard !refuseWhileDamaged() else { return }
    if let i = snippets.firstIndex(where: { $0.id == s.id }) {
      snippets[i] = s
    } else {
      snippets.insert(s, at: 0)
    }
    save()
  }

  func delete(_ id: UUID) {
    guard !refuseWhileDamaged() else { return }
    snippets.removeAll { $0.id == id }
    save()
  }

  /// Adds snippets from another file. One with a keyword you already have replaces yours when
  /// `replacing` (an import), and is left out otherwise (restoring a backup).
  @discardableResult
  func merge(_ other: [Snippet], replacing: Bool) -> (added: Int, updated: Int) {
    guard !refuseWhileDamaged() else { return (0, 0) }
    var added = 0
    var updated = 0
    for incoming in other {
      let existing = snippets.firstIndex {
        incoming.keyword.isEmpty
          ? $0.keyword.isEmpty && $0.text == incoming.text : $0.keyword == incoming.keyword
      }
      guard let i = existing else {
        snippets.append(incoming)
        added += 1
        continue
      }
      var same = incoming
      same.id = snippets[i].id
      guard replacing, same != snippets[i] else { continue }
      snippets[i] = same
      updated += 1
    }
    save()
    return (added, updated)
  }

  private func save() {
    guard !damaged else { return }
    do {
      try FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      try json().write(to: url, options: .atomic)
      try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    } catch {
      message = error.localizedDescription
    }
  }

  // MARK: Import and export

  func importFile(_ url: URL) {
    guard !refuseWhileDamaged() else { return }
    do {
      let result = merge(try Snippet.read(try Data(contentsOf: url)), replacing: true)
      message = String(localized: "Imported \(result.added) new, \(result.updated) updated.")
    } catch {
      message = error.localizedDescription
    }
  }

  func chooseImport() {
    let panel = NSOpenPanel()
    panel.title = String(localized: "Import snippets")
    panel.allowedContentTypes = [.json]
    NSApp.activate(ignoringOtherApps: true)
    if panel.runModal() == .OK, let url = panel.url { importFile(url) }
  }

  func chooseExport() {
    let panel = NSSavePanel()
    panel.title = String(localized: "Export snippets")
    panel.nameFieldStringValue = "Kitbag Snippets.json"
    panel.allowedContentTypes = [.json]
    NSApp.activate(ignoringOtherApps: true)
    guard panel.runModal() == .OK, let url = panel.url else { return }
    do {
      try json().write(to: url, options: .atomic)
      message = String(localized: "Exported \(snippets.count) snippets.")
    } catch {
      message = error.localizedDescription
    }
  }
}
