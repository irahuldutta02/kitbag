import AppKit
import Foundation

/// Finds new Kitbag versions on GitHub, downloads and checks them, and swaps the app in. The work is
/// done in Rust/core/src/update.rs; the signature is checked by macOS (`CodeIdentity`).
///
/// Nothing is installed without you pressing a button, every download is checked against a SHA-256
/// and (when this copy has a stable signature) against the signature of the running app, and the old
/// app is put back if the new one fails to start. The only request made is the public GitHub
/// release list; nothing about you or your Mac is sent.
@MainActor
public final class Updater: ObservableObject {
  public static let shared = Updater()
  public static let defaultRepo = "irahuldutta02/kitbag"

  public enum State: Equatable {
    case idle
    case checking
    case upToDate
    case available(UpdateRelease)
    case downloading(Double)
    case preparing(UpdateRelease)
    case ready(UpdateRelease)
    case installing
    case failed(String)
  }

  @Published public private(set) var state: State = .idle
  @Published public private(set) var lastChecked: Date?
  @Published public private(set) var skippedVersion: String?
  /// The last failure happened while downloading or installing an update (not while merely checking).
  @Published public private(set) var failedWhileUpdating = false
  @Published public var automatic: Bool { didSet { defaults.set(automatic, forKey: Keys.auto) } }

  public let currentVersion: String
  public let repo: String
  private let bundleID: String
  private let appURL: URL
  private let defaults: UserDefaults
  private let latest: @Sendable (String) async throws -> UpdateRelease
  private let now: () -> Date
  private let workRoot: URL
  /// The new app, checked and waiting to take this one's place.
  private var staged: String?
  private var timer: Timer?
  private var transfer: CancelFlag?
  private var downloadingRelease: UpdateRelease?
  private let requirement: String?

  private enum Keys {
    static let auto = "kitbag.update.auto"
    static let last = "kitbag.update.lastCheck"
    static let skipped = "kitbag.update.skipped"
  }

  public init(
    bundle: Bundle = .main, defaults: UserDefaults = .standard,
    latest: @escaping @Sendable (String) async throws -> UpdateRelease = { repo in try await background { try latestRelease(repo: repo) } },
    now: @escaping () -> Date = Date.init,
    workRoot: URL? = nil, requirement: String?? = nil,
    currentVersion: String? = nil, repo: String? = nil, appURL: URL? = nil
  ) {
    self.defaults = defaults
    self.latest = latest
    self.now = now
    self.currentVersion = currentVersion
      ?? (bundle.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "0.0.0"
    self.repo = repo ?? (bundle.infoDictionary?["KitbagUpdateRepo"] as? String) ?? Self.defaultRepo
    bundleID = bundle.bundleIdentifier ?? ""
    self.appURL = appURL ?? bundle.bundleURL
    self.workRoot = workRoot ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
      .appendingPathComponent("Kitbag/Update", isDirectory: true)
    self.requirement = requirement ?? CodeIdentity.requirement(of: appURL ?? bundle.bundleURL)
    automatic = (defaults.object(forKey: Keys.auto) as? Bool) ?? true
    lastChecked = defaults.object(forKey: Keys.last) as? Date
    skippedVersion = defaults.string(forKey: Keys.skipped)
  }

  // MARK: What this copy of the app can do

  /// Why the update can't be installed from here, if it can't.
  public var installBlocker: String? {
    if appURL.pathExtension != "app" || appURL.path.contains("/.build/") {
      return "This copy of Kitbag isn't installed as an app, so it can't update itself."
    }
    let parent = appURL.deletingLastPathComponent().path
    if !FileManager.default.isWritableFile(atPath: parent) {
      return "Kitbag lives in a folder you can't change (\(parent)). Download the update and replace it yourself."
    }
    return nil
  }

  /// False when the app has no stable signature, so macOS will ask again for permissions after an update.
  public var hasStableSignature: Bool { CodeIdentity.isPinned(requirement) }

  public var isBusy: Bool {
    switch state {
    case .checking, .downloading, .preparing, .installing: return true
    default: return false
    }
  }

  /// Whether the menu pop-up should show its update strip.
  public var bannerVisible: Bool {
    switch state {
    case .available, .downloading, .preparing, .ready, .installing: return true
    case .failed: return failedWhileUpdating
    default: return false
    }
  }

  /// An update the person hasn't dealt with yet (for the menu banner).
  public var pendingRelease: UpdateRelease? {
    switch state {
    case .available(let r), .preparing(let r), .ready(let r): return r
    default: return nil
    }
  }

  // MARK: Checking

  /// Checks now, and then about once a day while Kitbag is running (if automatic checks are on).
  public func start() {
    guard timer == nil else { return }
    let t = Timer(timeInterval: 3600, repeats: true) { [weak self] timer in
      MainActor.assumeIsolated {
        guard let self else { return timer.invalidate() }
        self.checkIfDue()
      }
    }
    t.tolerance = 300
    RunLoop.main.add(t, forMode: .common)
    timer = t
    DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in self?.checkIfDue() }
  }

