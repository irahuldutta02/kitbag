import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// One tool's share of a backup (for example the Authenticator's accounts).
public struct BackupSection {
  public let id: String
  public let title: String
  /// The data to save, or nil to leave this section out (for example while the accounts are locked).
  /// `interactive` is true for a backup you asked for, when a password prompt is acceptable.
  public let export: @MainActor (_ interactive: Bool) throws -> Data?
  /// Puts the saved data back and returns a short summary.
  public let restore: @MainActor (Data) throws -> String

  public init(
    id: String, title: String,
    export: @escaping @MainActor (Bool) throws -> Data?,
    restore: @escaping @MainActor (Data) throws -> String
  ) {
    self.id = id
    self.title = title
    self.export = export
    self.restore = restore
  }
}

/// The whole backup before it is sealed.
struct BackupPayload: Codable {
  var format = 1
  var createdAt = Date()
  var appVersion = ""
  /// Kitbag's settings, as a binary property list.
  var settings = Data()
  var sections: [String: Data] = [:]
}

/// Backs up and restores the app: its settings plus what each tool contributes. Backups are sealed
/// files (see `BackupFormat`), made by hand or once a day into a folder.
@MainActor
public final class BackupCenter: ObservableObject {
  public static let shared = BackupCenter()
  public static let fileExtension = "kbak"

  /// Where tools offer their data; set by the app.
  public var sectionsProvider: () -> [BackupSection] = { [] }

  @Published public var autoEnabled: Bool { didSet { defaults.set(autoEnabled, forKey: Keys.auto); schedule() } }
  @Published public private(set) var folder: URL
  @Published public var keepCount: Int { didSet { defaults.set(keepCount, forKey: Keys.keep) } }
  @Published public private(set) var lastBackup: Date?
  @Published public private(set) var lastMessage: String?
  @Published public private(set) var lastFailed = false
  @Published public private(set) var busy = false
  /// A password is saved on this Mac, so backups are portable and automatic ones can use it.
  @Published public private(set) var hasPassword: Bool

  public static let keepChoices = [3, 7, 14, 30]

  /// What can go into a backup: Kitbag's settings plus whatever the running tools offer.
  public struct Item: Identifiable {
    public let id: String
    public let title: String
  }
  static let settingsID = "settings"

  public var items: [Item] {
    [Item(id: Self.settingsID, title: String(localized: "Kitbag settings"))]
      + sectionsProvider().map { Item(id: $0.id, title: $0.title) }
  }

  /// Things left out of backups. Storing what is excluded means new items are included by default.
  @Published public private(set) var excluded: Set<String>
  public func isIncluded(_ id: String) -> Bool { !excluded.contains(id) }
  public var nothingSelected: Bool { items.allSatisfy { excluded.contains($0.id) } }

  public func setIncluded(_ id: String, _ on: Bool) {
    if on { excluded.remove(id) } else { excluded.insert(id) }
    defaults.set(Array(excluded), forKey: Keys.exclude)
  }

  public func setAllIncluded(_ on: Bool) {
    excluded = on ? [] : Set(items.map(\.id))
    defaults.set(Array(excluded), forKey: Keys.exclude)
  }

  private enum Keys {
    static let auto = "kitbag.backup.auto"
    static let folder = "kitbag.backup.folder"
    static let keep = "kitbag.backup.keep"
    static let last = "kitbag.backup.last"
    static let exclude = "kitbag.backup.exclude"
  }
  private static let pwService = "Kitbag Backup Password"
  private static let pwAccount = "backup"

  private let defaults: UserDefaults
  private var timer: Timer?

  public static var defaultFolder: URL {
    FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
      .appendingPathComponent("Kitbag Backups", isDirectory: true)
  }

  public init(defaults: UserDefaults = .standard) {
    self.defaults = defaults
    autoEnabled = defaults.bool(forKey: Keys.auto)
    folder = defaults.string(forKey: Keys.folder).map { URL(fileURLWithPath: $0, isDirectory: true) } ?? Self.defaultFolder
    keepCount = defaults.object(forKey: Keys.keep) as? Int ?? 7
    lastBackup = defaults.object(forKey: Keys.last) as? Date
    excluded = Set(defaults.stringArray(forKey: Keys.exclude) ?? [])
    hasPassword = BackupKeychain.exists(service: Self.pwService, account: Self.pwAccount)
  }

  public var folderDisplay: String { (folder.path as NSString).abbreviatingWithTildeInPath }
  public var protectionText: String {
    hasPassword
      ? String(localized: "Protected with your password. Works on any Mac.")
      : String(localized: "Encrypted for this Mac only. Set a password to restore on another Mac.")
  }

  // MARK: Password

