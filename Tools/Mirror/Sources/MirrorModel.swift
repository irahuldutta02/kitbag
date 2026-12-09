@preconcurrency import AVFoundation
import AppKit
import SwiftUI

/// Runs the camera for the Mirror window. The camera is on only while the window is open.
@MainActor
final class MirrorModel: ObservableObject {
  enum State: Equatable { case idle, starting, running, denied, noCamera, failed }

  @Published private(set) var state: State = .idle
  @Published var flipped = true  // a mirror shows you reversed, like a real one

  let session = AVCaptureSession()
  private let queue = DispatchQueue(label: "kitbag.mirror.session")
  private var startTask: Task<Void, Never>?
  private var run: Run?
  private var errorObserver: NSObjectProtocol?

  /// One attempt to start the camera. `stop()` marks it cancelled, which the work on the session
  /// queue checks before it turns the camera on (and right after), so a window closed in the middle
  /// of starting never leaves the camera running.
  private final class Run: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    var cancelled: Bool { lock.lock(); defer { lock.unlock() }; return flag }
    func cancel() { lock.lock(); flag = true; lock.unlock() }
  }

  static func openCameraSettings() {
    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera") {
      NSWorkspace.shared.open(url)
    }
  }

  func start() {
    guard state != .running, state != .starting else { return }
    state = .starting
    let attempt = Run()
    run = attempt
    startTask = Task { [weak self] in
      guard let self else { return }
      switch AVCaptureDevice.authorizationStatus(for: .video) {
      case .authorized: break
      case .notDetermined:
        let granted = await AVCaptureDevice.requestAccess(for: .video)
        guard !attempt.cancelled else { return }
        guard granted else { return self.state = .denied }
      default: return self.state = .denied
      }
      guard !attempt.cancelled else { return }
      guard let device = AVCaptureDevice.default(for: .video)
        ?? AVCaptureDevice.DiscoverySession(
          deviceTypes: [.builtInWideAngleCamera, .external], mediaType: .video, position: .unspecified
        ).devices.first
      else { return self.state = .noCamera }
      self.watchForErrors()

      // The session is configured, started and stopped only on its own queue.
      let s = self.session
      let result: State = await withCheckedContinuation { (c: CheckedContinuation<State, Never>) in
        self.queue.async {
          guard !attempt.cancelled else { return c.resume(returning: .idle) }
          // A different (or unplugged) camera than last time: swap the input.
          let current = s.inputs.compactMap { $0 as? AVCaptureDeviceInput }
          if current.count != 1 || current[0].device.uniqueID != device.uniqueID || !current[0].device.isConnected {
            s.beginConfiguration()
            current.forEach { s.removeInput($0) }
            s.sessionPreset = .high
            guard let input = try? AVCaptureDeviceInput(device: device), s.canAddInput(input) else {
              s.commitConfiguration()
              return c.resume(returning: .failed)
            }
            s.addInput(input)
            s.commitConfiguration()
          }
          s.startRunning()
          if attempt.cancelled {
            s.stopRunning()
            return c.resume(returning: .idle)
          }
          c.resume(returning: s.isRunning ? .running : .failed)
        }
      }
      guard !attempt.cancelled else { return }
      self.state = result
    }
  }

  func stop() {
    run?.cancel()
    run = nil
    startTask?.cancel()
    startTask = nil
    if let errorObserver { NotificationCenter.default.removeObserver(errorObserver) }
    errorObserver = nil
    let s = session
    queue.async { s.stopRunning() }  // after any start already queued, so the last word is "off"
    if state != .denied && state != .noCamera && state != .failed { state = .idle }
  }

  /// Another app taking the camera, or it being unplugged, stops the session: say so.
  private func watchForErrors() {
    if let errorObserver { NotificationCenter.default.removeObserver(errorObserver) }
    errorObserver = NotificationCenter.default.addObserver(
      forName: AVCaptureSession.runtimeErrorNotification, object: session, queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated {
        guard let self, self.state == .running || self.state == .starting else { return }
        self.state = .failed
      }
    }
  }
}
