import Foundation
import IOKit
import IOKit.hidsystem

/// Turns off the keys an event tap can't stop: the power button and Caps Lock act before any tap
/// sees them. macOS's own key remapping (what `hidutil` uses) runs earlier, so they are mapped to
/// nothing there. That mapping outlives the app, so what was added is saved and removed again on the
/// next launch if Kitbag crashed while locked. A restart also clears it.
@MainActor
final class HardwareKeyMute {
  typealias Mapping = [String: UInt64]

  nonisolated static let source = "HIDKeyboardModifierMappingSrc"
  nonisolated static let destination = "HIDKeyboardModifierMappingDst"
  nonisolated static let powerButton: UInt64 = 0xC_0000_0030
  nonisolated static let capsLock: UInt64 = 0x7_0000_0039
  nonisolated static let nothing: UInt64 = 0x7_0000_0000

  private static let property = "UserKeyMapping" as CFString
  private static let addedKey = "kitbag.keyboardcleaner.mutedKeys"
  private let defaults: UserDefaults

  init(defaults: UserDefaults = .standard) {
    self.defaults = defaults
    restore()  // left over from a crash
  }

  /// Returns false if any keyboard or button device refused, so the power button may still work.
  func mute() -> Bool {
    restore()
    let services = Self.keyServices()
    var added: [String: [UInt64]] = [:]
    var plans: [(IOHIDServiceClient, [Mapping])] = []
    for service in services {
      let current = Self.mappings(of: service)
      let keys = Self.keysToMute(in: current)
      guard !keys.isEmpty else { continue }
      added[Self.id(of: service)] = keys
      plans.append((service, Self.muting(keys, in: current)))
    }
    defaults.set(added, forKey: Self.addedKey)  // before the change, so a crash can't lose it
    var ok = !services.isEmpty
    for (service, mappings) in plans where !Self.set(mappings, on: service) { ok = false }
    return ok
  }

  func restore() {
    guard let added = defaults.dictionary(forKey: Self.addedKey) as? [String: [UInt64]] else { return }
    for service in Self.keyServices() {
      guard let keys = added[Self.id(of: service)] else { continue }
      _ = Self.set(Self.unmuting(keys, in: Self.mappings(of: service)), on: service)
    }
    defaults.removeObject(forKey: Self.addedKey)
  }

  // MARK: Mapping lists

  /// Keys the person already remapped themselves are left alone.
  nonisolated static func keysToMute(in current: [Mapping]) -> [UInt64] {
    [powerButton, capsLock].filter { key in !current.contains { $0[source] == key } }
  }

  nonisolated static func muting(_ keys: [UInt64], in current: [Mapping]) -> [Mapping] {
    current + keys.map { [source: $0, destination: nothing] }
  }

  nonisolated static func unmuting(_ keys: [UInt64], in current: [Mapping]) -> [Mapping] {
    current.filter { !(keys.contains($0[source] ?? 0) && $0[destination] == nothing) }
  }

  // MARK: Devices

  private static let client = IOHIDEventSystemClientCreateSimpleClient(kCFAllocatorDefault)

  /// Keyboards, plus button devices such as the Mac's power button.
  private static func keyServices() -> [IOHIDServiceClient] {
    let all = IOHIDEventSystemClientCopyServices(client) as? [IOHIDServiceClient] ?? []
    return all.filter {
      IOHIDServiceClientConformsTo($0, UInt32(kHIDPage_GenericDesktop), UInt32(kHIDUsage_GD_Keyboard)) != 0
        || IOHIDServiceClientConformsTo($0, UInt32(kHIDPage_Consumer), UInt32(kHIDUsage_Csmr_ConsumerControl)) != 0
    }
  }

  private static func id(of service: IOHIDServiceClient) -> String {
    "\(IOHIDServiceClientGetRegistryID(service))"
  }

  private static func mappings(of service: IOHIDServiceClient) -> [Mapping] {
    IOHIDServiceClientCopyProperty(service, property) as? [Mapping] ?? []
  }

  private static func set(_ mappings: [Mapping], on service: IOHIDServiceClient) -> Bool {
    IOHIDServiceClientSetProperty(service, property, mappings as CFArray)
  }
}
