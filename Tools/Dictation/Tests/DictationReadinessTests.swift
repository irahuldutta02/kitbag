import XCTest

@testable import Dictation

final class DictationReadinessTests: XCTestCase {
  func testNothingToDoWhenEverythingIsReady() {
    XCTAssertEqual(DictationReadiness().issues, [])
  }

  func testMissingPermissionsComeFirst() {
    var r = DictationReadiness()
    r.microphone = false
    r.accessibility = false
    r.voiceReady = false
    XCTAssertEqual(r.issues, [.microphone, .accessibility, .voice])
  }

  func testSpeechRecognitionOnlyMattersForApplesClassicEngine() {
    var r = DictationReadiness()
    r.speechRecognition = false
    XCTAssertEqual(r.issues, [.speechRecognition])
    for engine in ["analyzer", "whisper", "tinyasr"] {
      r.engine = engine
      XCTAssertEqual(r.issues, [])
    }
  }

  func testTheSameMissingServiceIsReportedOnce() {
    var r = DictationReadiness()
    r.cleanupReady = false
    r.helpMeWriteOn = true
    r.helpMeWriteReady = false
    r.helpMeWriteSharesCleanup = true
    XCTAssertEqual(r.issues, [.cleanup])
    r.helpMeWriteSharesCleanup = false
    XCTAssertEqual(r.issues, [.cleanup, .helpMeWrite])
    r.helpMeWriteOn = false
    XCTAssertEqual(r.issues, [.cleanup])
  }

  func testGlobeKeyIsOnlyATipAndOnlyWhenUsed() {
    var r = DictationReadiness()
    r.globeKeyIsFree = false
    XCTAssertEqual(r.issues, [])
    r.usesGlobeKey = true
    XCTAssertEqual(r.issues, [.globeKey])
    XCTAssertTrue(DictationReadiness.Issue.globeKey.isOptional)
    XCTAssertFalse(DictationReadiness.Issue.microphone.isOptional)
  }
}
