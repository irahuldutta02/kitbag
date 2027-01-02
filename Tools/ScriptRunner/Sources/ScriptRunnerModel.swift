import AppKit
import KitbagCore
import SwiftUI

/// The terminal tabs of one script.
struct ScriptTabs {
  var sessions: [RunSession] = []
  var selected = 0

  var current: RunSession? { sessions.indices.contains(selected) ? sessions[selected] : nil }
  var nextNumber: Int { (sessions.map(\.number).max() ?? 0) + 1 }

  mutating func add(_ session: RunSession) {
    sessions.append(session)
    selected = sessions.count - 1
  }

  /// Removes a tab, keeping the same tab selected, or its neighbour if it was the one removed.
  mutating func remove(at index: Int) {
    sessions.remove(at: index)
    if selected > index || selected >= sessions.count { selected = max(0, selected - 1) }
  }
}

/// The scripts folder, the script being edited and the runs.
@MainActor
final class ScriptRunnerModel: ObservableObject {
  private static let folderKey = "kitbag.scripts.folder"
  private static let argumentsKey = "kitbag.scripts.arguments"

  @Published private(set) var folder: URL
  @Published private(set) var scripts: [ScriptFile] = []
  @Published private(set) var selected: ScriptFile?
  @Published var search = ""
  /// What's in the editor.
  @Published private(set) var text = ""
  /// Why the selected file can't be edited.
  @Published private(set) var loadError: String?
  @Published var notice: String?
  /// Changes when the editor must be rebuilt from `text` (another file, or the file changed on disk).
  @Published private(set) var revision = 0
  /// Terminal tabs, by script.
  @Published private(set) var tabs: [String: ScriptTabs] = [:]

  private let defaults: UserDefaults
  /// The file's contents as last read or written.
  private var savedText = ""
  private var autosave: Task<Void, Never>?
  private var resolvingConflict = false

  init(defaults: UserDefaults = .standard) {
    self.defaults = defaults
    folder = Self.savedFolder(defaults)
  }

  /// The scripts folder you chose, or ~/Scripts.
  static func savedFolder(_ defaults: UserDefaults = .standard) -> URL {
    if let path = defaults.string(forKey: folderKey) {
      return URL(fileURLWithPath: path, isDirectory: true)
    }
    return defaultFolder
  }

  /// A script picked in the launcher, opened by the next tab that shows.
  static var requested: ScriptFile.ID?

  static var defaultFolder: URL {
    FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent("Scripts", isDirectory: true)
  }

  var hasUnsavedChanges: Bool { loadError == nil && selected != nil && text != savedText }

  var filtered: [ScriptFile] {
    listFilter(scripts, search) { [$0.relativePath] }
  }

  /// The selected script's tabs and the one being shown.
  var currentTabs: ScriptTabs { selected.flatMap { tabs[$0.id] } ?? ScriptTabs() }
  var session: RunSession? { currentTabs.current }
  private var allSessions: [RunSession] { tabs.values.flatMap(\.sessions) }
  var runningCount: Int { allSessions.filter(\.running).count }
  func runningCount(_ script: ScriptFile) -> Int {
    tabs[script.id]?.sessions.filter(\.running).count ?? 0
  }

  // MARK: Folder

  /// Rereads the folder, and the open script if it changed elsewhere.
  func refresh() {
    // Another tab or Settings may have chosen a different folder. A tab with a script still running
    // keeps its folder until the script ends.
    let chosen = Self.savedFolder(defaults)
    if chosen.path != folder.path, runningCount == 0, save() {
      killAll()
      tabs = [:]
      folder = chosen
      notice = nil
      search = ""
      show(nil)
    }
    scripts = ScriptLibrary.scan(folder)
    if let current = selected {
      if let match = scripts.first(where: { $0.id == current.id }) {
        selected = match
        reloadIfChangedOnDisk()
      } else if !hasUnsavedChanges {
        show(scripts.first)
      }
    } else {
      show(scripts.first)
    }
    if let id = Self.requested, let script = scripts.first(where: { $0.id == id }) {
      Self.requested = nil
      select(script)
    }
  }

  func chooseFolder() {
    let panel = NSOpenPanel()
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.canCreateDirectories = true
    panel.directoryURL = folder
    panel.prompt = String(localized: "Use This Folder")
    panel.message = String(localized: "Choose the folder where you keep your scripts.")
    NSApp.activate(ignoringOtherApps: true)
    guard panel.runModal() == .OK, let url = panel.url else { return }
    setFolder(url)
  }

