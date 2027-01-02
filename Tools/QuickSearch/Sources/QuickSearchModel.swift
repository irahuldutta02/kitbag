import AppKit
import Carbon.HIToolbox
import KitbagCore
import SwiftUI

/// Something that can be done with a result, by its key or by clicking it.
struct HitAction: Identifiable {
  enum Role { case normal, start, stop }
  let title: String
  let key: String
  var role = Role.normal
  let run: @MainActor () -> Void
  var id: String { key }
}

/// What the search box shows, and what happens to what is picked. Finding and ranking is Rust's
/// `Launcher`; this keeps it supplied and carries out the choice.
@MainActor
final class QuickSearchModel: ObservableObject {
  static let defaultShortcut = KeyShortcut(
    keyCode: UInt32(kVK_Space), modifiers: UInt32(cmdKey), label: "Space")
  private static let shortcutPrefix = "kitbag.search.shortcut"
  private static let filesKey = "kitbag.search.files"
  private static let foldersKey = "kitbag.search.folders"
  private nonisolated static let maxFiles: UInt32 = 300_000
  /// How old the lists of apps and files may get before they are read again.
  private static let staleAfter: TimeInterval = 300

  @Published var query = "" { didSet { if query != oldValue { search() } } }
  @Published private(set) var hits: [LauncherHit] = []
  @Published var selection = 0
  /// Counts arrow-key moves, so only those scroll the list (not the pointer).
  @Published private(set) var keyboardMoves = 0
  /// What Kitbag's own apps are doing, by result.
  @Published private(set) var activities: [String: ToolActivity] = [:]
  /// The paths of the apps that are open.
  @Published private(set) var openApps: Set<String> = []
  /// While ⌘ is down, the rows show their numbers.
  @Published var showsNumbers = false
  /// Called after the results changed, so the window can fit them.
  var onResults: (() -> Void)?

  /// `nil` when turned off.
  @Published private(set) var shortcut: KeyShortcut?
  /// False if another app already owns the shortcut.
  @Published private(set) var shortcutWorks = true
  @Published private(set) var links: [QuickLink]
  @Published private(set) var fileCount: Int?
  @Published private(set) var folders: [String]
  @Published var searchesFiles: Bool {
    didSet {
      defaults.set(searchesFiles, forKey: Self.filesKey)
      refreshIndex(force: true)
    }
  }

  var switches: [ToolSwitch] = []
  private let launcher: Launcher
  private let source: @MainActor () -> SearchSource
  private let defaults: UserDefaults
  private let hotKey = GlobalHotKey()
  private let windows = WindowMover()
  private let guide = AccessibilityGuide()
  private lazy var panel = QuickSearchPanel(model: self)
  private var items: [String: SearchItem] = [:]
  /// What can be done with what is selected and open in the Finder, when that is the app in front.
  private var folderItems: [SearchItem] = []
  private var askingFinder: Task<Void, Never>?
  private var statusTimer: Timer?
  private var settingsLoaded = false
  /// Where the pointer was when the results changed. Rows appearing under a still pointer aren't picked.
  private var restingPointer = NSPoint.zero
  private var indexedAt = Date.distantPast
  private var indexing: Task<Void, Never>?

  nonisolated static var defaultStore: URL {
    FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
      .appendingPathComponent("Kitbag/launcher.json")
  }

  init(
    source: @escaping @MainActor () -> SearchSource, store: URL = QuickSearchModel.defaultStore,
    defaults: UserDefaults = .standard
  ) {
    self.source = source
    self.defaults = defaults
    launcher = Launcher(store: store.path)
    links = launcher.links()
    searchesFiles = defaults.object(forKey: Self.filesKey) as? Bool ?? true
    folders =
      defaults.stringArray(forKey: Self.foldersKey)
      ?? ["Desktop", "Documents", "Downloads"].map { NSHomeDirectory() + "/" + $0 }
    shortcut = KeyShortcut.load(from: defaults, prefix: Self.shortcutPrefix, default: Self.defaultShortcut)
  }

  // MARK: Lifecycle

  func start() {
    hotKey.onPress = { [weak self] in self?.panel.toggle() }
    registerShortcut()
    refreshIndex(force: true)
  }

  func stop() {
    hotKey.unregister()
    indexing?.cancel()
    panel.teardown()
    guide.close()
  }