  public func stop() {
    timer?.invalidate()
    timer = nil
  }

  func checkIfDue() {
    guard automatic, !isBusy, pendingRelease == nil else { return }
    if let last = lastChecked, now().timeIntervalSince(last) < 22 * 3600 { return }
    Task { await check(userInitiated: false) }
  }

  public func checkNow() { Task { await check(userInitiated: true) } }

  public func check(userInitiated: Bool) async {
    guard !isBusy else { return }
    failedWhileUpdating = false
    guard let url = updateCheckUrl(repo: repo) else {
      if userInitiated { state = .failed("Updates aren't set up for this copy of Kitbag.") }
      return
    }
    NetworkMonitor.note("Update check", url)
    let before = state
    state = .checking
    do {
      let release = try await latest(repo)
      lastChecked = now()
      defaults.set(lastChecked, forKey: Keys.last)
      if isNewerVersion(version: release.version, than: currentVersion) {
        state = (!userInitiated && skippedVersion == release.version) ? .upToDate : .available(release)
      } else {
        state = .upToDate
      }
    } catch {
      // A quiet background check shouldn't bother anyone with an error.
      state = userInitiated ? .failed(error.localizedDescription) : before
    }
  }

  public func skip() {
    guard case .available(let r) = state else { return }
    skippedVersion = r.version
    defaults.set(r.version, forKey: Keys.skipped)
    state = .upToDate
  }

  // MARK: Downloading and getting ready

  public func update() { Task { await download() } }

  /// Stops a download in progress and goes back to "update available".
  public func cancelDownload() {
    guard case .downloading = state else { return }
    transfer?.cancel()
    if let release = downloadingRelease { state = .available(release) }
  }

  public func download() async {
    guard case .available(let release) = state else { return }
    failedWhileUpdating = false
    if let blocker = installBlocker {
      failedWhileUpdating = true
      state = .failed(blocker)
      return
    }
    let transfer = CancelFlag()
    self.transfer = transfer
    let (root, id, current) = (workRoot, bundleID, currentVersion)
    do {
      state = .downloading(0)
      downloadingRelease = release
      NetworkMonitor.note("Update download", release.dmgUrl)
      let progress = ProgressRelay { [weak self] in self?.setProgress($0) }
      let dmg = try await background {
        try downloadUpdate(release: release, root: root.path, cancel: transfer, listener: progress)
      }
      guard !transfer.isCancelled() else { return tidy() }
      state = .preparing(release)
      if release.digest == nil, let url = release.checksumUrl { NetworkMonitor.note("Update checksum", url) }
      let app = try await background { try prepareUpdate(release: release, dmg: dmg, bundleId: id, current: current) }
      // Signed by the same people as this copy, if that can be told.
      let signer = hasStableSignature ? requirement : nil
      try await background { try CodeIdentity.verify(URL(fileURLWithPath: app), requirement: signer) }
      staged = app
      state = .ready(release)
    } catch {
      tidy()
      guard !transfer.isCancelled() else { return }  // cancelDownload() has set the state
      failedWhileUpdating = true
      state = .failed(error.localizedDescription)
    }
  }

  /// Deletes whatever was downloaded: only an app that passed every check may stay.
  private func tidy() { try? FileManager.default.removeItem(at: workRoot) }

  private func setProgress(_ p: Double) {
    if case .downloading = state { state = .downloading(min(max(p, 0), 1)) }
  }

  // MARK: Installing

  /// Quits Kitbag; the helper then swaps in the new app and starts it.
  public func restart() {
    guard case .ready = state, let staged else { return }
    do {
      try backend { try installUpdate(ready: staged, app: appURL.path, pid: getpid()) }
      state = .installing
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { NSApp.terminate(nil) }
    } catch {
      failedWhileUpdating = true
      state = .failed(error.localizedDescription)
    }
  }

  public func openReleasePage() {
    switch state {
    case .available(let r), .preparing(let r), .ready(let r):
      if isTrustedUpdateUrl(url: r.pageUrl), let url = URL(string: r.pageUrl) { NSWorkspace.shared.open(url) }
    default: break
    }
  }

  /// Back to a neutral state after an error.
  public func dismissError() { if case .failed = state { state = .idle } }
}