  public func setPassword(_ new: String?) throws {
    if let new {
      guard new.count >= 8 else { throw BackupError.weakPassword }
      try BackupKeychain.write(Data(new.utf8), service: Self.pwService, account: Self.pwAccount)
    } else {
      BackupKeychain.delete(service: Self.pwService, account: Self.pwAccount)
    }
    hasPassword = new != nil
  }

  /// Asks for a new password in a dialog (typed twice) and saves it. Shows what is wrong and asks
  /// again if it is too short or the two don't match; Cancel changes nothing.
  public func promptSetPassword() {
    let a = NSAlert()
    a.messageText = hasPassword ? String(localized: "Change the backup password") : String(localized: "Set a backup password")
    a.informativeText = String(localized: "Backups are locked with this password and can then be restored on any Mac. If you forget it, they can't be opened.")
    let first = NSSecureTextField(frame: NSRect(x: 0, y: 30, width: 280, height: 24))
    first.placeholderString = String(localized: "Password (8 characters or more)")
    let second = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
    second.placeholderString = String(localized: "Repeat password")
    let box = NSView(frame: NSRect(x: 0, y: 0, width: 280, height: 54))
    box.addSubview(first)
    box.addSubview(second)
    a.accessoryView = box
    a.addButton(withTitle: String(localized: "Save Password"))
    a.addButton(withTitle: String(localized: "Cancel"))
    a.window.initialFirstResponder = first
    NSApp.activate(ignoringOtherApps: true)
    while a.runModal() == .alertFirstButtonReturn {
      if first.stringValue != second.stringValue {
        a.informativeText = String(localized: "The two passwords don't match. Try again.")
      } else if first.stringValue.count < 8 {
        a.informativeText = String(localized: "Use at least 8 characters.")
      } else {
        do {
          try setPassword(first.stringValue)
          return
        } catch {
          a.informativeText = error.localizedDescription
        }
      }
      second.stringValue = ""
      a.window.makeFirstResponder(first)
    }
  }

  private func savedPassword(interactive: Bool) throws -> String? {
    try BackupKeychain.read(service: Self.pwService, account: Self.pwAccount, interactive: interactive)
      .flatMap { String(data: $0, encoding: .utf8) }
  }

  // MARK: Folder

  public func chooseFolder() {
    let p = NSOpenPanel()
    p.title = String(localized: "Choose where backups are saved")
    p.canChooseFiles = false
    p.canChooseDirectories = true
    p.canCreateDirectories = true
    p.directoryURL = folder.deletingLastPathComponent()
    p.prompt = String(localized: "Choose")
    NSApp.activate(ignoringOtherApps: true)
    guard p.runModal() == .OK, let url = p.url else { return }
    setFolder(url)
  }

  public func setFolder(_ url: URL) {
    folder = url
    defaults.set(url.path, forKey: Keys.folder)
  }

  public func resetFolder() { setFolder(Self.defaultFolder) }
  public func showFolder() {
    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    NSWorkspace.shared.open(folder)
  }

  // MARK: Making a backup

  private func makePayload(interactive: Bool) throws -> (BackupPayload, skipped: [String]) {
    var p = BackupPayload()
    p.appVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
    if isIncluded(Self.settingsID) { p.settings = try Self.settingsSnapshot(defaults) }
    var skipped: [String] = []
    for s in sectionsProvider() where isIncluded(s.id) {
      if let data = try s.export(interactive) { p.sections[s.id] = data } else { skipped.append(s.title) }
    }
    return (p, skipped)
  }

  /// A backup into the backup folder, named by date and time.
  public func backUpNow(interactive: Bool = true) {
    let f = DateFormatter()
    f.dateFormat = "yyyy-MM-dd HH.mm"
    write(to: folder.appendingPathComponent("Kitbag \(f.string(from: Date())).\(Self.fileExtension)"), interactive: interactive)
  }

  /// A backup to a place you pick.
  public func backUpAs() {
    let f = DateFormatter()
    f.dateFormat = "yyyy-MM-dd"
    let p = NSSavePanel()
    p.title = String(localized: "Back up Kitbag")
    p.nameFieldStringValue = "Kitbag \(f.string(from: Date())).\(Self.fileExtension)"
    p.allowedContentTypes = [Self.fileType]
    p.canCreateDirectories = true
    NSApp.activate(ignoringOtherApps: true)
    guard p.runModal() == .OK, let url = p.url else { return }
    write(to: url, interactive: true)
  }

