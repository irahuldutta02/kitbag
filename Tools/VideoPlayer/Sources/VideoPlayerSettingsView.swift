import AppKit
import KitbagCore
import SwiftUI

/// The parts of the settings page, one shown at a time.
enum VideoSettingsTab: String, CaseIterable {
  case start, playback, look, subtitles, advanced

  var title: LocalizedStringKey {
    switch self {
    case .start: return "Start"
    case .playback: return "Playback"
    case .look: return "Appearance"
    case .subtitles: return "Subtitles"
    case .advanced: return "Advanced"
    }
  }
}

/// The Video Player page of the Kitbag window: whether it is ready, then one topic per tab.
struct VideoPlayerSettingsView: View {
  @ObservedObject var model: VideoPlayerModel
  @ObservedObject var settings: VideoPlayerSettings
  @StateObject private var tab: UIBox<VideoSettingsTab>
  @StateObject private var portText = UIBox("")

  init(model: VideoPlayerModel, settings: VideoPlayerSettings, tab: VideoSettingsTab = .start) {
    self.model = model
    self.settings = settings
    _tab = StateObject(wrappedValue: UIBox(tab))
  }

  var body: some View {
    Section {
      Picker("Section", selection: $tab.value) {
        ForEach(VideoSettingsTab.allCases, id: \.self) { Text($0.title).tag($0) }
      }
      .pickerStyle(.segmented)
      .labelsHidden()
      .controlSize(.large)
      .frame(maxWidth: .infinity)
      .onAppear {
        model.refresh()
        portText.value = String(settings.port)
      }
    }
    switch tab.value {
    case .start:
      statusSection
      openingSection
    case .playback: playbackSections
    case .look: lookSections
    case .subtitles: subtitlesSection
    case .advanced: advancedSections
    }
  }

  // MARK: Start