  func setFolder(_ url: URL) {
    guard save() else { return }
    if runningCount > 0,
      !Shell.confirm(
        String(localized: "Stop running scripts?"),
        String(localized: "Changing the folder stops the scripts that are running."),
        action: String(localized: "Stop and Change"))
    {
      return
    }
    killAll()
    tabs = [:]
    folder = url
    defaults.set(url.path, forKey: Self.folderKey)
    notice = nil
    search = ""
    show(nil)
    refresh()
  }

  /// Opens the scripts folder, creating it first if it isn't there yet.
  func revealFolder() {
    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    NSWorkspace.shared.open(folder)
  }

  func revealInFinder() {
    if let selected {
      NSWorkspace.shared.activateFileViewerSelecting([selected.url])
    } else {
      NSWorkspace.shared.open(folder)
    }
  }

  // MARK: Editing

  func select(_ script: ScriptFile) {
    guard script.id != selected?.id, save() else { return }
    show(script)
  }

  private func show(_ script: ScriptFile?) {
    autosave?.cancel()
    selected = script
    loadError = nil
    var contents = ""
    if let script {
      do { contents = try ScriptLibrary.read(script.url) } catch {
        loadError = error.localizedDescription
      }
    }
    savedText = contents
    text = contents
    revision += 1
  }

  /// Typing in the editor. Saved a moment after you pause.
  func edit(_ new: String) {
    guard loadError == nil, selected != nil, new != text else { return }
    text = new
    autosave?.cancel()
    autosave = Task { [weak self] in
      try? await Task.sleep(nanoseconds: 800_000_000)
      guard !Task.isCancelled else { return }
      self?.save()
    }
  }

  /// Writes the editor to the file. False if that didn't happen and the edits are still unsaved.
  @discardableResult
  func save() -> Bool {
    autosave?.cancel()
    guard hasUnsavedChanges, let script = selected else { return true }
    guard !resolvingConflict else { return false }
    if let disk = try? ScriptLibrary.read(script.url), disk != savedText, disk != text {
      resolvingConflict = true
      defer { resolvingConflict = false }
      if !Shell.confirm(
        String(localized: "\(script.name) changed outside Kitbag"),
        String(localized: "Replace the file with your version? Cancel loads the version on disk."),
        action: String(localized: "Replace"))
      {
        show(script)
        return false
      }
    }
    do {
      try ScriptLibrary.write(text, to: script.url)
      savedText = text
      notice = nil
      return true
    } catch {
      notice = String(localized: "Couldn't save: \(error.localizedDescription)")
      return false
    }
  }

  private func reloadIfChangedOnDisk() {
    guard let script = selected, !hasUnsavedChanges else { return }
    guard let disk = try? ScriptLibrary.read(script.url) else { return }
    if disk != savedText || loadError != nil { show(script) }
  }

  // MARK: Files