  /// Gathers the data on the main actor, then does the slow part (key derivation, compression and
  /// file I/O) on a background task so the UI stays responsive.
  private func write(to url: URL, interactive: Bool) {
    guard !busy else { return }
    busy = true
    let plain: Data
    let password: String?
    let skipped: [String]
    do {
      let (payload, left) = try makePayload(interactive: interactive)
      let enc = PropertyListEncoder()
      enc.outputFormat = .binary
      plain = try enc.encode(payload)
      password = try savedPassword(interactive: interactive)
      // A saved password must never silently turn into a device-locked backup.
      if hasPassword && password == nil {
        throw BackupError.failed(String(localized: "The saved backup password couldn't be read. Set it again in Settings."))
      }
      skipped = left
    } catch {
      busy = false
      finishWrite(.failure(error), skipped: [], interactive: interactive)
      return
    }
    Task { [weak self] in
      let result = await Task.detached(priority: .userInitiated) { () -> Result<Void, Error> in
        do {
          let sealed = try BackupFormat.seal(plain, password: password, interactive: interactive)
          try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
          try sealed.write(to: url, options: .atomic)
          try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
          return .success(())
        } catch {
          return .failure(error)
        }
      }.value
      guard let self else { return }
      self.busy = false
      self.finishWrite(result, skipped: skipped, interactive: interactive)
    }
  }

  private func finishWrite(_ result: Result<Void, Error>, skipped: [String], interactive: Bool) {
    switch result {
    case .success:
      lastBackup = Date()
      defaults.set(lastBackup, forKey: Keys.last)
      lastFailed = false
      lastMessage = skipped.isEmpty
        ? String(localized: "Backed up.")
        : String(localized: "Backed up. Left out while locked: \(skipped.joined(separator: ", ")).")
      prune()
    case .failure(let error):
      if case BackupError.keychainLocked = error, !interactive {
        // The Keychain wants a password and nobody asked for this backup: stay quiet, and do it the
        // next time you back up by hand (choose "Always Allow" then).
        return
      }
      lastFailed = true
      lastMessage = error.localizedDescription
    }
  }

  // MARK: Every day

  /// Starts (or stops) the daily check: now, then every hour while Kitbag runs.
  public func schedule() {
    timer?.invalidate()
    timer = nil
    guard autoEnabled else { return }
    runIfDue()
    let t = Timer(timeInterval: 3600, repeats: true) { [weak self] timer in
      MainActor.assumeIsolated {
        guard let self else { return timer.invalidate() }
        self.runIfDue()
      }
    }
    t.tolerance = 300
    RunLoop.main.add(t, forMode: .common)
    timer = t
  }

  private func runIfDue() {
    guard autoEnabled else { return }
    if let last = lastBackup, Calendar.current.isDateInToday(last) { return }
    backUpNow(interactive: false)
  }

  /// Keeps the newest `keepCount` backups made by Kitbag in the folder; other files are never touched.
  private func prune() {
    let fm = FileManager.default
    guard let files = try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
    let ours = files.filter { $0.pathExtension == Self.fileExtension && $0.lastPathComponent.hasPrefix("Kitbag ") }
      .sorted {
        let a = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
        let b = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
        return a > b
      }
    for old in ours.dropFirst(max(keepCount, 1)) { try? fm.trashItem(at: old, resultingItemURL: nil) }
  }

  // MARK: Restoring

  /// Asks for a backup file, then restores it. Settings come back at once; tools merge their data.
  public func restoreFromFile() {
    let p = NSOpenPanel()
    p.title = String(localized: "Restore from a backup")
    p.message = String(localized: "Choose a Kitbag backup (.\(Self.fileExtension)).")
    p.allowedContentTypes = [Self.fileType]
    p.canChooseDirectories = false
    p.directoryURL = folder
    NSApp.activate(ignoringOtherApps: true)
    guard p.runModal() == .OK, let url = p.url else { return }
    restore(from: url)
  }

  public func restore(from url: URL) {
    guard let file = try? Data(contentsOf: url) else {
      return alert(String(localized: "Couldn't read the file"), String(localized: "Check that you can open it, then try again."))
    }
    var password: String?
    if BackupFormat.mode(of: file) == .password {
      guard let typed = askPassword() else { return }
      password = typed
    }
    guard !busy else { return }
    busy = true
    let typedPassword = password
    Task { [weak self] in
      // Opening a password-protected backup is deliberately slow (key derivation), so keep it off the main actor.
      let opened = await Task.detached(priority: .userInitiated) { () -> Result<BackupPayload, Error> in
        do {
          let plain = try BackupFormat.open(file, password: typedPassword)
          return .success(try PropertyListDecoder().decode(BackupPayload.self, from: plain))
        } catch {
          return .failure(error)
        }
      }.value
      guard let self else { return }
      self.busy = false
      switch opened {
      case .success(let payload): self.apply(payload)
      case .failure(let error): self.alert(String(localized: "Couldn't restore"), error.localizedDescription)
      }
    }
  }