  private var statusSection: some View {
    let ready = model.ffmpegStatus.isReady || !model.ffmpegChecked
    return Section {
      HStack(spacing: 12) {
        Image(systemName: ready ? "checkmark.circle.fill" : "wrench.and.screwdriver.fill")
          .font(.system(size: 26))
          .foregroundStyle(ready ? KitbagUI.success : KitbagUI.warning)
          .frame(width: 32)
        titled(ready ? "Ready to play" : "Almost there", ready ? "Opens in \(model.destinationBrowserName)" : "Finish this step first.")
        Spacer()
        if ready {
          if model.started {
            Button("Choose Video…") { model.chooseVideoAndOpen() }
          }
          // Opening through the app starts Video Player first.
          Button("Open Player") { NotificationCenter.default.post(name: .kitbagOpenPopup, object: "videoplayer") }
            .buttonStyle(.borderedProminent)
        }
      }
      .padding(.vertical, 3)
      if !ready {
        HStack(spacing: 12) {
          Image(systemName: "exclamationmark.circle.fill").foregroundStyle(KitbagUI.warning).frame(width: 32)
          Text("Install FFmpeg")
          Spacer()
          installButton
        }
      }
      if let error = model.errorMessage {
        Label(error, systemImage: "exclamationmark.triangle.fill")
          .font(.callout).foregroundStyle(KitbagUI.danger)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
  }

  private var openingSection: some View {
    Section {
      Picker("Browser", selection: $settings.browserBundleID) {
        browserLabel(
          model.systemDefaultBrowser.map { String(localized: "Default (\($0.name))") } ?? String(localized: "Default"),
          model.systemDefaultBrowser?.appURL
        )
        .tag("")
        if !model.installedBrowsers.isEmpty {
          Divider()
          ForEach(model.installedBrowsers) { browserLabel($0.name, $0.appURL).tag($0.id) }
        }
      }
      if model.selectedBrowserMissing {
        Label("The chosen browser isn't installed, so the default one is used.", systemImage: "exclamationmark.triangle.fill")
          .font(.caption)
          .foregroundStyle(KitbagUI.warning)
      }
      LabeledContent("Video folder") {
        HStack(spacing: 8) {
          path(settings.defaultFolder)
          Button("Choose…") { model.chooseDefaultFolder() }.controlSize(.small)
          if settings.defaultFolder != "~/Movies" {
            Button("Reset") { settings.defaultFolder = "~/Movies" }.controlSize(.small)
          }
        }
      }
      ShortcutRecorderRow(
        "Open Video Player",
        current: model.shortcut,
        defaultShortcut: VideoPlayerModel.defaultShortcut, works: model.shortcutWorks,
        onPause: { model.pauseHotKey($0) },
        onSet: { model.setShortcut($0) }
      )
    }
  }

  @ViewBuilder private func browserLabel(_ name: String, _ app: URL?) -> some View {
    HStack(spacing: 6) {
      if let app {
        Image(nsImage: BrowserDiscovery.icon(for: app, size: 15))
      } else {
        Image(systemName: "globe")
      }
      Text(name)
    }
  }

  // MARK: Playback

  @ViewBuilder private var playbackSections: some View {
    Section {
      Picker("Quality", selection: $settings.defaultQuality) {
        ForEach(VideoQuality.allCases) { Text($0.title).tag($0) }
      }
      Picker("Speed", selection: $settings.defaultSpeed) {
        ForEach(VideoPlayerSettings.speedOptions, id: \.self) { Text(Self.formatSpeed($0)).tag($0) }
      }
      Picker("Skip forward and back", selection: $settings.skipSeconds) {
        ForEach(VideoPlayerSettings.skipOptions, id: \.self) { Text("\($0) seconds").tag($0) }
      }
      Picker("Audio language", selection: $settings.preferredAudioLanguage) {
        ForEach(VideoPlayerSettings.supportedLanguages) { Text($0.title).tag($0.id) }
      }
    }
    Section {
      Toggle(isOn: $settings.rememberPosition) {
        titled("Continue where I stopped", "Also keeps a list of recent videos")
      }
      if !settings.recents.isEmpty {
        LabeledContent("Recent videos") {
          HStack(spacing: 8) {
            Text("\(settings.recents.count)").monospacedDigit().foregroundStyle(.secondary)
            Button("Clear") {
              if Shell.confirm(
                String(localized: "Clear Continue Watching?"),
                String(localized: "This also forgets where you stopped in each video."),
                action: String(localized: "Clear"))
              {
                model.clearRecents()
              }
            }
            .controlSize(.small)
          }
        }
      }
    }
  }

  // MARK: Appearance

  @ViewBuilder private var lookSections: some View {
    Section {
      Picker("Theme", selection: $settings.theme) {
        ForEach(PlayerTheme.allCases) { Text($0.title).tag($0) }
      }
      .pickerStyle(.segmented)
      Picker("Background", selection: $settings.backgroundPreset) {
        ForEach(BackgroundPreset.allCases) { Text($0.title).tag($0) }
      }
      if settings.backgroundPreset == .custom {
        LabeledContent("Image") {
          HStack(spacing: 8) {
            path(
              settings.customBackgroundPath.isEmpty
                ? String(localized: "None") : URL(fileURLWithPath: settings.customBackgroundPath).lastPathComponent)
            Button("Choose…") { model.chooseCustomBackground() }.controlSize(.small)
          }
        }
      }
      slider("Dimming", $settings.backgroundDimming, 0...85, "%")
    }
    Section {
      Picker("Glass", selection: $settings.glassStyle) {
        ForEach(PlayerGlassStyle.allCases) { Text($0.title).tag($0) }
      }
      .pickerStyle(.segmented)
      slider("Transparency", $settings.glassTransparency, 0...100, "%")
      slider("Blur", $settings.glassBlur, 0...60, " px")
    }
    Section {
      Button("Reset Appearance") {
        settings.resetAppearanceDefaults()
        Toast.shared.show("Appearance reset to defaults.")
      }
      .controlSize(.small)
    }
  }

  private func slider(
    _ title: LocalizedStringKey, _ value: Binding<Double>, _ range: ClosedRange<Double>, _ unit: String
  ) -> some View {
    LabeledContent(title) {
      HStack(spacing: 10) {
        Slider(value: value, in: range).frame(width: 200)
        Text("\(Int(value.wrappedValue.rounded()))\(unit)")
          .font(.callout.monospacedDigit())
          .foregroundStyle(.secondary)
          .frame(width: 42, alignment: .trailing)
      }
    }
  }

  // MARK: Subtitles

  private var subtitlesSection: some View {
    Section {
      Picker("Show", selection: $settings.subtitleBehavior) {
        ForEach(SubtitleBehavior.allCases) { Text($0.title).tag($0) }
      }
      Picker("Size", selection: $settings.subtitleSize) {
        ForEach(SubtitleSize.allCases) { Text($0.title).tag($0) }
      }
      .pickerStyle(.segmented)
      Picker("Style", selection: $settings.subtitleStyle) {
        ForEach(SubtitleStyle.allCases) { Text($0.title).tag($0) }
      }
      LabeledContent("Adjust timing while playing") { Text("G and H keys") }
    }
  }

  // MARK: Advanced

  @ViewBuilder private var advancedSections: some View {
    Section("Server") {
      HStack(spacing: 8) {
        let running = model.stats.isRunning
        StatusDot(color: running ? KitbagUI.success : .secondary, active: running, size: 6.5)
        Text(running ? "Running" : "Stopped")
        Spacer()
        if running {
          Button("Stop") { model.stopServer() }.controlSize(.small)
        } else if model.started {
          Button("Start") { model.startServerManually() }.controlSize(.small)
        }
      }
      Toggle(isOn: Binding(
        get: { settings.serverMode == .alwaysOn }, set: { settings.serverMode = $0 ? .alwaysOn : .onDemand })
      ) {
        titled("Keep it running", "Otherwise it stops when you close the player")
      }
      LabeledContent("Port") {
        HStack(spacing: 8) {
          TextField("7077", text: $portText.value)
            .labelsHidden()
            .textFieldStyle(.roundedBorder)
            .font(.callout.monospacedDigit())
            .frame(width: 84)
            .onSubmit { commitPort() }
          if Int(portText.value) != settings.port {
            Button("Apply") { commitPort() }.controlSize(.small).buttonStyle(.borderedProminent)
          }
          if settings.port != 7077 {
            Button("Default") {
              settings.port = 7077
              portText.value = "7077"
            }
            .controlSize(.small)
          }
        }
      }
    }
    Section("Video engine") {
      LabeledContent("FFmpeg") {
        HStack(spacing: 8) {
          if model.ffmpegStatus.isReady {
            Image(systemName: "checkmark.circle.fill").foregroundStyle(KitbagUI.success)
            Text(model.ffmpegStatus.version ?? String(localized: "Installed"))
              .foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
          } else {
            installButton
          }
          Button("Check Again") { model.refreshFFmpeg() }.controlSize(.small)
        }
      }
      LabeledContent("Location") {
        HStack(spacing: 8) {
          path(
            settings.customFFmpegPath.isEmpty
              ? model.ffmpegStatus.ffmpegPath ?? String(localized: "Automatic") : settings.customFFmpegPath)
          Button("Choose…") { model.chooseCustomFFmpeg() }.controlSize(.small)
          if !settings.customFFmpegPath.isEmpty {
            Button("Automatic") {
              settings.customFFmpegPath = ""
              model.refreshFFmpeg()
            }
            .controlSize(.small)
          }
        }
      }
      Toggle(isOn: $settings.hardwareAcceleration) {
        titled("Hardware acceleration", "Faster, and easier on the battery")
      }
    }
  }

  @ViewBuilder private var installButton: some View {
    if model.isInstallingFFmpeg {
      ProgressView().controlSize(.small)
      Text("Installing…").foregroundStyle(.secondary)
    } else {
      Button("Install") { model.installFFmpegViaHomebrew() }
        .controlSize(.small)
        .help("Installs FFmpeg with Homebrew")
    }
  }

  // MARK: Pieces

  private func titled(_ title: LocalizedStringKey, _ detail: LocalizedStringKey) -> some View {
    VStack(alignment: .leading, spacing: 2) {
      Text(title)
      Text(detail).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
  }

  private func path(_ text: String) -> some View {
    Text(text)
      .foregroundStyle(.secondary)
      .lineLimit(1)
      .truncationMode(.middle)
      .frame(maxWidth: 220, alignment: .trailing)
      .help(text)
  }

  private func commitPort() {
    let trimmed = portText.value.trimmingCharacters(in: .whitespacesAndNewlines)
    if let parsed = Int(trimmed), parsed >= 1024, parsed <= 65535 {
      settings.port = parsed
      portText.value = String(parsed)
      Toast.shared.show("Server port updated to \(parsed).")
    } else {
      portText.value = String(settings.port)
      Toast.shared.show("Enter a valid port between 1024 and 65535.", error: true)
    }
  }

  private static func formatSpeed(_ speed: Double) -> String {
    if speed == floor(speed) {
      return "\(Int(speed))×"
    }
    return "\(speed)×"
  }
}
