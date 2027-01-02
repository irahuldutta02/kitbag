import Foundation
import IOKit
import IOKit.ps
import KitbagCore

struct BatteryInfo: Equatable {
  var percent: Double  // 0...1
  var charging: Bool
  var onAC: Bool
  var health: Double?  // maximum capacity vs design capacity, 0...1
  var cycles: Int?
}

struct SystemSnapshot: Equatable {
  var cpu: Double = 0  // 0...1
  var memoryUsed: UInt64 = 0
  var memoryTotal: UInt64 = 0
  var storageUsed: UInt64 = 0
  var storageTotal: UInt64 = 0
  var netDown: Double = 0  // bytes/s
  var netUp: Double = 0
  var battery: BatteryInfo?
  var temperature: TemperatureReading?
}

/// CPU, memory and network come from Rust; storage, battery and temperature from Apple's own
/// frameworks. No subprocesses.
struct SystemSampler {
  private let meter = LoadMeter()
  private var storage: (used: UInt64, total: UInt64) = (0, 0)
  private var ticks = 0
  private var health: (health: Double, cycles: Int?)?
  private let thermal = TemperatureSensor()

  mutating func sample(now: Date = Date()) -> SystemSnapshot {
    var s = SystemSnapshot()
    let load = meter.sample(now: now.timeIntervalSince1970)
    s.cpu = load.cpu
    (s.memoryUsed, s.memoryTotal) = (load.memoryUsed, load.memoryTotal)
    (s.netDown, s.netUp) = (load.netDown, load.netUp)
    // Storage changes slowly: refresh about every 15 samples.
    // Battery health changes even more slowly.
    if ticks % 15 == 0 {
      storage = Self.storage()
      health = Self.batteryHealth()
    }
    ticks += 1
    (s.storageUsed, s.storageTotal) = storage
    s.temperature = thermal.read()
    s.battery = Self.battery()
    s.battery?.health = health?.health
    s.battery?.cycles = health?.cycles
    return s
  }

  /// Forces storage/battery health to refresh on the next sample (call when polling restarts).
  mutating func reset() {
    ticks = 0
    thermal.reload()
  }

  static func storage() -> (used: UInt64, total: UInt64) {
    let keys: Set<URLResourceKey> = [
      .volumeTotalCapacityKey, .volumeAvailableCapacityForImportantUsageKey,
    ]
    guard let v = try? URL(fileURLWithPath: "/").resourceValues(forKeys: keys),
      let total = v.volumeTotalCapacity, let free = v.volumeAvailableCapacityForImportantUsage
    else { return (0, 0) }
    return (UInt64(max(0, Int64(total) - Int64(free))), UInt64(max(0, total)))
  }

  static func batteryHealth() -> (health: Double, cycles: Int?)? {
    let svc = IOServiceGetMatchingService(
      kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
    guard svc != 0 else { return nil }
    defer { IOObjectRelease(svc) }
    var props: Unmanaged<CFMutableDictionary>?
    guard IORegistryEntryCreateCFProperties(svc, &props, kCFAllocatorDefault, 0) == KERN_SUCCESS,
      let top = props?.takeRetainedValue() as? [String: Any]
    else { return nil }
    // Chip generations (M1...M5) and macOS versions put these keys at the top level, inside
    // BatteryData, or both, so look through every nested dictionary.
    func number(_ keys: String...) -> Double? {
      for key in keys {
        if let v = findNumber(key, in: top), v > 0 { return v }
      }
      return nil
    }
    return computeHealth(
      design: number("DesignCapacity"),
      nominal: number("NominalChargeCapacity"),
      rawMax: number("AppleRawMaxCapacity", "FullChargeCapacity"),
      maxCapacity: number("MaxCapacity"),
      cycles: findNumber("CycleCount", in: top).map { Int($0) })
  }

  /// First numeric value for `key`, checking this dictionary before the ones nested in it.
  private static func findNumber(_ key: String, in dict: [String: Any]) -> Double? {
    if let v = (dict[key] as? NSNumber)?.doubleValue { return v }
    for case let child as [String: Any] in dict.values {
      if let v = findNumber(key, in: child) { return v }
    }
    return nil
  }

  /// Health = how much charge the battery holds now versus when new, in the same units (mAh).
  /// The top-level `MaxCapacity` is a 0-100 charge scale on Apple Silicon (always 100), so it only
  /// counts as a capacity on Intel Macs, where it is in mAh. A missing cycle count stays unknown instead of showing 0.
  static func computeHealth(
    design: Double?, nominal: Double?, rawMax: Double?, maxCapacity: Double?, cycles: Int?
  ) -> (health: Double, cycles: Int?)? {
    guard let design, design >= 200 else { return nil }  // mAh; a tiny value means another unit
    let now = nominal ?? rawMax ?? (maxCapacity.flatMap { $0 > 100 ? $0 : nil })
    guard let now else { return nil }
    return (min(max(now / design, 0), 1), cycles)
  }

  static func battery() -> BatteryInfo? {
    guard let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
      let list = IOPSCopyPowerSourcesList(blob)?.takeRetainedValue() as? [CFTypeRef]
    else { return nil }
    for ps in list {
      guard
        let d = IOPSGetPowerSourceDescription(blob, ps)?.takeUnretainedValue() as? [String: Any],
        d[kIOPSTypeKey] as? String == kIOPSInternalBatteryType,
        let cur = d[kIOPSCurrentCapacityKey] as? Int, let max = d[kIOPSMaxCapacityKey] as? Int,
        max > 0
      else { continue }
      return BatteryInfo(
        percent: Double(cur) / Double(max),
        charging: d[kIOPSIsChargingKey] as? Bool ?? false,
        onAC: d[kIOPSPowerSourceStateKey] as? String == kIOPSACPowerValue,
        health: nil, cycles: nil)
    }
    return nil
  }
}