  /// Shows what is in the backup and where it came from before anything is overwritten.
  private func confirmRestore(_ payload: BackupPayload) -> Bool {
    let known = Dictionary(sectionsProvider().map { ($0.id, $0.title) }, uniquingKeysWith: { $1 })
    let when = payload.createdAt.formatted(date: .abbreviated, time: .shortened)
    var lines = [String(localized: "Made on \(when)") + (payload.appVersion.isEmpty ? "" : " · Kitbag \(payload.appVersion)")]
    if !payload.settings.isEmpty { lines.append("• " + String(localized: "Settings")) }
    for id in payload.sections.keys.sorted() { lines.append("• " + (known[id] ?? id)) }
    let a = NSAlert()
    a.messageText = String(localized: "Restore this backup?")
    a.informativeText =
      lines.joined(separator: "\n") + "\n\n"
      + String(localized: "Matching settings and data on this Mac are replaced or merged with what is in the backup.")
    a.addButton(withTitle: String(localized: "Restore"))
    a.addButton(withTitle: String(localized: "Cancel"))
    NSApp.activate(ignoringOtherApps: true)
    return a.runModal() == .alertFirstButtonReturn
  }

  private func apply(_ payload: BackupPayload) {
    guard confirmRestore(payload) else { return }
    do {
      var lines: [String] = []
      if !payload.settings.isEmpty {
        try Self.applySettings(payload.settings, to: defaults)
        lines.append(String(localized: "Settings restored."))
      }
      let known = Dictionary(sectionsProvider().map { ($0.id, $0) }, uniquingKeysWith: { $1 })
      for (id, data) in payload.sections.sorted(by: { $0.key < $1.key }) {
        if let s = known[id] {
          lines.append("\(s.title): \((try? s.restore(data)) ?? String(localized: "couldn't restore"))")
        } else {
          lines.append(String(localized: "\(id): switch that tool on and restore again to bring it back."))
        }
      }
      objectWillChange.send()
      let a = NSAlert()
      a.messageText = String(localized: "Backup restored")
      a.informativeText = lines.joined(separator: "\n") + "\n\n" + String(localized: "Restart Kitbag for every setting to take effect.")
      a.addButton(withTitle: String(localized: "Restart Now"))
      a.addButton(withTitle: String(localized: "Later"))
      NSApp.activate(ignoringOtherApps: true)
      if a.runModal() == .alertFirstButtonReturn { Self.relaunch() }
    } catch {
      alert(String(localized: "Couldn't restore"), error.localizedDescription)
    }
  }

  private func askPassword() -> String? {
    let a = NSAlert()
    a.messageText = String(localized: "Enter the backup password")
    a.informativeText = String(localized: "This backup is protected. Without its password it can't be opened.")
    let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
    field.placeholderString = String(localized: "Password")
    a.accessoryView = field
    a.addButton(withTitle: String(localized: "Restore"))
    a.addButton(withTitle: String(localized: "Cancel"))
    a.window.initialFirstResponder = field
    NSApp.activate(ignoringOtherApps: true)
    return a.runModal() == .alertFirstButtonReturn ? field.stringValue : nil
  }

  /// Quits Kitbag and opens it again once this copy has exited.
  private static func relaunch() {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/sh")
    p.arguments = [
      "-c", "while kill -0 \"$1\" 2>/dev/null; do sleep 0.2; done; /usr/bin/open -n \"$2\"", "sh",
      "\(ProcessInfo.processInfo.processIdentifier)", Bundle.main.bundleURL.path,
    ]
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    do { try p.run() } catch { return }
    NSApp.terminate(nil)
  }

  private func alert(_ title: String, _ text: String) {
    let a = NSAlert()
    a.messageText = title
    a.informativeText = text
    NSApp.activate(ignoringOtherApps: true)
    a.runModal()
  }

  // MARK: Settings snapshot

  static var fileType: UTType { UTType(filenameExtension: fileExtension) ?? .data }

  /// Only Kitbag's own preferences: never the backup's own settings, system keys or one-time flags.
  static func isBackedUp(_ key: String) -> Bool {
    if key.hasPrefix("kitbag.backup.") || key.hasPrefix("NS") || key.hasPrefix("Apple") || key.hasPrefix("com.apple") { return false }
    return !["kitbag.welcomeShown", "kitbag.permissions.asked", "kitbag.defaultsOffMigrated"].contains(key)
  }

  static func settingsSnapshot(_ defaults: UserDefaults) throws -> Data {
    let domain = Bundle.main.bundleIdentifier.flatMap { defaults.persistentDomain(forName: $0) } ?? [:]
    let kept = domain.filter { isBackedUp($0.key) }
    return try PropertyListSerialization.data(fromPropertyList: kept, format: .binary, options: 0)
  }

  static func applySettings(_ data: Data, to defaults: UserDefaults) throws {
    guard let dict = try PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any] else {
      throw BackupError.notABackup
    }
    for (k, v) in dict where isBackedUp(k) { defaults.set(v, forKey: k) }
  }
}
