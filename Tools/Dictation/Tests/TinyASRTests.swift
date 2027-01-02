import XCTest

@testable import Dictation

final class TinyASRTests: XCTestCase {
  func testEveryLanguageHasAPackAndEnglishUsesTheTestedOne() {
    XCTAssertEqual(TinyASR.pack(for: "en")?.id, "en-ru-uk")
    XCTAssertEqual(TinyASR.pack(for: "hi")?.id, "hi-mr-ur")
    XCTAssertEqual(TinyASR.pack(for: "bn")?.id, "bn")  // its own pack over the six-language one
    XCTAssertNil(TinyASR.pack(for: "xx"))
    for language in TinyASR.languages { XCTAssertNotNil(TinyASR.pack(for: language.id)) }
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
