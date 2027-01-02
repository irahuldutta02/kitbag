import AppKit
import Carbon.HIToolbox
import KitbagCore
import SwiftUI
import UniformTypeIdentifiers

@MainActor
public final class VideoPlayerModel: ObservableObject {
  public static let defaultShortcut = KeyShortcut(
    keyCode: UInt32(kVK_ANSI_P), modifiers: UInt32(controlKey | optionKey), label: "P")
  private static let shortcutPrefix = "kitbag.videoplayer.shortcut"

  public let settings: VideoPlayerSettings
  private let defaults: UserDefaults
  /// The web server and everything about videos: Rust/core/src/video_server.rs and video.rs.
  private let server: VideoServer
  private let hotKey = GlobalHotKey()
  private var hotKeyEnabled = false
  /// False for a model that only serves the Settings page, which must never start the server.
  private(set) var started = false

  @Published public private(set) var stats: ServerStats = .stopped
  @Published public private(set) var ffmpegStatus = FFmpegStatus(
    ffmpegPath: nil, ffprobePath: nil, version: nil)
  /// Until the first look, FFmpeg isn't reported as missing.
  @Published public private(set) var ffmpegChecked = false
  @Published public private(set) var installedBrowsers: [BrowserInfo] = []
  @Published public private(set) var systemDefaultBrowser: BrowserInfo?
  @Published public private(set) var shortcut: KeyShortcut?
  @Published public private(set) var shortcutWorks = true
  @Published public private(set) var isStarting = false
  @Published public private(set) var isInstallingFFmpeg = false
  @Published public var errorMessage: String?
  /// The server couldn't be started the last time it was asked to.
  @Published private(set) var startFailed = false
  @Published public var dropTargeted = false

  public init(defaults: UserDefaults = .standard) {
    self.defaults = defaults
    let settings = VideoPlayerSettings(defaults: defaults)
    self.settings = settings
    self.shortcut = KeyShortcut.load(
      from: defaults, prefix: Self.shortcutPrefix, default: nil)

    let host = ServerHost()
    let caches =
      FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
      ?? FileManager.default.temporaryDirectory
    server = VideoServer(
      host: host, cacheFolder: caches.appendingPathComponent("Kitbag/VideoPlayer", isDirectory: true).path,
      config: settings.snapshot(), recents: settings.recents)
    host.owner = self

    settings.onChange = { [weak self] snap in
      self?.server.setConfig(config: snap)
      self?.objectWillChange.send()
    }
    settings.onServerConfigChange = { [weak self] in
      self?.handleServerConfigChange()
    }
  }

  public func start(registerHotKey: Bool = true) {
    started = true
    refreshBrowsers()
    refreshFFmpeg()
    if registerHotKey && !hotKeyEnabled {
      hotKeyEnabled = true
      hotKey.onPress = {
        NotificationCenter.default.post(name: .kitbagOpenTab, object: "videoplayer")
      }
      registerShortcut()
    }
    if settings.serverMode == .alwaysOn {
      Task { await ensureServerRunning() }
    }
  }

  public func stop() {
    started = false
    hotKey.unregister()
    hotKeyEnabled = false
    server.stop()
    stats = .stopped
  }

  public func refresh() {
    refreshBrowsers()
    refreshFFmpeg()
    server.setRecents(recents: settings.recents)
  }

  // MARK: - Destination Browser

  public var effectiveBrowser: BrowserInfo? {
    if !settings.browserBundleID.isEmpty,
      let chosen = BrowserDiscovery.browser(for: settings.browserBundleID)
    {
      return chosen
    }
    return systemDefaultBrowser
  }

  public var destinationBrowserName: String {
    if settings.browserBundleID.isEmpty {
      return systemDefaultBrowser?.name ?? "Default Browser"
    }
    if let chosen = BrowserDiscovery.browser(for: settings.browserBundleID) {
      return chosen.name
    }
    return systemDefaultBrowser?.name ?? "Default Browser"
  }

  public var selectedBrowserMissing: Bool {
    !settings.browserBundleID.isEmpty
      && BrowserDiscovery.browser(for: settings.browserBundleID) == nil
  }

  public func refreshBrowsers() {
    systemDefaultBrowser = BrowserDiscovery.systemDefaultBrowser()
    installedBrowsers = BrowserDiscovery.installedBrowsers()
  }

