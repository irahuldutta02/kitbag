import AppKit
import Foundation
import KitbagCore
import Testing

@testable import VideoPlayer

@Suite(.serialized)
final class VideoPlayerTests {
  private func makeDefaults() -> UserDefaults {
    UserDefaults(suiteName: "kitbag.videoplayer.tests.\(UUID().uuidString)")!
  }

  // MARK: - Settings Persistence & Sync

  @MainActor
  @Test func settingsPersistAndBumpVersionOnPatch() {
    let defaults = makeDefaults()
    let s1 = VideoPlayerSettings(defaults: defaults)
    let v0 = s1.configVersion

    s1.browserBundleID = "com.google.Chrome"
    s1.defaultQuality = .enhance
    s1.skipSeconds = 15
    s1.port = 8088
    s1.theme = .light
    s1.setRecents([
      RecentVideo(path: "/tmp/demo.mkv", name: "demo.mkv", position: 120, duration: 600, lastPlayedAt: 7.5)
    ])

    #expect(s1.configVersion > v0)
    #expect(s1.recents.count == 1)
    #expect(s1.recents[0].canResume == true)

    let s2 = VideoPlayerSettings(defaults: defaults)
    #expect(s2.browserBundleID == "com.google.Chrome")
    #expect(s2.defaultQuality == .enhance)
    #expect(s2.skipSeconds == 15)
    #expect(s2.port == 8088)
    #expect(s2.theme == .light)
    #expect(s2.recents.count == 1)
    #expect(s2.recents[0].position == 120)

    // Patch from web UI updates settings & bumps configVersion
    let vBeforePatch = s2.configVersion
    s2.apply(
      applyPlayerPatch(
        config: s2.snapshot(), patch: PlayerPatch(glassStyle: "tinted", glassBlur: 44, backgroundPreset: "aurora")))
    #expect(s2.glassStyle == .tinted)
    #expect(s2.glassBlur == 44)
    #expect(s2.backgroundPreset == .aurora)
    #expect(s2.configVersion == vBeforePatch + 1)
  }

