import Foundation
import KitbagCore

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

  /// Every Python and JavaScript file in `folder` and its subfolders, sorted by path.
  static func scan(_ folder: URL) -> [ScriptFile] {
    scanScripts(folder: folder.path).compactMap { path in
      let url = folder.appendingPathComponent(path)
      return ScriptLanguage(fileExtension: url.pathExtension).map {
        ScriptFile(url: url, relativePath: path, language: $0)
      }
    }
  }

  static func read(_ url: URL) throws -> String { try backend { try readScript(path: url.path) } }

  /// Saves in place: a linked file stays a link and an executable script stays executable.
  static func write(_ text: String, to url: URL) throws { try backend { try writeScript(path: url.path, text: text) } }

  /// A usable file name for a new or renamed script; nil if the name can't be used.
  static func fileName(_ typed: String, language: ScriptLanguage) -> String? {
    scriptFileName(typed: typed, extension: language.fileExtension)
  }

  static func create(name: String, language: ScriptLanguage, in folder: URL) throws -> URL {
    guard let file = fileName(name, language: language) else {
      throw Failure(message: String(localized: "That name can't be used for a file."))
    }
    let url = folder.appendingPathComponent(file)
    let chosen = ScriptLanguage(fileExtension: url.pathExtension) ?? language
    try backend { try createScript(path: url.path, text: chosen.template) }
    return url
  }
}
