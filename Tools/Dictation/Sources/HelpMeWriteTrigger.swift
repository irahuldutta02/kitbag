import AppKit
import CoreGraphics

/// Which keys, held on their own, open Help Me Write. Only right-hand modifiers are offered: the left
/// ones are part of too many everyday shortcuts.
enum HoldKeys: String, CaseIterable, Identifiable {
  case rightOption, rightCommand, rightCommandOption, rightControl, off

  var id: String { rawValue }

  /// The device-dependent bits macOS sets in an event's flags, one per physical modifier key.
  static let rightCommandBit: UInt64 = 0x10
  static let rightOptionBit: UInt64 = 0x40
  static let rightControlBit: UInt64 = 0x2000
  /// Every physical modifier: left/right control, shift, command, option, and fn.
  static let allBits: UInt64 = 0x1 | 0x2 | 0x4 | 0x8 | 0x10 | 0x20 | 0x40 | 0x2000 | 0x800000

  /// The bits that must be down, and nothing else. Zero never matches.
  var bits: UInt64 {
    switch self {
    case .rightOption: return Self.rightOptionBit
    case .rightCommand: return Self.rightCommandBit
    case .rightCommandOption: return Self.rightCommandBit | Self.rightOptionBit
    case .rightControl: return Self.rightControlBit
    case .off: return 0
    }
  }

  /// One for each key to hold.
  var keys: [String] {
    switch self {
    case .rightOption: return [String(localized: "Right ⌥")]
    case .rightCommand: return [String(localized: "Right ⌘")]
    case .rightCommandOption: return [String(localized: "Right ⌘"), String(localized: "Right ⌥")]
    case .rightControl: return [String(localized: "Right ⌃")]
    case .off: return []
    }
  }

  var display: String { self == .off ? String(localized: "Off") : keys.joined(separator: " + ") }
}

/// Turns raw modifier changes into Help Me Write gestures. Pure, so every ordering can be tested:
/// the owner feeds it events and runs the one timer it asks for.
struct HoldGesture {
  enum Action: Equatable {
    case startSpeak  // the speak keys have been held long enough to start listening
    case endSpeak  // ...and were let go: write it
    case cancelSpeak  // it was a shortcut or a tap after all: drop the recording
    case openType  // the type keys have been held on their own
    case typeReleased  // ...and were let go (safe to send ⌘C to the app now)
    case cancelType  // a key or click followed while they were still down: it was a shortcut
  }

  /// Held this long before listening starts, so ⌘⌥-something shortcuts don't record.
  static let speakDelay = 0.15
  /// Held this long before the type box opens, so typing ⌥-characters doesn't open it.
  static let typeDelay = 0.4
  /// A speak hold shorter than this is an accidental tap, not a request.
  static let minimumSpeak = 0.35

  private enum State: Equatable {
    case idle
    case armedSpeak, armedType  // waiting for the delay to pass
    case speaking(since: Double)
    case typing  // type box opened, keys still down
    case blocked  // something else happened: ignore everything until all keys are up
  }

  var speakKeys: HoldKeys
  var typeKeys: HoldKeys
  private var state = State.idle
  /// The type box was opened during this hold, so the owner still waits to hear how it ends.
  private var openedType = false
  /// When the timer the owner is running should fire; nil means none.
  private(set) var deadline: Double?

  init(speakKeys: HoldKeys, typeKeys: HoldKeys) {
    self.speakKeys = speakKeys
    self.typeKeys = typeKeys
  }

  /// True while any key that could be part of a gesture is being followed.
  var isActive: Bool { state != .idle }

  mutating func flags(_ raw: UInt64, at now: Double) -> [Action] {
    let held = raw & HoldKeys.allBits
    let wantsSpeak = speakKeys.bits != 0 && held == speakKeys.bits
    let wantsType = typeKeys.bits != 0 && held == typeKeys.bits
    switch state {
    case .idle:
      openedType = false
      if wantsSpeak { arm(.armedSpeak, now + Self.speakDelay) } else if wantsType { arm(.armedType, now + Self.typeDelay) }
    case .armedSpeak:
      if wantsSpeak { break }
      // The type keys can include the speak key, with one more arriving.
      if wantsType && !openedType {
        arm(.armedType, now + Self.typeDelay)
        break
      }
      // Let go early: a tap. Extra keys: some other shortcut.
      block(unless: held == 0)
      if openedType && held == 0 { return [.typeReleased] }
    case .armedType:
      if wantsType { break }
      // The second speak key arriving turns this into speak; anything else is not ours.
      if wantsSpeak { arm(.armedSpeak, now + Self.speakDelay) } else { block(unless: held == 0) }
    case .typing:
      if held == 0 {
        state = .idle
        return [.typeReleased]
      }
      // Adding the other key while the type box is up switches to speaking.
      if wantsSpeak { arm(.armedSpeak, now + Self.speakDelay) }
    case .speaking(let since):
      if wantsSpeak { break }
      let extra = held & ~speakKeys.bits != 0
      block(unless: held == 0)
      return [!extra && now - since >= Self.minimumSpeak ? .endSpeak : .cancelSpeak]
    case .blocked:
      if held == 0 { state = .idle }
    }
    return []
  }