  // MARK: - Server Lifecycle

  public var serverBaseURL: URL? {
    guard stats.isRunning, stats.port > 0 else { return nil }
    return URL(string: "http://127.0.0.1:\(stats.port)")
  }

  @discardableResult
  public func ensureServerRunning(keepAlive: Bool = false) async -> UInt16? {
    // A model that only serves the Settings page must never start the server.
    guard started else { return nil }
    if let port = server.port() { return port }
    // A second caller (switch-on plus open-in-browser) joins the start in progress; starting twice
    // would stop the first listener.
    if let pending = startTask { return await pending.value }
    let task = Task { await startServer(keepAlive: keepAlive) }
    startTask = task
    defer { startTask = nil }
    return await task.value
  }

  private var startTask: Task<UInt16?, Never>?

  private func startServer(keepAlive: Bool) async -> UInt16? {
    isStarting = true
    startFailed = false
    errorMessage = nil
    defer { isStarting = false }

    do {
      let port = try backend { try server.start(port: UInt16(settings.port)) }
      if settings.serverMode == .onDemand && !keepAlive {
        server.stopWhenIdle(seconds: 45)
      }
      return port
    } catch {
      startFailed = true
      errorMessage = "Port \(settings.port) couldn't be opened (\(error.localizedDescription)). Try another port in Settings."
      return nil
    }
  }

  /// Starts the server and leaves it running (no idle auto-stop), for when the user switches the tool on.
  public func startServerAndKeep() {
    Task { _ = await ensureServerRunning(keepAlive: true) }
  }

  public func startServerManually() {
    guard started else { return }
    Task { _ = await ensureServerRunning() }
  }

  public func stopServer() {
    server.stop()
    stats = .stopped
    errorMessage = nil
  }

  private func handleServerConfigChange() {
    guard started else { return }
    if settings.serverMode == .alwaysOn {
      if server.port().map(Int.init) != settings.port {
        Task {
          server.stop()
          _ = await ensureServerRunning()
        }
      }
    } else if let port = server.port(), Int(port) != settings.port {
      Task {
        server.stop()
        _ = await ensureServerRunning()
      }
    }
  }

  // MARK: - Open in Browser

  public func openPlayer(filePath: String? = nil, autoPlay: Bool = false) {
    Task {
      guard let port = await ensureServerRunning() else { return }
      var comps = URLComponents()
      comps.scheme = "http"
      comps.host = "127.0.0.1"
      comps.port = Int(port)
      comps.path = "/"
      if let filePath, !filePath.isEmpty {
        let key = autoPlay ? "play" : "file"
        // The page reads this with URLSearchParams, which turns a literal "+" into a space, so
        // everything outside the unreserved characters (including "+") is percent-encoded.
        var unreserved = CharacterSet.alphanumerics
        unreserved.insert(charactersIn: "-._~")
        let encoded = filePath.addingPercentEncoding(withAllowedCharacters: unreserved) ?? filePath
        comps.percentEncodedQuery = "\(key)=\(encoded)"
      }
      guard let url = comps.url else { return }
      NotificationCenter.default.post(name: .kitbagCloseMenu, object: nil)
      launchInDestinationBrowser(url)
    }
  }

  public func chooseVideoAndOpen() {
    NotificationCenter.default.post(name: .kitbagCloseMenu, object: nil)
    Task {
      if let picked = await pickFile(kind: "video") {
        openPlayer(filePath: picked, autoPlay: false)
      }
    }
  }

  public func chooseDefaultFolder() {
    let panel = NSOpenPanel()
    panel.title = "Choose Default Video Folder"
    panel.canChooseFiles = false
    panel.canChooseDirectories = true
    panel.allowsMultipleSelection = false
    let current = expandVideoPath(path: settings.defaultFolder, fallback: "")
    if FileManager.default.fileExists(atPath: current) {
      panel.directoryURL = URL(fileURLWithPath: current)
    }
    NSApp.activate(ignoringOtherApps: true)
    panel.begin { [weak self] response in
      guard response == .OK, let url = panel.url else { return }
      Task { @MainActor in
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if url.path == home {
          self?.settings.defaultFolder = "~"
        } else if url.path.hasPrefix(home + "/") {
          self?.settings.defaultFolder = "~/" + url.path.dropFirst(home.count + 1)
        } else {
          self?.settings.defaultFolder = url.path
        }
      }
    }
  }