  func newScript() {
    guard save() else { return }
    let picker = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 260, height: 26))
    picker.addItems(withTitles: ScriptLanguage.allCases.map(\.title))
    let field = NSTextField(frame: NSRect(x: 0, y: 34, width: 260, height: 24))
    field.placeholderString = String(localized: "File name")
    let box = NSView(frame: NSRect(x: 0, y: 0, width: 260, height: 58))
    box.addSubview(field)
    box.addSubview(picker)
    guard let name = ask(String(localized: "New script"), accessory: box, field: field, action: String(localized: "Create"))
    else { return }
    let language = ScriptLanguage.allCases[max(0, picker.indexOfSelectedItem)]
    do {
      let url = try ScriptLibrary.create(name: name, language: language, in: folder)
      search = ""
      scripts = ScriptLibrary.scan(folder)
      show(scripts.first { $0.url.lastPathComponent == url.lastPathComponent && $0.subfolder.isEmpty })
      notice = nil
    } catch {
      notice = error.localizedDescription
    }
  }

  func rename(_ script: ScriptFile) {
    guard save() else { return }
    let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
    field.stringValue = script.name
    guard let typed = ask(String(localized: "Rename \(script.name)"), accessory: field, field: field, action: String(localized: "Rename")),
      !typed.isEmpty
    else { return }
    guard let name = ScriptLibrary.fileName(typed, language: script.language) else {
      notice = String(localized: "That name can't be used for a file.")
      return
    }
    // "foo" for foo.py is the same file: the extension is added before comparing.
    guard name != script.url.lastPathComponent else { return }
    let target = script.url.deletingLastPathComponent().appendingPathComponent(name)
    do {
      try FileManager.default.moveItem(at: script.url, to: target)
    } catch {
      notice = error.localizedDescription
      return
    }
    // The tabs and the arguments follow the file.
    tabs[target.path] = tabs.removeValue(forKey: script.id)
    setArguments(arguments(for: script.id), for: target.path)
    setArguments("", for: script.id)
    let wasSelected = selected?.id == script.id
    scripts = ScriptLibrary.scan(folder)
    if wasSelected { show(scripts.first { $0.id == target.path }) }
    notice = nil
  }

  func delete(_ script: ScriptFile) {
    guard
      Shell.confirm(
        String(localized: "Move \(script.name) to the Trash?"),
        runningCount(script) > 0
          ? String(localized: "The script is running and will be stopped.") : "",
        action: String(localized: "Move to Trash"))
    else { return }
    do {
      try FileManager.default.trashItem(at: script.url, resultingItemURL: nil)
    } catch {
      notice = error.localizedDescription
      return
    }
    tabs.removeValue(forKey: script.id)?.sessions.forEach { $0.kill() }
    setArguments("", for: script.id)
    if selected?.id == script.id { show(nil) }
    refresh()
  }

  private func ask(_ title: String, accessory: NSView, field: NSTextField, action: String) -> String? {
    let alert = NSAlert()
    alert.messageText = title
    alert.accessoryView = accessory
    alert.addButton(withTitle: action)
    alert.addButton(withTitle: String(localized: "Cancel"))
    alert.window.initialFirstResponder = field
    NSApp.activate(ignoringOtherApps: true)
    return alert.runModal() == .alertFirstButtonReturn ? field.stringValue : nil
  }

  // MARK: Arguments

  func arguments(for id: String) -> String {
    (defaults.dictionary(forKey: Self.argumentsKey) as? [String: String])?[id] ?? ""
  }

  func setArguments(_ value: String, for id: String) {
    var all = (defaults.dictionary(forKey: Self.argumentsKey) as? [String: String]) ?? [:]
    all[id] = value.isEmpty ? nil : value
    defaults.set(all, forKey: Self.argumentsKey)
    objectWillChange.send()
  }

  // MARK: Running

  /// Saves, then runs the selected script in the shown tab, replacing its finished output. Does
  /// nothing while that tab is busy.
  func run() {
    guard session?.finished != false else { return }
    start(inNewTab: false)
  }

  /// Saves, then starts another run in its own tab, alongside any that are running.
  func runInNewTab() { start(inNewTab: true) }

  private func start(inNewTab: Bool) {
    guard let script = selected, save() else { return }
    var open = tabs[script.id] ?? ScriptTabs()
    let replaced = inNewTab ? nil : open.current
    // If the file couldn't be shown in the editor, it can still be run.
    let source = loadError == nil ? text : ""
    let session = RunSession(
      plan: planScript(
        script: script.url.path, interpreter: script.language.interpreter, source: source,
        arguments: arguments(for: script.id)),
      number: replaced?.number ?? open.nextNumber)
    session.onChange = { [weak self] in self?.objectWillChange.send() }
    if replaced == nil { open.add(session) } else { open.sessions[open.selected] = session }
    tabs[script.id] = open
    Diagnostics.event("script.run", script.language.rawValue)
  }

  func stopSelected() { session?.stop() }
  func stopAll() { allSessions.filter(\.running).forEach { $0.stop() } }

  func selectTab(_ index: Int) {
    guard let script = selected, tabs[script.id]?.sessions.indices.contains(index) == true else {
      return
    }
    tabs[script.id]?.selected = index
  }

  /// Closes a tab of the selected script, asking first if its script is still running.
  func closeTab(_ session: RunSession) {
    guard let script = selected else { return }
    if session.running,
      !Shell.confirm(
        String(localized: "Close this tab?"),
        String(localized: "The script running in it will be stopped."),
        action: String(localized: "Close Tab"))
    {
      return
    }
    // Looked up after the dialog, which lets other events change the tabs.
    guard let index = tabs[script.id]?.sessions.firstIndex(where: { $0 === session }) else { return }
    session.kill()
    tabs[script.id]?.remove(at: index)
  }

  private func killAll() { allSessions.forEach { $0.kill() } }

  func shutDown() {
    save()
    killAll()
    tabs = [:]
  }
}
