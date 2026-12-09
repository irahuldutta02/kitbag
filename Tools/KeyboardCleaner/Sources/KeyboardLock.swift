import AppKit
import Carbon.HIToolbox
import KitbagCore

/// Swallows every key press system-wide while locked. The mouse and trackpad keep working, which is
/// how you unlock. The lock also ends by itself: after the chosen time, when the screen sleeps or
/// locks, and when Kitbag quits (macOS removes the tap with the process).
@MainActor
final class KeyboardLock: ObservableObject {
  static let durations = [30, 60, 120, 300]
  private static let secondsKey = "kitbag.keyboardcleaner.seconds"
  /// `NX_SYSDEFINED`: the event type of the brightness, volume and playback keys.
  private nonisolated static let systemDefined: UInt32 = 14
  private nonisolated static let mediaKeySubtype: Int16 = 8

  @Published private(set) var locked = false
  @Published private(set) var remaining = 0
  @Published private(set) var problem: String?
  @Published var seconds: Int {
    didSet { UserDefaults.standard.set(seconds, forKey: Self.secondsKey) }
  }

  private var tap: CFMachPort?
  private var source: CFRunLoopSource?
  private var timer: Timer?
  private var observers: [NSObjectProtocol] = []
  private var distributedObservers: [NSObjectProtocol] = []
  private var deadline = Date()

  init() {
    let saved = UserDefaults.standard.integer(forKey: Self.secondsKey)
    seconds = Self.durations.contains(saved) ? saved : 60
  }

  func lock() {
    guard !locked else { return }
    problem = nil
    // While a password field has secure input, keys never reach event taps, so nothing is blocked.
    guard !IsSecureEventInputEnabled() else {
      problem = String(
        localized: "A password field is active, so macOS won't let keys be blocked. Close it and try again.")
      return
    }
    guard installTap() else {
      problem = String(localized: "Couldn't lock the keyboard. Check Kitbag's Accessibility access.")
      return
    }
    locked = true
    deadline = Date().addingTimeInterval(Double(seconds))
    remaining = seconds
    let t = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated { self?.tick() }
    }
    RunLoop.main.add(t, forMode: .common)
    timer = t
    let center = NSWorkspace.shared.notificationCenter
    for name in [
      NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification,
      NSWorkspace.sessionDidResignActiveNotification,
    ] {
      observers.append(
        center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
          MainActor.assumeIsolated { self?.unlock() }
        })
    }
    // The Lock Screen shortcut (⌃⌘Q) leaves the display awake, so no sleep notice comes: this one does.
    distributedObservers.append(
      DistributedNotificationCenter.default().addObserver(
        forName: Notification.Name("com.apple.screenIsLocked"), object: nil, queue: .main
      ) { [weak self] _ in
        MainActor.assumeIsolated { self?.unlock() }
      })
  }

  func unlock() {
    timer?.invalidate()
    timer = nil
    observers.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
    observers = []
    distributedObservers.forEach { DistributedNotificationCenter.default().removeObserver($0) }
    distributedObservers = []
    if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
    if let tap {
      CGEvent.tapEnable(tap: tap, enable: false)
      CFMachPortInvalidate(tap)
    }
    source = nil
    tap = nil
    locked = false
  }

  private func tick() {
    let left = Int(deadline.timeIntervalSinceNow.rounded(.up))
    if left <= 0 { return unlock() }
    if left != remaining { remaining = left }
  }

  private func installTap() -> Bool {
    let types: [UInt32] = [
      CGEventType.keyDown.rawValue, CGEventType.keyUp.rawValue, CGEventType.flagsChanged.rawValue,
      Self.systemDefined,
    ]
    let mask = types.reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << $1) }
    let callback: CGEventTapCallBack = { _, type, event, refcon in
      if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        // Only a timeout is the system's doing; a tap switched off on purpose stays off.
        if type == .tapDisabledByTimeout, let refcon {
          let lock = Unmanaged<KeyboardLock>.fromOpaque(refcon).takeUnretainedValue()
          MainActor.assumeIsolated { lock.reenable() }
        }
        return Unmanaged.passUnretained(event)
      }
      let subtype =
        type.rawValue == KeyboardLock.systemDefined ? NSEvent(cgEvent: event)?.subtype.rawValue : nil
      return KeyboardLock.swallows(type.rawValue, subtype: subtype)
        ? nil : Unmanaged.passUnretained(event)
    }
    guard
      let port = CGEvent.tapCreate(
        tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
        eventsOfInterest: mask, callback: callback,
        userInfo: Unmanaged.passUnretained(self).toOpaque())
    else { return false }
    guard let runLoopSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0) else {
      CFMachPortInvalidate(port)
      return false
    }
    tap = port
    source = runLoopSource
    CFRunLoopAddSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
    CGEvent.tapEnable(tap: port, enable: true)
    return true
  }

  private func reenable() {
    guard locked, let tap else { return }
    CGEvent.tapEnable(tap: tap, enable: true)
  }

  /// Keys are swallowed; of the system events only the media keys are, the rest pass through.
  nonisolated static func swallows(_ type: UInt32, subtype: Int16?) -> Bool {
    type == systemDefined ? subtype == mediaKeySubtype : true
  }
}