  public func chooseCustomBackground() {
    Task {
      if let picked = await pickFile(kind: "image") {
        settings.customBackgroundPath = picked
        settings.backgroundPreset = .custom
      }
    }
  }

  public func chooseCustomFFmpeg() {
    let panel = NSOpenPanel()
    panel.title = "Locate ffmpeg Binary or Folder"
    panel.canChooseFiles = true
    panel.canChooseDirectories = true
    panel.allowsMultipleSelection = false
    NSApp.activate(ignoringOtherApps: true)
    panel.begin { [weak self] response in
      guard response == .OK, let url = panel.url else { return }
      Task { @MainActor in
        self?.settings.customFFmpegPath = url.path
        self?.refreshFFmpeg()
      }
    }
  }

  @discardableResult
  public func handleDroppedURLs(_ urls: [URL]) -> Bool {
    if let video = urls.first(where: { isVideoPath(path: $0.path) }) {
      openPlayer(filePath: video.path, autoPlay: false)
      return true
    }
    if let folder = urls.first(where: {
      var isDir: ObjCBool = false
      return FileManager.default.fileExists(atPath: $0.path, isDirectory: &isDir) && isDir.boolValue
    }) {
      openPlayer(filePath: folder.path, autoPlay: false)
      return true
    }
    errorMessage = "Drop a video file (.mkv, .mp4, .mov, .webm…) or folder."
    return false
  }

  private func launchInDestinationBrowser(_ url: URL) {
    let config = NSWorkspace.OpenConfiguration()
    config.activates = true
    if !settings.browserBundleID.isEmpty,
      let appURL = BrowserDiscovery.browser(for: settings.browserBundleID)?.appURL
    {
      NSWorkspace.shared.open([url], withApplicationAt: appURL, configuration: config) {
        [weak self] _, err in
        if let err {
          Task { @MainActor [weak self] in
            self?.errorMessage = "Couldn't open browser: \(err.localizedDescription)"
          }
        }
      }
    } else {
      NSWorkspace.shared.open(url)
    }
  }

  // MARK: - Native File Picker (for both UI and /api/pick)

  public func pickFile(kind: String) async -> String? {
    await withCheckedContinuation { cont in
      let panel = NSOpenPanel()
      panel.canChooseFiles = true
      panel.canChooseDirectories = false
      panel.allowsMultipleSelection = false

      switch kind {
      case "subtitle":
        panel.title = "Choose a Subtitle File"
        panel.allowedContentTypes = subtitleExtensions().compactMap { UTType(filenameExtension: $0) }
      case "image":
        panel.title = "Choose a Background Image"
        panel.allowedContentTypes = [.image]
      default:
        panel.title = "Choose a Video File"
        panel.allowedContentTypes = [.movie, .video] + videoExtensions().compactMap { UTType(filenameExtension: $0) }
        let defaultDir = expandVideoPath(path: settings.defaultFolder, fallback: "")
        if FileManager.default.fileExists(atPath: defaultDir) {
          panel.directoryURL = URL(fileURLWithPath: defaultDir)
        }
      }

      NSApp.activate(ignoringOtherApps: true)
      panel.begin { response in
        cont.resume(returning: response == .OK ? panel.url?.path : nil)
      }
    }
  }

  // MARK: - FFmpeg Check & Homebrew Install

  public func refreshFFmpeg() {
    let custom = settings.customFFmpegPath
    Task.detached(priority: .utility) {
      let status = checkFfmpeg(custom: custom)
      await MainActor.run { [weak self] in
        self?.ffmpegStatus = status
        self?.ffmpegChecked = true
      }
    }
  }

  public func installFFmpegViaHomebrew() {
    guard !isInstallingFFmpeg else { return }
    guard let brew = Shell.brewPath else {
      Toast.shared.show("Homebrew isn't installed (brew.sh).", error: true)
      return
    }
    isInstallingFFmpeg = true
    TerminalModel.shared.isOpen = true
    TerminalModel.shared.echo("$ brew install ffmpeg\n")
    Task {
      let res = await Shell.run(brew, ["install", "ffmpeg"], env: ["NONINTERACTIVE": "1"]) { chunk in
        TerminalModel.shared.echo(chunk)
      }
      isInstallingFFmpeg = false
      refreshFFmpeg()
      if res?.ok == true {
        Toast.shared.show("FFmpeg installed and ready.")
      } else {
        Toast.shared.show("FFmpeg installation failed. Check the terminal output.", error: true)
      }
    }
  }

