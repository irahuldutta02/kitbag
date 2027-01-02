import AppKit
import SwiftUI

/// Central registry: owns enable state and the live instances of enabled tools.
@MainActor
public final class ToolManager: ObservableObject {
  public let descriptors: [ToolDescriptor]
  @Published public private(set) var active: [String: any KitbagTool] = [:]
  @Published public private(set) var errors: [String: String] = [:]
  private let defaults: UserDefaults
  private let isInstalled: (String) -> Bool
  private var visibleToolID: String?
  /// Tools shown in their own pop-up window; they stay "visible" while that window is open.
  private var openPopupIDs: Set<String> = []
  /// Called after a tool is switched off, so the app can close any window it still has open.
  public var onToolDeactivated: ((String) -> Void)?

  public init(
    descriptors: [ToolDescriptor], defaults: UserDefaults = .standard,
    isInstalled: @escaping (String) -> Bool = ToolManager.systemHasApp
  ) {
    self.descriptors = descriptors
    self.defaults = defaults
    self.isInstalled = isInstalled
  }

  public nonisolated static func systemHasApp(_ bundleID: String) -> Bool {
    // LaunchServices can still list removed apps, or Homebrew's backup copy in the Caskroom,
    // so only count a copy that really sits in an Applications folder.
    guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
      return false
    }
    let roots = ["/Applications/", NSHomeDirectory() + "/Applications/", "/System/Applications/"]
    return roots.contains { url.path.hasPrefix($0) } && FileManager.default.fileExists(atPath: url.path)
  }

  /// Tools that need another app are available only while that app is installed.
  public func isAvailable(_ d: ToolDescriptor) -> Bool {
    d.requiresApp.map(isInstalled) ?? true
  }

  private func key(_ id: String) -> String { "kitbag.enabled.\(id)" }

  public func isEnabled(_ id: String) -> Bool {
    if let v = defaults.object(forKey: key(id)) as? Bool { return v }
    return descriptors.first { $0.id == id }?.defaultEnabled ?? false
  }

  /// Tools used to default to ON. New users now start with everything OFF, so people who already
  /// had the app keep their previous state (pinned once, as explicit values).
  private func migrateDefaultsForExistingUsers() {
    let marker = "kitbag.defaultsOffMigrated"
    guard defaults.object(forKey: marker) == nil else { return }
    defer { defaults.set(true, forKey: marker) }
    var keys = Set(defaults.dictionaryRepresentation().keys.filter { $0.hasPrefix("kitbag.") })
    if defaults === UserDefaults.standard, let id = Bundle.main.bundleIdentifier,
      let domain = UserDefaults.standard.persistentDomain(forName: id)
    {
      keys.formUnion(domain.keys)
    }
    keys.remove(marker)
    guard !keys.isEmpty else { return }  // fresh install: leave every tool off
    for d in descriptors where defaults.object(forKey: key(d.id)) == nil {
      defaults.set(true, forKey: key(d.id))
    }
  }

  /// Creates instances for enabled tools only.
  public func bootstrap() {
    migrateDefaultsForExistingUsers()
    startWatching()
    for d in descriptors where isEnabled(d.id) && isAvailable(d) { activate(d) }
  }

  nonisolated(unsafe) private var observers: [(NotificationCenter, NSObjectProtocol)] = []
  nonisolated(unsafe) private var dirWatchers: [DispatchSourceFileSystemObject] = []

  deinit {
    for (center, token) in observers { center.removeObserver(token) }
    for src in dirWatchers { src.cancel() }
  }

  /// Keeps the tool list in step with what is installed: on wake, on focus, and whenever an app
  /// is added to or removed from the Applications folders.
  private func startWatching() {
    guard observers.isEmpty else { return }
    let sync: @Sendable () -> Void = { [weak self] in Task { @MainActor in self?.refreshAvailability() } }
    let ws = NSWorkspace.shared.notificationCenter
    observers.append((ws, ws.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in sync() }))
    let nc = NotificationCenter.default
    observers.append((nc, nc.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in sync() }))
    for path in ["/Applications", NSHomeDirectory() + "/Applications"] {
      let fd = open(path, O_EVTONLY)
      guard fd >= 0 else { continue }
      let src = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .rename, .delete], queue: .main)
      src.setEventHandler { DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: sync) }  // let the copy finish
      src.setCancelHandler { close(fd) }
      src.resume()
      dirWatchers.append(src)
    }
  }

  /// Call after installing an app: activates enabled tools that just became available.
  public func refreshAvailability() {
    for d in descriptors where !isAvailable(d) { deactivate(d.id) }  // app was uninstalled
    bootstrap()
    objectWillChange.send()
  }

  /// Switches a tool on as part of starting the app: nothing the person did, so no prompts.
  public func startQuietly(_ id: String) {
    guard let d = descriptors.first(where: { $0.id == id }) else { return }
    defaults.set(true, forKey: key(id))
    if isAvailable(d) { activate(d) }
  }

  public func setEnabled(_ id: String, _ on: Bool) {
    guard let d = descriptors.first(where: { $0.id == id }) else { return }
    defaults.set(on, forKey: key(id))
    let wasActive = active[id] != nil
    if on && isAvailable(d) {
      activate(d)
      if !wasActive, active[id] != nil {
        active[id]?.switchedOnByUser()
        NotificationCenter.default.post(name: .kitbagToolStarted, object: id)
      }
    } else {
      deactivate(id)
    }
  }

  public var enabledTools: [(descriptor: ToolDescriptor, tool: any KitbagTool)] {
    descriptors.compactMap { d in active[d.id].map { (d, $0) } }
  }

  /// Everything the running tools add to a backup.
  public var backupSections: [BackupSection] { enabledTools.flatMap { $0.tool.backupSections } }

  /// Only the tool whose tab is showing counts as visible; nil means the menu is closed.
  public func setVisibleTool(_ id: String?) {
    visibleToolID = id
    Diagnostics.event("tool.visible", id ?? "(menu closed)")
    for (toolID, tool) in active { tool.menuVisibilityChanged(isShowing(toolID)) }
  }

  /// A tool counts as visible while its menu tab or its own pop-up window is showing.
  public func isShowing(_ id: String) -> Bool { id == visibleToolID || openPopupIDs.contains(id) }

  /// Records that a tool's pop-up window opened or closed and tells the tool.
  public func setPopupOpen(_ id: String, _ open: Bool) {
    if open { openPopupIDs.insert(id) } else { openPopupIDs.remove(id) }
    active[id]?.menuVisibilityChanged(isShowing(id))
  }

  /// Tells every active tool which file senders exist, so tools can offer them.
  private func publishFileSenders() {
    let senders = descriptors.compactMap { active[$0.id] }.flatMap(\.fileSenders)
    for tool in active.values { tool.receiveFileSenders(senders) }
  }

  /// Tells every active tool which on/off switches the Apps tab can show.
  private func publishToolSwitches() {
    let switches = descriptors.filter(\.listedInApps).map { d in
      ToolSwitch(
        id: d.id, name: d.name, symbol: d.symbol, category: d.appsCategory,
        isOn: isEnabled(d.id) && isAvailable(d), error: errors[d.id],
        detail: d.rowDetail, accessory: d.rowAccessory,
        activity: { [weak self] in self?.active[d.id]?.activity ?? .stopped },
        start: { [weak self] in
          if let tool = self?.active[d.id] { tool.startService() } else { self?.setEnabled(d.id, true) }
        },
        stop: { [weak self] in
          if self?.active[d.id]?.stopService() != true { self?.setEnabled(d.id, false) }
        },
        set: { [weak self] on in self?.setEnabled(d.id, on) })
    }
    for tool in active.values { tool.receiveToolSwitches(switches) }
  }

  private func activate(_ d: ToolDescriptor) {
    guard active[d.id] == nil else { return }
    let tool = d.make()
    tool.receiveSearchSource { [weak self] in
      let on = self?.enabledTools ?? []
      return SearchSource(
        items: on.flatMap(\.tool.searchItems),
        menuTabs: on.map(\.descriptor).filter { $0.showsTab && $0.showsMenuTab }.map(\.id))
    }
    Diagnostics.event("tool.start", d.id)
    do {
      try tool.start()
      active[d.id] = tool
      errors[d.id] = nil
      tool.menuVisibilityChanged(isShowing(d.id))
      publishFileSenders()
      publishToolSwitches()
    } catch {
      tool.stop()
      errors[d.id] = error.localizedDescription
      publishToolSwitches()
    }
  }

  /// Hides a start-up error message; it comes back if the tool fails again.
  public func dismissError(_ id: String) { errors[id] = nil }

  private func deactivate(_ id: String) {
    Diagnostics.event("tool.stop", id)
    let wasActive = active[id] != nil
    openPopupIDs.remove(id)
    active.removeValue(forKey: id)?.stop()
    if wasActive { onToolDeactivated?(id) }
    errors[id] = nil
    publishFileSenders()
    publishToolSwitches()
  }
}
