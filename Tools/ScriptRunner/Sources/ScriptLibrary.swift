import Foundation

enum ScriptLanguage: String, CaseIterable, Identifiable {
  case python, javascript

  var id: String { rawValue }
  var title: String { self == .python ? "Python" : "JavaScript" }
  var interpreter: String { self == .python ? "python3" : "node" }
  var fileExtension: String { self == .python ? "py" : "js" }
  var indent: String { self == .python ? "    " : "  " }

  init?(fileExtension: String) {
    switch fileExtension.lowercased() {
    case "py", "pyw": self = .python
    case "js", "mjs", "cjs": self = .javascript
    default: return nil
    }
  }

  var template: String {
    switch self {
    case .python:
      return """
        #!/usr/bin/env python3

        name = input("Your name: ")
        print(f"Hello, {name}!")

        """
    case .javascript:
      return """
        #!/usr/bin/env node
        const readline = require("node:readline/promises");

        async function main() {
          const rl = readline.createInterface({ input: process.stdin, output: process.stdout });
          const name = await rl.question("Your name: ");
          console.log(`Hello, ${name}!`);
          rl.close();
        }

        main();

        """
    }
  }
}

struct ScriptFile: Identifiable, Hashable {
  let url: URL
  /// Path inside the scripts folder, e.g. "tools/rename.py".
  let relativePath: String
  let language: ScriptLanguage

  var id: String { url.path }
  var name: String { url.lastPathComponent }
  var subfolder: String { (relativePath as NSString).deletingLastPathComponent }
}

/// The files in the scripts folder.
enum ScriptLibrary {
  struct Failure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
  }

  /// Dependency and cache folders: their files aren't scripts you wrote.
  static let skippedFolders: Set<String> = [
    "node_modules", "venv", "env", "__pycache__", "site-packages", "Library",
  ]
  static let maxDepth = 4
  static let maxScripts = 500
  static let maxFileSize = 2_000_000

  /// The scripts and their paths inside the folder, for a backup.
  static func export(_ folder: URL) throws -> Data {
    var files: [String: Data] = [:]
    for script in scan(folder) {
      if let data = try? Data(contentsOf: script.url), data.count <= maxFileSize {
        files[script.relativePath] = data
      }
    }
    return try PropertyListEncoder().encode(files)
  }

  /// Writes back the scripts that aren't there; existing files are never changed. If the folder
  /// can't be made (it came from another Mac), ~/Scripts is used. Returns how many were written.
  @MainActor static func restore(_ data: Data, to folder: URL) throws -> Int {
    let files = try PropertyListDecoder().decode([String: Data].self, from: data)
    guard !files.isEmpty else { return 0 }
    let fm = FileManager.default
    var root = folder
    if (try? fm.createDirectory(at: root, withIntermediateDirectories: true)) == nil {
      root = ScriptRunnerModel.defaultFolder
    }
    var written = 0
    for (path, contents) in files {
      let parts = path.split(separator: "/")
      // Only script files, and never outside the folder.
      guard !path.hasPrefix("/"), !parts.contains(".."),
        ScriptLanguage(fileExtension: (path as NSString).pathExtension) != nil
      else { continue }
      let target = root.appendingPathComponent(path)
      guard !fm.fileExists(atPath: target.path) else { continue }
      try fm.createDirectory(
        at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
      try contents.write(to: target)
      written += 1
    }
    return written
  }

  /// Every Python and JavaScript file in `folder` and its subfolders, sorted by path. Limited in
  /// depth and number, so choosing a huge folder by mistake stays quick.
  static func scan(_ folder: URL) -> [ScriptFile] {
    let fm = FileManager.default
    var found: [ScriptFile] = []
    var visited = 0
    var queue: [(url: URL, relative: String, depth: Int)] = [(folder, "", 0)]
    while !queue.isEmpty, found.count < maxScripts, visited < 20_000 {
      let dir = queue.removeFirst()
      let names = (try? fm.contentsOfDirectory(atPath: dir.url.path)) ?? []
      for name in names.sorted() where !name.hasPrefix(".") {
        visited += 1
        let url = dir.url.appendingPathComponent(name)
        let relative = dir.relative.isEmpty ? name : dir.relative + "/" + name
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDirectory) else { continue }
        if isDirectory.boolValue {
          // Linked folders aren't followed, so a link back to a parent can't loop.
          let isLink = (try? fm.destinationOfSymbolicLink(atPath: url.path)) != nil
          if !isLink, dir.depth < maxDepth, !skippedFolders.contains(name) {
            queue.append((url, relative, dir.depth + 1))
          }
        } else if let language = ScriptLanguage(fileExtension: url.pathExtension),
          found.count < maxScripts
        {
          found.append(ScriptFile(url: url, relativePath: relative, language: language))
        }
      }
    }
    return found.sorted {
      $0.relativePath.localizedStandardCompare($1.relativePath) == .orderedAscending
    }
  }

  static func read(_ url: URL) throws -> String {
    let size = (try? url.resolvingSymlinksInPath().resourceValues(forKeys: [.fileSizeKey]))?.fileSize
    if let size, size > maxFileSize {
      throw Failure(message: String(localized: "This file is too large to edit here."))
    }
    let data = try Data(contentsOf: url)
    // Anything that isn't UTF-8 would be damaged by saving it back.
    guard let text = String(data: data, encoding: .utf8) else {
      throw Failure(message: String(localized: "This file isn't UTF-8 text, so it can't be edited here."))
    }
    return text
  }

  /// Saves in place: a linked file stays a link and an executable script stays executable.
  static func write(_ text: String, to url: URL) throws {
    let target = url.resolvingSymlinksInPath()
    let fm = FileManager.default
    let permissions = (try? fm.attributesOfItem(atPath: target.path))?[.posixPermissions]
    try Data(text.utf8).write(to: target, options: .atomic)
    if let permissions {
      try fm.setAttributes([.posixPermissions: permissions], ofItemAtPath: target.path)
    }
  }

  /// A usable file name for a new or renamed script. Adds the language's extension when the typed
  /// name has no script extension; nil if the name can't be used.
  static func fileName(_ typed: String, language: ScriptLanguage) -> String? {
    let name = typed.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !name.isEmpty, !name.hasPrefix("."), !name.contains("/"), !name.contains(":") else {
      return nil
    }
    if ScriptLanguage(fileExtension: (name as NSString).pathExtension) != nil { return name }
    return name + "." + language.fileExtension
  }

  static func create(name: String, language: ScriptLanguage, in folder: URL) throws -> URL {
    guard let file = fileName(name, language: language) else {
      throw Failure(message: String(localized: "That name can't be used for a file."))
    }
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let url = folder.appendingPathComponent(file)
    guard !FileManager.default.fileExists(atPath: url.path) else {
      throw Failure(message: String(localized: "A file named \(file) already exists."))
    }
    let chosen = ScriptLanguage(fileExtension: url.pathExtension) ?? language
    try Data(chosen.template.utf8).write(to: url, options: .withoutOverwriting)
    return url
  }
}
