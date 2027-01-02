import AppKit
import Combine
import KitbagCore

@MainActor
final class UninstallerModel: ObservableObject {
  enum Order { case name, size }

  @Published private(set) var apps: [InstalledApp] = []
  @Published private(set) var sizes: [String: UInt64] = [:]
  @Published private(set) var loading = true
  @Published var query = ""
  @Published var order = Order.name
  @Published private(set) var selected: InstalledApp?
  /// What belongs to the selected app; `nil` while looking.
  @Published private(set) var files: [AppFile]?
  @Published var chosen: Set<String> = []
  @Published private(set) var removing = false
  @Published var notice: String?
  /// macOS kept some of the app's folders, which Full Disk Access would let Kitbag move.
  @Published private(set) var needsDiskAccess = false
  @Published private(set) var removed: String?

  private let home: String
  private var request: AnyCancellable?
  private var sizing: Task<Void, Never>?
  private var looking: Task<Void, Never>?

  init(home: String = NSHomeDirectory(), load: Bool = true) {
    self.home = home
    guard load else { return }
    reload()
    request = UninstallRequest.shared.$appPath.compactMap { $0 }.sink { [weak self] path in
      // After the value is stored, so that clearing it sticks.
      Task { @MainActor in
        UninstallRequest.shared.appPath = nil
        self?.open(path: path)
      }
    }
  }

  deinit {
    sizing?.cancel()
    looking?.cancel()
  }

  // MARK: The list

  var shown: [InstalledApp] {
    let found = listFilter(apps, query) { [$0.name] }
    return order == .name ? found : found.sorted { sizes[$0.path] ?? 0 > sizes[$1.path] ?? 0 }
  }

  private func reload() {
    let home = home
    sizing?.cancel()
    sizing = Task { [weak self] in
      let own = Bundle.main.bundleIdentifier ?? ""
      let found = await Task.detached { installedApps(home: home, except: own) }.value
      self?.apps = found
      self?.loading = false
      for app in found where self?.sizes[app.path] == nil {
        if Task.isCancelled { return }
        let size = await Task.detached(priority: .utility) { diskSize(path: app.path) }.value
        self?.sizes[app.path] = size
      }
    }
  }

  func icon(_ app: InstalledApp) -> NSImage { NSWorkspace.shared.icon(forFile: app.path) }

  func running(_ app: InstalledApp) -> [NSRunningApplication] {
    NSWorkspace.shared.runningApplications.filter { $0.bundleURL?.path == app.path }
  }

  // MARK: One app

  /// An app from Search, or one dropped on the window.
  func open(path: String) {
    if let known = apps.first(where: { $0.path == path }) { return open(known) }
    guard let bundle = Bundle(path: path), path.hasSuffix(".app") else {
      notice = String(localized: "That isn't an app.")
      return
    }
    guard bundle.bundleIdentifier != Bundle.main.bundleIdentifier else {
      notice = String(localized: "Kitbag can't remove itself. Quit it and drag it to the Trash.")
      return
    }
    open(
      InstalledApp(
        path: path, name: ((path as NSString).lastPathComponent as NSString).deletingPathExtension,
        bundleId: bundle.bundleIdentifier ?? "",
        version: bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""))
  }

  func open(_ app: InstalledApp) {
    guard !removing else { return }
    selected = app
    files = nil
    chosen = []
    notice = nil
    needsDiskAccess = false
    removed = nil
    let home = home
    looking?.cancel()
    looking = Task { [weak self] in
      do {
        let found = try await background { try appFiles(app: app.path, home: home) }
        guard let self, !Task.isCancelled else { return }
        files = found
        chosen = Set(found.map(\.path))
      } catch {
        guard let self, !Task.isCancelled else { return }
        selected = nil
        notice = error.localizedDescription
      }
    }
  }

  func back() {
    looking?.cancel()
    selected = nil
    files = nil
    notice = nil
    needsDiskAccess = false
  }

  var picked: [AppFile] { (files ?? []).filter { chosen.contains($0.path) } }

  static func count(_ n: Int) -> String {
    n == 1 ? String(localized: "1 item") : String(localized: "\(n) items")
  }

  /// "1.2 GB", with a plus sign when some of it couldn't be measured.
  static func total(_ files: [AppFile]) -> String {
    let text = bytes(files.reduce(0) { $0 + ($1.size ?? 0) })
    return files.contains { $0.size == nil } ? text + "+" : text
  }

  static func bytes(_ size: UInt64) -> String {
    ByteCountFormatter.string(fromByteCount: Int64(clamping: size), countStyle: .file)
  }

  func remove() {
    guard let app = selected, !picked.isEmpty, !removing else { return }
    let paths = picked.map(\.path)
    let open = running(app)
    let question =
      paths.contains(app.path)
      ? String(localized: "Remove \(app.name)?") : String(localized: "Remove these files of \(app.name)?")
    var message = String(localized: "\(Self.count(paths.count)) (\(Self.total(picked))) will go to the Trash. You can put them back from there.")
    if picked.contains(where: \.needsPassword) { message += "\n\n" + String(localized: "macOS will ask for an administrator's password.") }
    if !open.isEmpty { message += "\n\n" + String(localized: "\(app.name) is open and will be quit first.") }
    guard Shell.confirm(question, message, action: String(localized: "Move to Trash")) else { return }
    removing = true
    notice = nil
    needsDiskAccess = false
    Task {
      defer { removing = false }
      guard await quit(open) else {
        notice = String(localized: "\(app.name) is still open. Quit it, then try again.")
        return
      }
      do {
        let left = try await background { try trashAppFiles(files: paths) }
        sizes[app.path] = nil
        if !left.isEmpty || !paths.contains(app.path) {  // there is still something to show
          let found = try? await background { [home] in try appFiles(app: app.path, home: home) }
          files = found ?? (files ?? []).filter { left.contains($0.path) || !paths.contains($0.path) }
          chosen = Set(left)
        } else {
          selected = nil
          files = nil
          removed = app.name
        }
        needsDiskAccess = left.contains { $0.contains("/Library/Containers/") || $0.contains("/Library/Group Containers/") }
        if needsDiskAccess {
          notice = String(localized: "macOS protects some of its folders. Give Kitbag Full Disk Access, reopen Kitbag, then try again.")
        } else if !left.isEmpty {
          notice = String(localized: "\(Self.count(left.count)) couldn't be moved to the Trash.")
        }
        reload()
      } catch { notice = error.localizedDescription }
    }
  }

  /// Asks politely, as the app may have unsaved work to ask about.
  private func quit(_ open: [NSRunningApplication]) async -> Bool {
    open.forEach { $0.terminate() }
    for _ in 0..<40 where open.contains(where: { !$0.isTerminated }) {
      try? await Task.sleep(nanoseconds: 200_000_000)
    }
    return open.allSatisfy(\.isTerminated)
  }
}
