import AppKit
import Foundation
import os

/// Opt-in performance recorder. While it is on, Kitbag writes a plain-text log of what the app is
/// doing: CPU and memory of the app and of the programs it started, which threads are busy, what
/// the tools were doing, and stalls of the main thread. When CPU or memory spikes it also saves a
/// call-stack sample of the app. Send the log folder to whoever is fixing the problem.
///
/// Off by default; nothing is recorded or written while it is off.
/// The recording itself is done in Rust/core/src/diagnostics.rs.
@MainActor
public final class Diagnostics: ObservableObject {
  public static let shared = Diagnostics()

  @Published public private(set) var isRecording = false
  @Published public private(set) var startedAt: Date?
  @Published public private(set) var stoppedAt: Date?
  @Published public private(set) var samples: [DiagnosticsSample] = []
  @Published public private(set) var logSize: Int64 = 0
  @Published public private(set) var currentLogPath: String?

  /// Extra context for the log header (which tools are on, settings...). Set by the app.
  public var contextProvider: (() -> [String])?

  private var recorder: DiagnosticsRecorder?
  private var observers: [(NotificationCenter, NSObjectProtocol)] = []
  private let maxPoints = 1800  // an hour at one sample every two seconds

  public nonisolated static var folder: URL {
    FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
      .appendingPathComponent("Logs/Kitbag", isDirectory: true)
  }

  /// Recording is always off when Kitbag starts; the user turns it on when they want it.
  public func start() {
    guard !isRecording else { return }
    samples = []
    let host = Host()
    host.owner = self
    guard let recorder = try? DiagnosticsRecorder.start(folder: Self.folder.path, header: header, host: host) else { return }
    startedAt = Date()
    stoppedAt = nil
    isRecording = true
    self.recorder = recorder
    currentLogPath = recorder.path()
    Self.current.set(recorder)
    watchSystem()
    NetworkMonitor.shared.start()
    refreshSize()
  }

  public func stop() {
    guard isRecording else { return }
    isRecording = false
    stoppedAt = Date()
    Self.current.set(nil)
    NetworkMonitor.shared.stop()
    for (center, token) in observers { center.removeObserver(token) }
    observers = []
    recorder?.stop()
    recorder = nil
    refreshSize()
  }

  private var header: [String] {
    let (info, system) = (Bundle.main.infoDictionary, ProcessInfo.processInfo)
    return [
      "app: \(info?["CFBundleShortVersionString"] ?? "?") (\(info?["CFBundleVersion"] ?? "?"))  pid \(getpid())",
      "macOS: \(system.operatingSystemVersionString)  cores: \(system.activeProcessorCount)  RAM: \(system.physicalMemory / 1_048_576) MB",
      "low power mode: \(system.isLowPowerModeEnabled)  thermal: \(system.thermalState.rawValue)",
    ] + (contextProvider?() ?? [])
  }

  private func watchSystem() {
    let (app, system) = (NotificationCenter.default, NSWorkspace.shared.notificationCenter)
    let events: [(NotificationCenter, Notification.Name, String, String)] = [
      (app, NSApplication.didBecomeActiveNotification, "app", "became active"),
      (app, NSApplication.didResignActiveNotification, "app", "resigned active"),
      (system, NSWorkspace.willSleepNotification, "system", "going to sleep"),
      (system, NSWorkspace.didWakeNotification, "system", "woke from sleep"),
    ]
    observers = events.map { center, name, category, message in
      (center, center.addObserver(forName: name, object: nil, queue: nil) { _ in Self.event(category, message) })
    }
  }

  private final class Host: DiagnosticsHost, @unchecked Sendable {
    @MainActor weak var owner: Diagnostics?
    func sampled(sample: DiagnosticsSample) {
      DispatchQueue.main.async { MainActor.assumeIsolated { self.owner?.append(sample) } }
    }
    func askMain(beat: UInt64) {
      DispatchQueue.main.async { MainActor.assumeIsolated { self.owner?.recorder?.mainAnswered(beat: beat) } }
    }
  }

  private func append(_ s: DiagnosticsSample) {
    guard isRecording else { return }
    samples.append(s)
    if samples.count > maxPoints { samples.removeFirst(samples.count - maxPoints) }
    if samples.count % 5 == 0 { refreshSize() }
  }

  public func refreshSize() { logSize = diagnosticsSize(folder: Self.folder.path) }

  public var hasLog: Bool { currentLogPath.map { FileManager.default.fileExists(atPath: $0) } ?? false }

  public func revealInFinder() {
    try? FileManager.default.createDirectory(at: Self.folder, withIntermediateDirectories: true)
    if let p = currentLogPath, FileManager.default.fileExists(atPath: p) {
      NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: p)])
    } else {
      NSWorkspace.shared.open(Self.folder)
    }
  }

  /// Puts the log's text on the clipboard so it can be pasted into a chat. Very long logs keep the
  /// header and the most recent part.
  @discardableResult
  public func copyLogText() -> Bool {
    guard let text = currentLogPath.flatMap(diagnosticsText) else { return false }
    NSPasteboard.general.clearContents()
    return NSPasteboard.general.setString(text, forType: .string)
  }

  /// Puts the log file itself on the clipboard (paste it into Finder, Mail or a chat that takes files).
  @discardableResult
  public func copyLogFile() -> Bool {
    guard let p = currentLogPath, FileManager.default.fileExists(atPath: p) else { return false }
    NSPasteboard.general.clearContents()
    return NSPasteboard.general.writeObjects([URL(fileURLWithPath: p) as NSURL])
  }

  public func copyFolderPath() {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(Self.folder.path, forType: .string)
  }

  /// Deletes old logs (keeps the one being written or just finished).
  public func clearOldLogs() {
    clearDiagnostics(folder: Self.folder.path, keep: currentLogPath)
    refreshSize()
  }

  // MARK: Events from anywhere in the app (cheap no-op while recording is off)

  private nonisolated static let current = Current()

  /// Records one line such as `tool.visible systemmonitor`. Safe to call from any thread.
  public nonisolated static func event(_ category: String, _ message: @autoclosure () -> String) {
    current.value?.event(category: category, message: message())
  }

  /// The recorder while it is on. Looking costs almost nothing.
  private final class Current: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock<DiagnosticsRecorder?>(uncheckedState: nil)
    var value: DiagnosticsRecorder? { lock.withLockUnchecked { $0 } }
    func set(_ recorder: DiagnosticsRecorder?) { lock.withLockUnchecked { $0 = recorder } }
  }
}

extension DiagnosticsSample: Identifiable {
  public var id: Date { time }
}

/// Lock-protected, so checking it costs almost nothing.
final class DiagnosticsFlag: Sendable {
  private let on = OSAllocatedUnfairLock(initialState: false)
  var value: Bool { on.withLock { $0 } }
  func set(_ v: Bool) { on.withLock { $0 = v } }
}