  /// The page may pick anything that Settings offers: both lists have to agree.
  @MainActor
  @Test func serverKnowsEveryOption() {
    let now = VideoPlayerSettings(defaults: makeDefaults()).snapshot()
    func after(_ patch: PlayerPatch) -> PlayerConfig { applyPlayerPatch(config: now, patch: patch) }
    for v in PlayerTheme.allCases { #expect(after(PlayerPatch(theme: v.rawValue)).theme == v.rawValue) }
    for v in PlayerGlassStyle.allCases { #expect(after(PlayerPatch(glassStyle: v.rawValue)).glassStyle == v.rawValue) }
    for v in BackgroundPreset.allCases {
      #expect(after(PlayerPatch(backgroundPreset: v.rawValue)).backgroundPreset == v.rawValue)
    }
    for v in SubtitleSize.allCases { #expect(after(PlayerPatch(subtitleSize: v.rawValue)).subtitleSize == v.rawValue) }
    for v in SubtitleStyle.allCases { #expect(after(PlayerPatch(subtitleStyle: v.rawValue)).subtitleStyle == v.rawValue) }
    for v in VideoQuality.allCases { #expect(after(PlayerPatch(defaultQuality: v.rawValue)).defaultQuality == v.rawValue) }
    for v in VideoPlayerSettings.speedOptions { #expect(after(PlayerPatch(defaultSpeed: v)).defaultSpeed == v) }
    for v in VideoPlayerSettings.skipOptions {
      #expect(after(PlayerPatch(skipSeconds: Int64(v))).skipSeconds == Int64(v))
    }
  }

  // MARK: - The whole way: model, server and page

  @MainActor
  private func startedModel() async throws -> (VideoPlayerModel, String, URLSession) {
    let defaults = makeDefaults()
    defaults.set(20_000 + Int.random(in: 0..<20_000), forKey: "kitbag.videoplayer.port")
    let model = VideoPlayerModel(defaults: defaults)
    model.start(registerHotKey: false)
    let port = try #require(await model.ensureServerRunning(keepAlive: true))
    return (model, "http://127.0.0.1:\(port)", URLSession(configuration: .ephemeral))
  }

  private func json(_ data: Data) throws -> [String: Any] {
    try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
  }

  @MainActor
  @Test func pageAndAppStayInStep() async throws {
    let (model, base, session) = try await startedModel()
    defer { model.stop() }
    let (_, early) = try await session.data(from: URL(string: "\(base)/api/config")!)
    #expect((early as? HTTPURLResponse)?.statusCode == 403)  // before the page handed out the token
    let (page, _) = try await session.data(from: URL(string: "\(base)/")!)
    #expect(String(decoding: page, as: UTF8.self).contains("Kitbag Video Player"))

    var change = URLRequest(url: URL(string: "\(base)/api/config")!)
    change.httpMethod = "POST"
    change.httpBody = Data(#"{"theme":"light","glassBlur":40}"#.utf8)
    let answer = try json(await session.data(for: change).0)
    #expect(answer["theme"] as? String == "light")

    var progress = URLRequest(url: URL(string: "\(base)/api/progress")!)
    progress.httpMethod = "POST"
    progress.httpBody = Data(#"{"path":"/tmp/Sample.mp4","position":95,"duration":300}"#.utf8)
    _ = try await session.data(for: progress)
    _ = try await session.data(from: URL(string: "\(base)/api/ping?id=tab1")!)
    try await Task.sleep(nanoseconds: 200_000_000)
    #expect(model.settings.theme == .light)
    #expect(model.settings.glassBlur == 40)
    #expect(model.settings.recents.map(\.position) == [95])
    #expect(model.stats.clientCount == 1)

    model.settings.theme = .dark  // and the other way
    let config = try json(await session.data(from: URL(string: "\(base)/api/config")!).0)
    #expect(config["theme"] as? String == "dark")
    #expect(config["configVersion"] as? Int == model.settings.configVersion)
  }

  @MainActor
  @Test func liveFFmpegProbeStreamAndSubtitles() async throws {
    let status = checkFfmpeg(custom: "")
    guard let ffmpeg = status.ffmpegPath, status.isReady else { return }

    let dir = FileManager.default.temporaryDirectory
      .appendingPathComponent("kitbag-ff-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let srt = dir.appendingPathComponent("test.srt")
    try "1\n00:00:00,000 --> 00:00:01,000\nHello Kitbag Cinema\n".write(to: srt, atomically: true, encoding: .utf8)
    let clip = dir.appendingPathComponent("clip.mkv")
    let made = await Shell.run(
      ffmpeg,
      [
        "-nostdin", "-y", "-v", "error", "-f", "lavfi", "-i", "testsrc2=s=320x180:d=3:r=30",
        "-f", "lavfi", "-i", "sine=frequency=440:duration=3", "-i", srt.path,
        "-c:v", "libx264", "-pix_fmt", "yuv420p", "-c:a", "aac", "-c:s", "srt", clip.path,
      ])
    #expect(made?.ok == true)

    let (model, base, session) = try await startedModel()
    defer { model.stop() }
    _ = try await session.data(from: URL(string: "\(base)/")!)
    func get(_ path: String) async throws -> (Data, HTTPURLResponse) {
      let (data, response) = try await session.data(from: URL(string: base + path)!)
      return (data, try #require(response as? HTTPURLResponse))
    }
    let file = clip.path.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed)!

    let probe = try json(await get("/api/probe?file=\(file)").0)
    #expect((probe["duration"] as? Double ?? 0) >= 2.8)
    #expect((probe["video"] as? [String: Any])?["codec"] as? String == "h264")
    #expect((probe["audio"] as? [Any])?.count == 1)
    #expect((probe["subs"] as? [Any])?.count == 1)

    let subtitles = String(decoding: try await get("/subs?file=\(file)&sid=1").0, as: UTF8.self)
    #expect(subtitles.contains("WEBVTT") && subtitles.contains("Hello Kitbag Cinema"))

    for query in ["q=orig&t=0", "q=enhance&t=0.2"] {  // copied, then converted
      let (data, response) = try await get("/stream?file=\(file)&aid=1&\(query)")
      #expect(response.statusCode == 200)
      #expect(response.value(forHTTPHeaderField: "Content-Type") == "video/mp4")
      for part in ["ftyp", "moov", "moof"] { #expect(data.range(of: Data(part.utf8)) != nil) }
    }

    let (thumbnail, response) = try await get("/api/thumb?file=\(file)")
    #expect(response.statusCode == 200 && NSImage(data: thumbnail) != nil)
    #expect(try json(await get("/api/keyframe?file=\(file)&t=2").0)["t"] as? Double != nil)
    var previews = try json(await get("/api/sprite-info?file=\(file)&start=1").0)
    for _ in 0..<50 where previews["done"] as? Bool != true {
      try await Task.sleep(nanoseconds: 100_000_000)
      previews = try json(await get("/api/sprite-info?file=\(file)").0)
    }
    #expect(previews["ready"] as? Int == 1)
    #expect(NSImage(data: try await get("/api/sprite?file=\(file)&n=0").0)?.size.width == 2000)
  }
}
