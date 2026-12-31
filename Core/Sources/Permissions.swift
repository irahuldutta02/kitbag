import AVFoundation
import ApplicationServices
import CoreGraphics
import Speech
import SwiftUI

/// Everything Kitbag may ask macOS for. Each one is optional and only needed by the apps listed.
public enum Permission: String, CaseIterable, Identifiable {
  case accessibility, inputMonitoring, microphone, speechRecognition, camera, screenRecording

  public var id: String { rawValue }

  public var title: LocalizedStringKey {
    switch self {
    case .accessibility: return "Accessibility"
    case .inputMonitoring: return "Input Monitoring"
    case .microphone: return "Microphone"
    case .speechRecognition: return "Speech Recognition"
    case .camera: return "Camera"
    case .screenRecording: return "Screen Recording"
    }
  }

  /// What it is used for, and by which apps.
  public var purpose: LocalizedStringKey {
    switch self {
    case .accessibility:
      return "Paste dictated text and clipboard items where you type, lock the keyboard while you clean it, expand your snippets, and keep companion app windows out of the way."
    case .inputMonitoring: return "Hear the Globe (fn) key for Dictation and the Help Me Write keys, even when another app is in front."
    case .microphone: return "Dictation listens to your voice while you speak."
    case .speechRecognition: return "Dictation turns your speech into text with Apple's speech engine."
    case .camera: return "Mirror shows you in a small window, and Authenticator reads QR codes you hold up."
    case .screenRecording: return "Help Me Write reads the window you are writing in, and Authenticator reads a QR code on your screen."
    }
  }

  public var symbol: String {
    switch self {
    case .accessibility: return "accessibility"
    case .inputMonitoring: return "keyboard"
    case .microphone: return "mic.fill"
    case .speechRecognition: return "waveform"
    case .camera: return "camera.fill"
    case .screenRecording: return "rectangle.dashed.badge.record"
    }
  }

  var privacyPane: String {
    switch self {
    case .accessibility: return "Privacy_Accessibility"
    case .inputMonitoring: return "Privacy_ListenEvent"
    case .microphone: return "Privacy_Microphone"
    case .speechRecognition: return "Privacy_SpeechRecognition"
    case .camera: return "Privacy_Camera"
    case .screenRecording: return "Privacy_ScreenCapture"
    }
  }
}

public enum PermissionState {
  case granted
  /// Never asked, so the system prompt can still appear.
  case notDetermined
  /// Asked and refused: only System Settings can change it now.
  case denied
}

/// Reads and requests Kitbag's permissions. One shared instance keeps every view in step.
@MainActor
public final class PermissionCenter: ObservableObject {
  public static let shared = PermissionCenter()

  @Published public private(set) var states: [Permission: PermissionState] = [:]
  private let defaults: UserDefaults
  private let askedKey = "kitbag.permissions.asked"
  private var asked: Set<String>
  private var timer: Timer?
  private var watchers = 0
  private let guide = AccessibilityGuide()

  public init(defaults: UserDefaults = .standard) {
    self.defaults = defaults
    asked = Set(defaults.stringArray(forKey: askedKey) ?? [])
    refresh()
  }

  public func state(_ p: Permission) -> PermissionState { states[p] ?? .notDetermined }

  public var grantedCount: Int { Permission.allCases.filter { state($0) == .granted }.count }
  public var allGranted: Bool { grantedCount == Permission.allCases.count }

  public func refresh() {
    var next: [Permission: PermissionState] = [:]
    for p in Permission.allCases { next[p] = Self.read(p, asked: asked.contains(p.rawValue)) }
    if next != states { states = next }
  }

  private static func read(_ p: Permission, asked: Bool) -> PermissionState {
    func binary(_ granted: Bool) -> PermissionState { granted ? .granted : (asked ? .denied : .notDetermined) }
    func av(_ s: AVAuthorizationStatus) -> PermissionState {
      switch s {
      case .authorized: return .granted
      case .notDetermined: return .notDetermined
      default: return .denied
      }
    }
    switch p {
    case .accessibility: return binary(AXIsProcessTrusted())
    case .inputMonitoring: return binary(CGPreflightListenEventAccess())
    case .screenRecording: return binary(CGPreflightScreenCaptureAccess())
    case .microphone: return av(AVCaptureDevice.authorizationStatus(for: .audio))
    case .camera: return av(AVCaptureDevice.authorizationStatus(for: .video))
    case .speechRecognition:
      switch SFSpeechRecognizer.authorizationStatus() {
      case .authorized: return .granted
      case .notDetermined: return .notDetermined
      default: return .denied
      }
    }
  }

  /// Asks for one permission: the system prompt if it can still appear, otherwise System Settings.
  public func request(_ p: Permission) async {
    if state(p) == .granted { return }
    if state(p) == .denied { return openSettings(p) }
    switch p {
    case .accessibility: guide.begin { [weak self] in self?.refresh() }
    case .inputMonitoring: _ = CGRequestListenEventAccess()
    case .screenRecording: _ = CGRequestScreenCaptureAccess()
    case .microphone: _ = await AVCaptureDevice.requestAccess(for: .audio)
    case .camera: _ = await AVCaptureDevice.requestAccess(for: .video)
    case .speechRecognition:
      await withCheckedContinuation { c in SFSpeechRecognizer.requestAuthorization { _ in c.resume() } }
    }
    asked.insert(p.rawValue)
    defaults.set(Array(asked), forKey: askedKey)
    refresh()
  }

  /// Asks for everything that hasn't been asked yet, one after the other. Refused ones are left alone.
  public func requestAll() async {
    for p in Permission.allCases where state(p) == .notDetermined { await request(p) }
  }

  public func openSettings(_ p: Permission) {
    for link in [
      "x-apple.systempreferences:com.apple.preference.security?\(p.privacyPane)",
      "x-apple.systempreferences:com.apple.preference.security",
    ] {
      if let url = URL(string: link), NSWorkspace.shared.open(url) { return }
    }
  }

  /// Keeps statuses current while a page that shows them is open (people grant access in System Settings).
  public func startWatching() {
    watchers += 1
    refresh()
    guard timer == nil else { return }
    let t = Timer(timeInterval: 1.5, repeats: true) { [weak self] timer in
      MainActor.assumeIsolated {
        guard let self else { return timer.invalidate() }
        self.refresh()
      }
    }
    t.tolerance = 0.5
    RunLoop.main.add(t, forMode: .common)
    timer = t
  }

  /// Several pages can watch at once; the timer stops only when the last one goes away.
  public func stopWatching() {
    watchers = max(0, watchers - 1)
    guard watchers == 0 else { return }
    timer?.invalidate()
    timer = nil
  }
}