  /// Fresh contents for a launcher that is about to show.
  func prepare() {
    reloadItems()
    refreshIndex(force: false)
    query = ""
    showsNumbers = false
    search()
    askFinder()
    statusTimer?.invalidate()
    statusTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated { self?.refreshStatus() }
    }
  }

  /// The Finder takes a moment to answer, so its folder joins once the launcher is open.
  private func askFinder() {
    askingFinder?.cancel()
    guard NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.apple.finder" else { return }
    askingFinder = Task { [weak self] in
      async let open = Task.detached(priority: .userInitiated) { finderFolder() }.value
      async let chosen = Task.detached(priority: .userInitiated) { finderSelection() }.value
      let (folder, files) = await (open, chosen)
      guard let self, !Task.isCancelled, panel.isShown else { return }
      show(folder: folder, selected: files)
    }
  }

  func show(folder: String?, selected: [String] = []) {
    folderItems = ShareSelection.items(files: selected, report: Self.report)
    if let folder { folderItems += FolderApps.items(folder: folder, report: Self.report) }
    guard !folderItems.isEmpty else { return }
    reloadItems()
    if selection == 0 { search() }  // otherwise you are already picking something
  }

  /// Whether there is anything below the search box.
  var showsResults: Bool { !hits.isEmpty || !query.trimmingCharacters(in: .whitespaces).isEmpty }

  func reloadItems() {
    let offered = source()
    let all = folderItems + commands(menuTabs: offered.menuTabs) + offered.items
    items = Dictionary(all.map { ($0.info.id, $0) }, uniquingKeysWith: { first, _ in first })
    launcher.setItems(items: all.map(\.info))
  }

  /// Nothing is kept in memory for a closed launcher but the index itself.
  func closed() {
    statusTimer?.invalidate()
    statusTimer = nil
    askingFinder?.cancel()
    folderItems = []
    query = ""
    hits = []
    items = [:]
    launcher.setItems(items: [])
  }

  func search() {
    if query.trimmingCharacters(in: .whitespaces).isEmpty {
      // Nothing is suggested before you type, except for what you can do where you are in the Finder.
      hits = folderItems.map {
        LauncherHit(
          id: $0.info.id, title: $0.info.title, subtitle: $0.info.subtitle, kind: $0.info.kind, target: nil,
          icon: Self.appIcon($0.info.id))
      }
    } else {
      hits = launcher.search(query: query, limit: 30, now: Date().timeIntervalSince1970)
      for i in hits.indices { if let app = Self.appIcon(hits[i].id) { hits[i].icon = app } }
    }
    selection = 0
    restingPointer = NSEvent.mouseLocation
    refreshStatus()
    onResults?()
  }

  /// The app whose icon a row wears, for rows that hand something to another app.
  private static func appIcon(_ id: String) -> String? { FolderApps.appPath(id) ?? ShareSelection.appPath(id) }

  /// Only publishes what changed, so an open but idle launcher isn't drawn again every second.
  func refreshStatus() {
    guard !hits.isEmpty else { return }
    var now: [String: ToolActivity] = [:]
    for hit in hits { if let toggle = service(hit)?.toggle { now[hit.id] = toggle.activity() } }
    if now != activities { activities = now }
    let open = Set(NSWorkspace.shared.runningApplications.compactMap { $0.bundleURL?.path })
    if open != openApps { openApps = open }
  }

  private func refreshIndex(force: Bool) {
    guard force || Date().timeIntervalSince(indexedAt) > Self.staleAfter else { return }
    indexedAt = Date()
    let launcher = launcher
    let roots = searchesFiles ? folders : []
    let previous = indexing
    let languages = settingsLoaded ? nil : Locale.preferredLanguages
    settingsLoaded = true
    indexing = Task { [weak self] in
      await previous?.value
      let count = await Task.detached(priority: .utility) {
        _ = launcher.refreshApps()
        if let languages { _ = launcher.loadSettings(languages: languages) }
        return Int(launcher.indexFiles(roots: roots, limit: Self.maxFiles))
      }.value
      guard let self, !Task.isCancelled else { return }
      fileCount = searchesFiles ? count : nil
      if panel.isShown, !query.isEmpty, selection == 0 { search() }
    }
  }

  // MARK: Settings

  private func registerShortcut() {
    guard let s = shortcut else {
      hotKey.unregister()
      shortcutWorks = true
      return
    }
    shortcutWorks = hotKey.register(keyCode: s.keyCode, modifiers: s.modifiers)
  }

  /// Keeps the old shortcut and returns false if another app owns the new one.
  func setShortcut(_ new: KeyShortcut?) -> Bool {
    if let new, !hotKey.register(keyCode: new.keyCode, modifiers: new.modifiers) {
      registerShortcut()
      return false
    }
    shortcut = new
    KeyShortcut.save(new, to: defaults, prefix: Self.shortcutPrefix)
    registerShortcut()
    return true
  }

  /// While a new shortcut is being typed, the current one must not fire.
  func pauseShortcut(_ pause: Bool) { pause ? hotKey.unregister() : registerShortcut() }

  /// macOS gives ⌘Space to Spotlight first, whatever other apps ask for.
  var spotlightHasShortcut: Bool {
    guard shortcut == Self.defaultShortcut else { return false }
    let keys = UserDefaults(suiteName: "com.apple.symbolichotkeys")?.dictionary(forKey: "AppleSymbolicHotKeys")
    return (keys?["64"] as? [String: Any])?["enabled"] as? Bool ?? true
  }

  func setLinks(_ new: [QuickLink]) {
    links = new
    launcher.setLinks(links: new)
  }

  func addFolder() {
    let chooser = NSOpenPanel()
    chooser.canChooseDirectories = true
    chooser.canChooseFiles = false
    chooser.allowsMultipleSelection = true
    NSApp.activate(ignoringOtherApps: true)
    guard chooser.runModal() == .OK else { return }
    setFolders(folders + chooser.urls.map(\.path).filter { !folders.contains($0) })
  }

  func setFolders(_ new: [String]) {
    folders = new
    defaults.set(new, forKey: Self.foldersKey)
    refreshIndex(force: true)
  }

  // MARK: Choosing

  var selected: LauncherHit? { hits.indices.contains(selection) ? hits[selection] : nil }

  func move(_ step: Int) {
    guard !hits.isEmpty else { return }
    selection = (selection + step + hits.count) % hits.count
    keyboardMoves += 1
  }

  func hover(_ index: Int) {
    if NSEvent.mouseLocation != restingPointer { selection = index }
  }

  func symbol(for hit: LauncherHit) -> String {
    switch hit.kind {
    case .answer: "equal"
    case .link: "link"
    case .webSearch: "globe"
    case .setting: "battery.100percent"  // the only settings page without an icon
    default: items[hit.id]?.symbol ?? "circle"
    }
  }

  func tint(for hit: LauncherHit) -> Color {
    if let tint = items[hit.id]?.tint { return tint }
    return switch hit.kind {
    case .answer: .orange
    case .script: .indigo
    case .snippet: .teal
    case .clipboard: .cyan
    case .link, .webSearch: .blue
    case .setting: .green
    default: .gray
    }
  }

  /// What kind of thing it is, at the end of its row.
  func kindName(_ hit: LauncherHit) -> String {
    switch hit.kind {
    case .answer: ""
    case .app: String(localized: "Application")
    case .command:
      hit.id.hasPrefix("window:")
        ? String(localized: "Window") : hit.id.hasPrefix("system:")
          ? String(localized: "System") : hit.id.hasPrefix(FolderApps.prefix) ? String(localized: "Finder Folder")
            : hit.id.hasPrefix(ShareSelection.prefix) ? String(localized: "Finder Selection") : "Kitbag"
    case .setting: String(localized: "System Settings")
    case .script: String(localized: "Script")
    case .snippet: String(localized: "Snippet")
    case .file: String(localized: "File")
    case .folder: String(localized: "Folder")
    case .clipboard: String(localized: "Clipboard")
    case .link, .webSearch: String(localized: "Web")
    }
  }

  // MARK: Actions

  /// The Kitbag app behind a result, if it is one that runs in the background.
  private func service(_ hit: LauncherHit) -> (app: LauncherEntry, toggle: ToolSwitch)? {
    guard hit.kind == .command, hit.id.hasPrefix("kitbag:") else { return nil }
    let id = hit.id.dropFirst("kitbag:".count)
    guard let app = LauncherLayout.catalog.first(where: { $0.id == id }), app.service || app.alwaysOn,
      let toggle = switches.first(where: { $0.id == id })
    else { return nil }
    return (app, toggle)
  }

  /// Everything a result offers. The first is what Return does.
  func actions(for hit: LauncherHit) -> [HitAction] {
    let open = HitAction(title: actionName(for: hit), key: "↵") { [weak self] in self?.open(hit) }
    if let (app, toggle) = service(hit) {
      var out: [HitAction] = app.isSwitch ? [] : [open]
      let key = app.isSwitch ? "↵" : "⌘↵"
      if activities[hit.id]?.isRunning == true {
        if !app.alwaysOn {
          out.append(HitAction(title: String(localized: "Stop"), key: key, role: .stop) { [weak self] in self?.stay(hit, toggle.stop) })
        }
      } else if app.isSwitch || app.canStart {
        out.append(HitAction(title: String(localized: "Start"), key: key, role: .start) { [weak self] in self?.stay(hit, toggle.start) })
      }
      if app.hasSettings {
        out.append(
          HitAction(title: String(localized: "Settings"), key: "⌘⇧,") { [weak self] in
            self?.panel.close()
            NotificationCenter.default.post(name: .kitbagOpenSettings, object: app.id)
          })
      }
      return out
    }
    guard [.app, .file, .folder].contains(hit.kind), let path = hit.target else { return [open] }
    var out = [open, HitAction(title: String(localized: "Show in Finder"), key: "⌘↵") { [weak self] in self?.reveal(hit) }]
    guard hit.kind == .app else { return out }
    if openApps.contains(path), path != Bundle.main.bundlePath {
      out.append(
        HitAction(title: String(localized: "Quit"), key: "⌘Q", role: .stop) { [weak self] in
          self?.stay(hit) {
            NSWorkspace.shared.runningApplications.filter { $0.bundleURL?.path == path }.forEach { $0.terminate() }
          }
        })
    }
    if !path.hasPrefix("/System/"), path != Bundle.main.bundlePath {
      out.append(
        HitAction(title: String(localized: "Uninstall…"), key: "⌘U") { [weak self] in
          self?.panel.close()
          UninstallRequest.shared.appPath = path
          NotificationCenter.default.post(name: .kitbagOpenPopup, object: "uninstaller")
        })
    }
    return out
  }

  /// Runs the action with this key. False if the picked result has none.
  func perform(_ key: String) -> Bool {
    guard let action = selected.flatMap({ actions(for: $0).first { $0.key == key } }) else { return false }
    action.run()
    return true
  }

  /// Starts or stops something with the launcher still open, so the result can be seen.
  private func stay(_ hit: LauncherHit, _ action: () -> Void) {
    launcher.recordUse(id: hit.id, now: Date().timeIntervalSince1970)
    action()
    refreshStatus()
    for delay in [0.15, 0.5] {
      DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.refreshStatus() }
    }
  }

  /// What Return does with a result, for the footer.
  func actionName(for hit: LauncherHit) -> String {
    switch hit.kind {
    case .answer: String(localized: "Copy")
    case .clipboard: String(localized: "Paste")
    case .snippet: String(localized: "Insert")
    case .command where hit.id == ShareSelection.id: String(localized: "Share")
    case .command where hit.id == ShareSelection.blipID: String(localized: "Send")
    case .command: hit.id.hasPrefix("kitbag:") || hit.id.hasPrefix(FolderApps.prefix) ? String(localized: "Open") : String(localized: "Run")
    case .webSearch, .link: String(localized: "Search")
    default: String(localized: "Open")
    }
  }

  func open(_ hit: LauncherHit) {
    let item = items[hit.id]  // closing lets go of the items
    panel.close()
    // Answers and searches are different every time; clipboard items go away.
    if ![.answer, .webSearch, .link, .clipboard].contains(hit.kind) {
      launcher.recordUse(id: hit.id, now: Date().timeIntervalSince1970)
    }
    switch hit.kind {
    case .app:
      guard let path = hit.target else { return }
      let config = NSWorkspace.OpenConfiguration()
      NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: path), configuration: config) { _, error in
        guard let error else { return }
        let message = error.localizedDescription
        Task { @MainActor in Self.report(message) }
      }
    case .file, .folder:
      guard let path = hit.target else { return }
      if !NSWorkspace.shared.open(URL(fileURLWithPath: path)) { Self.report(String(localized: "“\(hit.title)” couldn't be opened.")) }
    case .link, .webSearch, .setting:
      if let url = hit.target.flatMap(URL.init(string:)) { NSWorkspace.shared.open(url) }
    case .answer: copy(hit)
    default: item?.run()
    }
  }

  func reveal(_ hit: LauncherHit) {
    guard [.app, .file, .folder].contains(hit.kind), let path = hit.target else { return }
    panel.close()
    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
  }

  /// The path, address or answer; otherwise the name.
  func copy(_ hit: LauncherHit) {
    panel.close()
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(hit.target ?? hit.title, forType: .string)
  }

  func showPanel() { panel.show() }

  private static func report(_ message: String) {
    let alert = NSAlert()
    alert.messageText = String(localized: "That didn't work")
    alert.informativeText = message
    NSApp.activate(ignoringOtherApps: true)
    alert.runModal()
  }

  // MARK: Commands

  private func commands(menuTabs: [String]) -> [SearchItem] {
    Commands.all(menuTabs: menuTabs, switches: switches, move: { [weak self] in self?.moveWindow($0) }, run: Self.run)
  }

  private func moveWindow(_ place: WindowPlace) {
    guard AXIsProcessTrusted() else { return guide.begin(onGranted: {}) }
    if !windows.move(place) { NSSound.beep() }  // no window in front, or one that can't be moved
  }

  private static func run(_ action: SystemAction) {
    Task {
      do {
        try await Task.detached { try backend { try runSystemAction(action: action) } }.value
      } catch { report(error.localizedDescription) }
    }
  }
}
