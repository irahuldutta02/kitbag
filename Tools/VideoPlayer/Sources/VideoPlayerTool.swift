import KitbagCore
import SwiftUI

/// Local browser video player: plays MKV/MP4/MOV/HEVC files in your chosen browser with
/// audio track selection, subtitles, hardware transcoding, and live-synced Liquid Glass styling.
@MainActor
public final class VideoPlayerTool: KitbagTool {
  public static let descriptor = ToolDescriptor(
    id: "videoplayer",
    name: "Video Player",
    symbol: "play.rectangle.fill",
    showsMenuTab: false, listedInApps: true, appsCategory: "media", popsOut: true,
    ownsWindow: true,
    make: { VideoPlayerTool() }
  )

  private var model: VideoPlayerModel?
  public init() {}

  public func start() throws {
    let m = VideoPlayerModel()
    m.start()
    model = m
  }

  public func startForSettings() {
    let m = VideoPlayerModel()
    m.refresh()
    model = m
  }

  /// Switching Video Player on from Quick Toggle (or the Apps grid) starts the server straight away.
  public func switchedOnByUser() { model?.startServerAndKeep() }

  public var activity: ToolActivity {
    guard let model else { return .stopped }
    if model.isStarting { return ToolActivity(isRunning: true, detail: String(localized: "Starting…")) }
    guard model.stats.isRunning else {
      guard model.startFailed else { return .stopped }
      return ToolActivity(isRunning: false, detail: String(localized: "Couldn't start"))
    }
    let streams = model.stats.activeStreams
    return ToolActivity(isRunning: true, detail: streams > 0 ? String(localized: "Playing") : nil)
  }
  public func startService() { model?.startServerAndKeep() }

  /// Opening Video Player from the Apps grid goes straight to the player in your chosen browser.
  public func openWindow() { model?.openPlayer() }

  public func stop() {
    model?.stop()
    model = nil
  }

  public func menuVisibilityChanged(_ visible: Bool) {
    if visible { model?.refresh() }
  }

  public func makeMenuView() -> AnyView {
    guard let model else { return AnyView(EmptyView()) }
    return AnyView(VideoPlayerMenuView(model: model))
  }

  public func makeSettingsView() -> AnyView? {
    guard let model else { return nil }
    return AnyView(VideoPlayerSettingsView(model: model, settings: model.settings))
  }
}