  /// A normal key, a click or a scroll while the keys are down: it was never meant for us.
  mutating func otherInput() -> [Action] {
    switch state {
    case .idle, .blocked: return []
    case .speaking:
      block(unless: false)
      return [.cancelSpeak]
    case .armedSpeak, .armedType:
      block(unless: false)
      return openedType ? [.cancelType] : []
    case .typing:
      block(unless: false)
      return [.cancelType]
    }
  }

  mutating func timer(at now: Double) -> [Action] {
    guard let due = deadline, now >= due else { return [] }
    deadline = nil
    switch state {
    case .armedSpeak:
      state = .speaking(since: now)
      return [.startSpeak]
    case .armedType:
      state = .typing
      openedType = true
      return [.openType]
    default: return []
    }
  }

  mutating func reset() {
    state = .idle
    deadline = nil
  }

  private mutating func arm(_ next: State, _ due: Double) {
    state = next
    deadline = due
  }

  private mutating func block(unless allUp: Bool) {
    state = allUp ? .idle : .blocked
    deadline = nil
  }
}

/// Listens to the whole keyboard for the hold gestures, through an event tap that only looks. Like
/// `FnKeyWatcher`, it revives a tap macOS has switched off and recovers from a lost key-up.
@MainActor
final class HoldKeyWatcher {
  var onAction: ((HoldGesture.Action) -> Void)?
  private var gesture = HoldGesture(speakKeys: .off, typeKeys: .off)
  private final class TapBox { weak var watcher: HoldKeyWatcher? }
  private var tapBox: Unmanaged<TapBox>?
  private var tap: CFMachPort?
  private var source: CFRunLoopSource?
  private var watchdog: Timer?
  private var delay: Timer?
  private var running = false

  func start(speakKeys: HoldKeys, typeKeys: HoldKeys) {
    stop()
    guard speakKeys != .off || typeKeys != .off else { return }
    gesture = HoldGesture(speakKeys: speakKeys, typeKeys: typeKeys)
    running = true
    installTap()
    let wd = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated { self?.check() }
    }
    wd.tolerance = 0.5
    RunLoop.main.add(wd, forMode: .common)
    watchdog = wd
  }

  func stop() {
    running = false
    removeTap()
    watchdog?.invalidate()
    watchdog = nil
    delay?.invalidate()
    delay = nil
    gesture.reset()
  }

  private static var now: Double { ProcessInfo.processInfo.systemUptime }

  private func deliver(_ actions: [HoldGesture.Action]) {
    scheduleDelay()
    actions.forEach { onAction?($0) }
  }

  private func scheduleDelay() {
    delay?.invalidate()
    delay = nil
    guard let due = gesture.deadline else { return }
    let t = Timer(timeInterval: max(0.01, due - Self.now), repeats: false) { [weak self] _ in
      MainActor.assumeIsolated {
        guard let self else { return }
        self.deliver(self.gesture.timer(at: Self.now))
      }
    }
    RunLoop.main.add(t, forMode: .common)
    delay = t
  }

  private func installTap() {
    guard tap == nil else { return }
    let types: [CGEventType] = [.flagsChanged, .keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel]
    let mask = types.reduce(CGEventMask(0)) { $0 | CGEventMask(1 << $1.rawValue) }
    let callback: CGEventTapCallBack = { _, type, event, refcon in
      guard let refcon, let watcher = Unmanaged<TapBox>.fromOpaque(refcon).takeUnretainedValue().watcher else {
        return Unmanaged.passUnretained(event)
      }
      // The tap sits on the main run loop, so this runs on the main thread.
      switch type {
      case .tapDisabledByTimeout, .tapDisabledByUserInput:
        MainActor.assumeIsolated { watcher.reenable() }
      case .flagsChanged:
        let flags = event.flags.rawValue
        MainActor.assumeIsolated { watcher.deliver(watcher.gesture.flags(flags, at: HoldKeyWatcher.now)) }
      default:
        // Kitbag's own synthetic keys (the ⌘C that reads a selection) don't count as typing.
        if event.getIntegerValueField(.eventSourceUnixProcessID) != Int64(getpid()) {
          MainActor.assumeIsolated {
            if watcher.gesture.isActive { watcher.deliver(watcher.gesture.otherInput()) }
          }
        }
      }
      return Unmanaged.passUnretained(event)
    }
    let box = TapBox()
    box.watcher = self
    let retained = Unmanaged.passRetained(box)
    guard
      let port = CGEvent.tapCreate(
        tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly,
        eventsOfInterest: mask, callback: callback, userInfo: retained.toOpaque())
    else {  // no permission yet; the watchdog tries again
      retained.release()
      return
    }
    tapBox = retained
    tap = port
    source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0)
    CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
    CGEvent.tapEnable(tap: port, enable: true)
  }

  private func removeTap() {
    if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
    if let tap {
      CGEvent.tapEnable(tap: tap, enable: false)
      CFMachPortInvalidate(tap)
    }
    source = nil
    tap = nil
    tapBox?.release()
    tapBox = nil
  }

  private func reenable() {
    if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
  }

  private func check() {
    guard running else { return }
    if let tap, !CGEvent.tapIsEnabled(tap: tap) { removeTap() }
    installTap()
    // A missed key-up would leave the gesture stuck: trust what macOS says is held now.
    if gesture.isActive,
      CGEventSource.flagsState(.combinedSessionState).intersection([.maskCommand, .maskAlternate, .maskControl]).isEmpty
    {
      deliver(gesture.flags(0, at: Self.now))
    }
  }
}
