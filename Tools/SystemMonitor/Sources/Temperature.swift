import Darwin
import Foundation
import IOKit

/// A reading from the chip's on-die thermal sensors, in °C.
struct TemperatureReading: Equatable {
  var average: Double  // mean of the die sensors: the headline number
  var hottest: Double  // the single hottest sensor
  var sensors: Int
}

/// Reads the Apple Silicon thermal sensors through IOKit's HID event system (the same source the
/// system's own tools use). These entry points are not in the public headers, so they are looked up
/// at run time: if macOS ever removes them, the reading is simply nil and the UI falls back to the
/// public thermal state. Intel Macs expose no such sensors here, so they also get nil.
final class TemperatureSensor {
  private typealias Create = @convention(c) (CFAllocator?) -> Unmanaged<CFTypeRef>?
  private typealias SetMatching = @convention(c) (UnsafeRawPointer, CFDictionary) -> Int32
  private typealias CopyServices = @convention(c) (UnsafeRawPointer) -> Unmanaged<CFArray>?
  private typealias CopyProperty =
    @convention(c) (UnsafeRawPointer, CFString) -> Unmanaged<CFTypeRef>?
  private typealias CopyEvent =
    @convention(c) (UnsafeRawPointer, Int64, Int32, Int64) -> Unmanaged<CFTypeRef>?
  private typealias FloatValue = @convention(c) (UnsafeRawPointer, Int32) -> Double

  private static func symbol<T>(_ name: String) -> T? {
    dlsym(UnsafeMutableRawPointer(bitPattern: -2), name).map { unsafeBitCast($0, to: T.self) }  // RTLD_DEFAULT
  }

  private static let create: Create? = symbol("IOHIDEventSystemClientCreate")
  private static let setMatching: SetMatching? = symbol("IOHIDEventSystemClientSetMatching")
  private static let copyServices: CopyServices? = symbol("IOHIDEventSystemClientCopyServices")
  private static let copyProperty: CopyProperty? = symbol("IOHIDServiceClientCopyProperty")
  private static let copyEvent: CopyEvent? = symbol("IOHIDServiceClientCopyEvent")
  private static let floatValue: FloatValue? = symbol("IOHIDEventGetFloatValue")

  private static let temperatureEvent: Int64 = 15  // kIOHIDEventTypeTemperature
  private static let temperatureField: Int32 = 15 << 16

  private var client: CFTypeRef?
  private var services: [CFTypeRef] = []
  private var loaded = false

  /// Finds the sensors. Called lazily and again whenever polling restarts.
  func reload() {
    loaded = true
    services = []
    guard let create = Self.create, let setMatching = Self.setMatching,
      let copyServices = Self.copyServices, let copyProperty = Self.copyProperty,
      let c = create(kCFAllocatorDefault)?.takeRetainedValue()
    else { return }
    client = c
    let match: [String: Int] = ["PrimaryUsagePage": 0xff00, "PrimaryUsage": 5]
    _ = setMatching(Unmanaged.passUnretained(c).toOpaque(), match as CFDictionary)
    guard let all = copyServices(Unmanaged.passUnretained(c).toOpaque())?.takeRetainedValue()
      as? [CFTypeRef]
    else { return }
    // Die sensors ("PMU tdie1", "PMU2 tdie3"...) are the CPU/GPU/SoC temperature. Skip the battery,
    // NAND and calibration sensors, which would drag the figure away from what the chip is doing.
    services = all.filter { svc in
      guard
        let name = copyProperty(Unmanaged.passUnretained(svc).toOpaque(), "Product" as CFString)?
          .takeRetainedValue() as? String
      else { return false }
      return name.lowercased().contains("tdie")
    }
  }

  func read() -> TemperatureReading? {
    if !loaded { reload() }
    guard let copyEvent = Self.copyEvent, let floatValue = Self.floatValue else { return nil }
    var values: [Double] = []
    for svc in services {
      guard
        let event = copyEvent(Unmanaged.passUnretained(svc).toOpaque(), Self.temperatureEvent, 0, 0)?
          .takeRetainedValue()
      else { continue }
      let v = floatValue(Unmanaged.passUnretained(event).toOpaque(), Self.temperatureField)
      // Sensors report huge negative sentinels while asleep or unavailable.
      if v.isFinite, v > 0, v < 150 { values.append(v) }
    }
    return Self.reading(from: values)
  }

  /// Pure, for tests.
  static func reading(from values: [Double]) -> TemperatureReading? {
    guard !values.isEmpty, let hottest = values.max() else { return nil }
    return TemperatureReading(
      average: values.reduce(0, +) / Double(values.count), hottest: hottest, sensors: values.count)
  }
}
