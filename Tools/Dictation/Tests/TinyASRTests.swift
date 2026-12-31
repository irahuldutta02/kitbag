import XCTest

@testable import Dictation

final class TinyASRTests: XCTestCase {
  func testEveryLanguageHasAPackAndEnglishUsesTheTestedOne() {
    XCTAssertEqual(TinyASR.pack(for: "en")?.id, "en-ru-uk")
    XCTAssertEqual(TinyASR.pack(for: "hi")?.id, "hi-mr-ur")
    XCTAssertEqual(TinyASR.pack(for: "bn")?.id, "bn")  // its own pack over the six-language one
    XCTAssertNil(TinyASR.pack(for: "xx"))
    for language in TinyASR.languages { XCTAssertNotNil(TinyASR.pack(for: language.id)) }
    for pack in TinyASR.packs { XCTAssertEqual(pack.sha256.count, 64) }
  }

  @MainActor func testLanguageCodesAndWords() {
    XCTAssertEqual(TinyASRCapture.code(for: "uz", in: ["uz-Latn", "uz-Cyrl"]), "uz-Latn")
    XCTAssertEqual(TinyASRCapture.code(for: "EN", in: ["ru", "en"]), "en")
    XCTAssertEqual(TinyASRCapture.text(from: [("Hello", false), ("there.", false)]), "Hello there.")
    XCTAssertEqual(TinyASRCapture.text(from: [("你", false), ("好", true)]), "你好")
    XCTAssertEqual(TinyASRCapture.text(from: [("Not", false), ("yet...", false)]), "Not yet.")
  }

  func testRecordingIsCutInPausesOnly() {
    let voice = (0..<16_000).map { Float(sin(Double($0) * 0.1)) * 0.3 }
    let pause = [Float](repeating: 0, count: 9_600), breath = [Float](repeating: 0, count: 3_200)
    let audio = voice + breath + voice + pause + voice
    let pieces = TinyASRSegments.split(audio)
    XCTAssertEqual(pieces.count, 2)
    XCTAssertEqual(pieces.first?.lowerBound, 0)
    XCTAssertEqual(pieces.last?.upperBound, audio.count)
    XCTAssertEqual(pieces[0].upperBound, pieces[1].lowerBound)
    XCTAssertTrue((35_200...44_800).contains(pieces[0].upperBound))
    XCTAssertEqual(TinyASRSegments.split(pause), [0..<9_600])
    XCTAssertEqual(TinyASRSegments.split([]), [])
  }

  func testLanguageRuns() {
    typealias Guess = TinyASRSegments.Guess
    let bn = [Guess(language: "bn", share: 0.9), Guess(language: "en", share: 0.1)]
    let en = [Guess(language: "en", share: 0.9), Guess(language: "bn", share: 0.1)]
    let unsure = [Guess(language: "en", share: 0.5), Guess(language: "bn", share: 0.5)]
    let pieces = [0..<20_000, 20_000..<40_000, 40_000..<45_000, 45_000..<70_000, 70_000..<90_000]
    let runs = TinyASRSegments.runs(pieces, guesses: [bn, unsure, en, en, []], overall: bn)
    XCTAssertEqual(runs.map(\.range), [0..<45_000, 45_000..<90_000])  // short and unclear pieces stay
    XCTAssertEqual(runs.map { $0.languages[0] }, ["bn", "en"])
  }

  @MainActor func testOneLanguageBecomesAList() {
    let d = UserDefaults(suiteName: "kitbag.tinyasr.list.test")!
    d.removePersistentDomain(forName: "kitbag.tinyasr.list.test")
    d.set("hi", forKey: "dictation.tinyLanguage")
    let s = DictationSettings(defaults: d)
    XCTAssertEqual(s.tinyLanguages.first, "hi")
    s.tinyLanguages = ["bn", "en"]
    XCTAssertEqual(DictationSettings(defaults: d).tinyLanguages, ["bn", "en"])
    d.removePersistentDomain(forName: "kitbag.tinyasr.list.test")
  }

  @MainActor func testEngineChoiceSurvivesSwitching() {
    let d = UserDefaults(suiteName: "kitbag.tinyasr.test")!
    d.removePersistentDomain(forName: "kitbag.tinyasr.test")
    let s = DictationSettings(defaults: d)
    s.speechTab = "tinyasr"
    XCTAssertEqual(s.engine, "tinyasr")
    s.speechTab = "apple"
    XCTAssertEqual(s.engine, "apple")
    d.removePersistentDomain(forName: "kitbag.tinyasr.test")
  }
}
