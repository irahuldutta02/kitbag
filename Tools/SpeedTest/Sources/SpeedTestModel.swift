import KitbagCore
import Foundation

@MainActor
final class SpeedTestModel: ObservableObject {
  enum Phase: Equatable { case idle, ping, download, upload, done, failed }

  @Published private(set) var phase: Phase = .idle
  @Published private(set) var ping: Double?  // ms
  @Published private(set) var download: Double?  // Mbps
  @Published private(set) var upload: Double?
  @Published private(set) var live: Double = 0

  /// The measuring itself: Rust/core/src/speed_test.rs.
  private var test: SpeedTest?
  /// Identifies the current run: results of a cancelled or replaced run are dropped.
  private var generation = 0

  var isRunning: Bool { [.ping, .download, .upload].contains(phase) }

  /// Runs only when asked; nothing touches the network otherwise.
  func start() {
    guard !isRunning else { return }
    ping = nil
    download = nil
    upload = nil
    live = 0
    generation += 1
    let gen = generation
    let test = SpeedTest()
    self.test = test
    Task { await run(test, gen) }
  }

  func cancel() {
    generation += 1
    test?.stop()
    test = nil
    if isRunning { phase = .idle }
  }

  /// Stops any run and forgets all results (used when leaving the tab).
  func reset() {
    cancel()
    phase = .idle
    ping = nil
    download = nil
    upload = nil
    live = 0
  }

  private func run(_ test: SpeedTest, _ gen: Int) async {
    let listener = ProgressRelay { [weak self] v in
      if let self, self.generation == gen, self.isRunning { self.live = v }
    }
    let addresses = test.addresses()
    /// Nil when it failed or this run is no longer the current one.
    func step(_ next: Phase, _ address: String, _ work: @escaping @Sendable () -> Double?) async -> Double? {
      phase = next
      live = 0
      NetworkMonitor.note("Speed test \(next)", address)
      let result = await Shell.work("speed test") { _ in work() }
      guard gen == generation else { return nil }
      if result == nil { phase = .failed }
      return result
    }
    guard let p = await step(.ping, addresses[0], { test.ping() }) else { return }
    ping = p
    guard let d = await step(.download, addresses[1], { test.download(listener: listener) }) else { return }
    download = d
    guard let u = await step(.upload, addresses[2], { test.upload(listener: listener) }) else { return }
    upload = u
    live = 0
    phase = .done
  }
}
