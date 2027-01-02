import Foundation
import KitbagCore
import Testing

@testable import QuickSearch

@MainActor @Suite struct QuickSearchTests {
  private func makeModel(_ source: SearchSource = SearchSource(items: [], menuTabs: [])) -> QuickSearchModel {
    let store = FileManager.default.temporaryDirectory.appendingPathComponent("kitbag-search-\(UUID().uuidString).json")
    return QuickSearchModel(
      source: { source }, store: store, defaults: UserDefaults(suiteName: "kitbag.search.tests.\(UUID().uuidString)")!)
  }

  @Test func opensWithCommandSpace() {
    #expect(makeModel().shortcut?.display == "⌘Space")
  }

  @Test func findsAndRunsWhatAToolOffers() throws {
    var ran = false
    let item = SearchItem(id: "x:1", title: "Deploy notes", kind: .snippet, symbol: "doc") { ran = true }
    let m = makeModel(SearchSource(items: [item], menuTabs: ["audio"]))
    m.reloadItems()
    m.query = "deploy"
    let hit = try #require(m.selected)
    #expect(hit.id == "x:1" && m.symbol(for: hit) == "doc")
    m.open(hit)
    #expect(ran)
    m.reloadItems()
    m.query = "audio"
    #expect(m.hits.first?.id == "kitbag:audio")
    m.query = "file shelf"  // that tool is off
    #expect(!m.hits.contains { $0.id == "kitbag:fileshelf" })
  }

  @Test func answersSumsAndFindsCommands() {
    let m = makeModel()
    m.reloadItems()
    m.query = "6*7"
    #expect(m.selected?.target == "42")
    m.query = "left half"
    #expect(m.selected?.title == "Left Half")
    m.move(-1)
    #expect(m.selection == m.hits.count - 1)  // wraps around
  }

  @Test func keepsQuickLinks() {
    let m = makeModel()
    m.setLinks([QuickLink(name: "Docs", keyword: "d", url: "https://x.test/?q={query}")])
    m.query = "d a b"
    #expect(m.selected?.target == "https://x.test/?q=a%20b")
  }

  @Test func showsNothingUntilSomethingIsTyped() {
    let m = makeModel()
    m.prepare()
    #expect(m.hits.isEmpty)
    m.query = "left half"
    #expect(!m.hits.isEmpty)
    m.query = ""
    #expect(m.hits.isEmpty)
    m.closed()
  }

  @Test func startsStopsAndOpensTheVideoPlayer() throws {
    var running = false
    let m = makeModel()
    m.switches = [
      ToolSwitch(
        id: "videoplayer", name: "Video Player", symbol: "play", isOn: true, error: nil,
        activity: { ToolActivity(isRunning: running) }, start: { running = true }, stop: { running = false }, set: { _ in })
    ]
    m.reloadItems()
    m.query = "video player"
    let hit = try #require(m.selected)
    #expect(hit.id == "kitbag:videoplayer" && m.activities[hit.id] == .stopped)
    #expect(m.actions(for: hit).map(\.title) == ["Open", "Start", "Settings"])
    #expect(m.perform("⌘↵") && running)
    #expect(m.activities[hit.id]?.isRunning == true)
    #expect(m.actions(for: hit).map(\.title) == ["Open", "Stop", "Settings"])
    #expect(m.perform("⌘↵") && !running)
  }

  @Test func offersToOpenTheFindersFolder() throws {
    let m = makeModel()
    m.reloadItems()
    m.show(folder: NSHomeDirectory() + "/Pictures")
    #expect(m.showsResults && m.hits.first?.title == "Open in Terminal")
    #expect(m.hits.allSatisfy { $0.subtitle == "~/Pictures" && $0.icon != nil })
    #expect(m.actions(for: try #require(m.selected)).map(\.title) == ["Open"])
    m.query = "open in term"
    #expect(m.selected?.id == "here:com.apple.Terminal" && m.selected?.icon?.hasSuffix("Terminal.app") == true)
    m.closed()
    #expect(!m.showsResults)
  }
}
