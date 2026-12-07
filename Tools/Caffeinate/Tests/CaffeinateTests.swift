import Foundation
import Testing

@testable import Caffeinate

@MainActor struct CaffeinateTests {
  private let defaults = UserDefaults(suiteName: "kitbag.tests.\(UUID().uuidString)")!

  @Test func timedSessionIsPickedUpUntilItRunsOut() throws {
    let model = CaffeinateModel(defaults: defaults)
    model.setMinutes(30)
    let now = Date()
    try model.begin(now: now)
    #expect(model.running)
    #expect(model.endDate == now.addingTimeInterval(1800))

    let later = CaffeinateModel(defaults: defaults)
    #expect(try later.resume(now: now.addingTimeInterval(60)))
    later.end()
    #expect(!later.running)
    #expect(try !later.resume())
    model.end()
  }

  @Test func expiredSessionIsNotResumed() throws {
    let model = CaffeinateModel(defaults: defaults)
    model.setMinutes(15)
    try model.begin(now: Date().addingTimeInterval(-3600))
    #expect(try !CaffeinateModel(defaults: defaults).resume())
    model.end()
  }

  @Test func remainingTime() {
    #expect(CaffeinateModel.remaining(30) == "<1m")
    #expect(CaffeinateModel.remaining(42 * 60) == "42m")
    #expect(CaffeinateModel.remaining(65 * 60) == "1h 05m")
  }
}
