import Foundation
import Testing

@testable import KeyboardCleaner

struct KeyboardCleanerTests {
  private typealias Mute = HardwareKeyMute

  private func map(_ from: UInt64, _ to: UInt64) -> Mute.Mapping {
    [Mute.source: from, Mute.destination: to]
  }

  @Test func swallowsKeysButNotMouseSystemEvents() {
    #expect(KeyboardLock.swallows(10, subtype: nil))
    for key: Int16 in [1, 8, 10] {
      #expect(KeyboardLock.swallows(KeyboardLock.systemDefined, subtype: key))
    }
    #expect(!KeyboardLock.swallows(KeyboardLock.systemDefined, subtype: 7))  // extra mouse buttons
    #expect(!KeyboardLock.swallows(KeyboardLock.systemDefined, subtype: nil))
  }

  @Test func mutingAndUnmutingKeepsOwnMappings() {
    let own = [map(0x7_0000_0064, 0x7_0000_0035)]
    let keys = Mute.keysToMute(in: own)
    #expect(keys == [Mute.powerButton, Mute.capsLock])
    let muted = Mute.muting(keys, in: own)
    #expect(muted.contains(map(Mute.powerButton, Mute.nothing)))
    #expect(Mute.unmuting(keys, in: muted) == own)
  }

  @Test func ownCapsLockMappingIsLeftAlone() {
    let own = [map(Mute.capsLock, 0x7_0000_00E0)]
    let keys = Mute.keysToMute(in: own)
    #expect(keys == [Mute.powerButton])
    #expect(Mute.unmuting(keys, in: Mute.muting(keys, in: own)) == own)
  }
}