  // MARK: - Recents & Progress

  public func clearRecents() {
    settings.clearRecents()
    server.setRecents(recents: [])
    Toast.shared.show("Cleared recent videos and saved positions.")
  }

  public func removeRecent(_ item: RecentVideo) {
    settings.removeRecent(path: item.path)
    server.setRecents(recents: settings.recents)
  }

  // MARK: - Global Shortcut

  private func registerShortcut() {
    guard let s = shortcut else {
      hotKey.unregister()
      shortcutWorks = true
      return
    }
    shortcutWorks = hotKey.register(keyCode: s.keyCode, modifiers: s.modifiers)
  }

  @discardableResult
  public func setShortcut(_ new: KeyShortcut?) -> Bool {
    if hotKeyEnabled, let new {
      guard hotKey.register(keyCode: new.keyCode, modifiers: new.modifiers) else {
        if let old = shortcut { hotKey.register(keyCode: old.keyCode, modifiers: old.modifiers) }
        return false
      }
    } else if hotKeyEnabled {
      hotKey.unregister()
    }
    shortcut = new
    shortcutWorks = true
    KeyShortcut.save(new, to: defaults, prefix: Self.shortcutPrefix)
    return true
  }

  public func pauseHotKey(_ pause: Bool) {
    guard hotKeyEnabled else { return }
    if pause { hotKey.unregister() } else { registerShortcut() }
  }

  // MARK: - From the server

  fileprivate func store(_ config: VideoPlayerConfigSnapshot) {
    settings.apply(config)
    server.patchApplied(config: settings.snapshot())
  }

  fileprivate func updateStats(_ newStats: ServerStats) { stats = newStats }
}

// MARK: - What only the app can do for the server

/// Called from the server's own threads, so waiting here holds up one request and nothing else.
private final class ServerHost: PlayerHost, @unchecked Sendable {
  @MainActor weak var owner: VideoPlayerModel?

  private func onMain(_ work: @escaping @MainActor (VideoPlayerModel) -> Void) {
    // In the order the server sent them, unlike tasks.
    DispatchQueue.main.async { MainActor.assumeIsolated { if let owner = self.owner { work(owner) } } }
  }

  func statsChanged(stats: ServerStats) { onMain { $0.updateStats(stats) } }
  func settingsChanged(config: PlayerConfig) { onMain { $0.store(config) } }
  func recentsChanged(recents: [RecentVideo]) { onMain { $0.settings.setRecents(recents) } }
  func log(event: String) { Diagnostics.event("videoplayer.stream", event) }

  func pickFile(kind: String) -> String? {
    final class Box: @unchecked Sendable { var path: String? }
    let (box, done) = (Box(), DispatchSemaphore(value: 0))
    Task { @MainActor in
      box.path = await owner?.pickFile(kind: kind)
      done.signal()
    }
    done.wait()
    return box.path
  }

  func wallpaperPath() -> String? {
    DispatchQueue.main.sync {
      (NSScreen.main ?? NSScreen.screens.first).flatMap { NSWorkspace.shared.desktopImageURL(for: $0)?.path }
    }
  }

  /// Uses macOS's own decoders, which know HEIC and every other format a wallpaper can have.
  func renderImage(path: String, side: UInt32, quality: Double) -> Data? {
    let options: [CFString: Any] = [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true,
      kCGImageSourceThumbnailMaxPixelSize: Int(side),
    ]
    let data = NSMutableData()
    guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
      let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
      let out = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)
    else { return nil }
    CGImageDestinationAddImage(out, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
    return CGImageDestinationFinalize(out) ? data as Data : nil
  }
}

public typealias FFmpegStatus = FfmpegStatus

extension FfmpegStatus {
  public var isReady: Bool { ffmpegPath != nil && ffprobePath != nil }
}

extension ServerStats {
  static let stopped = ServerStats(isRunning: false, port: 0, clientCount: 0, activeStreams: 0)
}
