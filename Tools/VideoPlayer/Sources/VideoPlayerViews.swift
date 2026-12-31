import AppKit
import KitbagCore
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Menu Bar Popover View

struct VideoPlayerMenuView: View {
  @ObservedObject var model: VideoPlayerModel
  @StateObject private var copied = UIBox(false)

  var body: some View {
    VStack(spacing: 10) {
      // Hero launch & status card
      VStack(alignment: .leading, spacing: 10) {
        HStack(spacing: 10) {
          StatusDot(
            color: model.stats.isRunning ? KitbagUI.success : .secondary,
            active: model.stats.isRunning,
            size: 7
          )
          VStack(alignment: .leading, spacing: 1.5) {
            Text(model.stats.isRunning ? "Server Running" : "Ready to Stream")
              .font(.callout.weight(.semibold))
            Text(statusSubtitle)
              .font(.caption)
              .foregroundStyle(.secondary)
              .lineLimit(1)
          }
          Spacer(minLength: 6)
          if model.stats.isRunning {
            Button {
              copyServerURL()
            } label: {
              Image(systemName: copied.value ? "checkmark" : "link")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(copied.value ? KitbagUI.success : .secondary)
                .frame(width: 24, height: 24)
                .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
            .buttonStyle(.plain)
            .hoverHighlight(cornerRadius: 6)
            .help("Copy local URL")

            Button {
              model.stopServer()
            } label: {
              Image(systemName: "stop.circle")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(KitbagUI.danger)
                .frame(width: 24, height: 24)
                .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
            .buttonStyle(.plain)
            .hoverHighlight(cornerRadius: 6, tint: KitbagUI.danger)
            .help("Stop local server and active streams")
          }
        }

        // Destination browser pill
        HStack(spacing: 8) {
          if let browser = model.effectiveBrowser {
            Image(nsImage: BrowserDiscovery.icon(for: browser.appURL, size: 16))
              .resizable()
              .frame(width: 16, height: 16)
          } else {
            Image(systemName: "globe")
              .font(.system(size: 12, weight: .medium))
              .foregroundStyle(.secondary)
          }
          Text("Opens in \(model.destinationBrowserName)")
            .font(.caption.weight(.medium))
            .foregroundStyle(.secondary)
            .lineLimit(1)
          Spacer(minLength: 4)
          Button("Change") {
            NotificationCenter.default.post(name: .kitbagOpenSettings, object: "videoplayer")
          }
          .buttonStyle(.plain)
          .font(.caption.weight(.medium))
          .foregroundStyle(Color.accentColor)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .background(
          Color.primary.opacity(0.045),
          in: RoundedRectangle(cornerRadius: KitbagUI.innerRadius, style: .continuous)
        )

        // Primary actions
        HStack(spacing: 8) {
          Button {
            model.openPlayer()
          } label: {
            HStack(spacing: 6) {
              if model.isStarting {
                ProgressView().controlSize(.mini)
              } else {
                Image(systemName: "play.fill")
                  .font(.system(size: 11.5, weight: .semibold))
              }
              Text("Open Player")
                .font(.callout.weight(.semibold))
            }
            .frame(maxWidth: .infinity)
          }
          .buttonStyle(.borderedProminent)
          .controlSize(.large)
          .disabled(model.isStarting)

          Button {
            model.chooseVideoAndOpen()
          } label: {
            Label("Choose…", systemImage: "film")
              .font(.callout.weight(.medium))
          }
          .buttonStyle(.bordered)
          .controlSize(.large)
          .disabled(model.isStarting)
          .help("Pick a local video file and open it in the browser")
        }
      }
      .card(padding: 11)

      // FFmpeg warning if missing
      if !model.ffmpegStatus.isReady {
        HStack(spacing: 8) {
          Image(systemName: "exclamationmark.triangle.fill")
            .foregroundStyle(KitbagUI.warning)
          VStack(alignment: .leading, spacing: 1) {
            Text("FFmpeg required for playback")
              .font(.caption.weight(.semibold))
            Text("Install via Homebrew in Video Player settings.")
              .font(.caption2)
              .foregroundStyle(.secondary)
          }
          Spacer(minLength: 4)
          Button("Setup") {
            NotificationCenter.default.post(name: .kitbagOpenSettings, object: "videoplayer")
          }
          .buttonStyle(.bordered)
          .controlSize(.mini)
        }
        .card(padding: 10, borderColor: KitbagUI.warning.opacity(0.5), borderWidth: 1)
      }

      // Recently played videos
      if !model.settings.recents.isEmpty {
        VStack(alignment: .leading, spacing: 6) {
          HStack {
            SectionEyebrow("Continue Watching")
            Spacer()
            Button("Clear") {
              if Shell.confirm(
                String(localized: "Clear Continue Watching?"),
                String(localized: "This also forgets where you stopped in each video."),
                action: String(localized: "Clear"))
              {
                model.clearRecents()
              }
            }
            .buttonStyle(.plain)
            .font(.caption2.weight(.medium))
            .foregroundStyle(.secondary)
            .hoverHighlight(cornerRadius: 5)
          }
          .padding(.horizontal, 4)

          VStack(spacing: 3) {
            ForEach(model.settings.recents.prefix(4)) { item in
              RecentRow(
                item: item,
                onPlay: { model.openPlayer(filePath: item.path, autoPlay: true) },
                onRemove: { model.removeRecent(item) }
              )
            }
          }
        }
        .card(padding: 10)
      }

      if let err = model.errorMessage {
        HStack(spacing: 6) {
          Image(systemName: "exclamationmark.triangle.fill")
            .foregroundStyle(KitbagUI.danger)
          Text(err)
            .font(.caption)
            .foregroundStyle(KitbagUI.danger)
            .fixedSize(horizontal: false, vertical: true)
          Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(
          KitbagUI.danger.opacity(0.1),
          in: RoundedRectangle(cornerRadius: 9, style: .continuous)
        )
      }
    }
  }

  private var statusSubtitle: String {
    if model.stats.isRunning {
      var parts = ["127.0.0.1:\(model.stats.port)"]
      if model.stats.clientCount > 0 {
        parts.append(
          "\(model.stats.clientCount) \(model.stats.clientCount == 1 ? "tab" : "tabs")")
      }
      if model.stats.activeStreams > 0 {
        parts.append(
          "\(model.stats.activeStreams) \(model.stats.activeStreams == 1 ? "stream" : "streams")")
      }
      return parts.joined(separator: " · ")
    }
    return "Starts on port \(model.settings.port) when opened"
  }

  private func copyServerURL() {
    guard let url = model.serverBaseURL else { return }
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(url.absoluteString, forType: .string)
    copied.value = true
    Task {
      try? await Task.sleep(nanoseconds: 1_400_000_000)
      copied.value = false
    }
  }

  private func handleDrop(_ providers: [NSItemProvider]) -> Bool {
    guard !providers.isEmpty else { return false }
    Task {
      var urls: [URL] = []
      for p in providers where p.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
        if let url = await loadFileURL(from: p) {
          urls.append(url)
        }
      }
      if !urls.isEmpty {
        _ = model.handleDroppedURLs(urls)
      }
    }
    return true
  }

  private func loadFileURL(from provider: NSItemProvider) async -> URL? {
    await withCheckedContinuation { cont in
      provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
        if let data = item as? Data, let url = URL(dataRepresentation: data, relativeTo: nil) {
          cont.resume(returning: url)
        } else if let url = item as? URL {
          cont.resume(returning: url)
        } else {
          cont.resume(returning: nil)
        }
      }
    }
  }
}

private struct RecentRow: View {
  let item: RecentVideo
  let onPlay: () -> Void
  let onRemove: () -> Void
  @StateObject private var hover = UIBox(false)

  var body: some View {
    HStack(spacing: 8) {
      Button(action: onPlay) {
        HStack(spacing: 8) {
          ZStack {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
              .fill(Color.accentColor.opacity(0.13))
              .frame(width: 26, height: 26)
            Image(systemName: "play.fill")
              .font(.system(size: 10, weight: .semibold))
              .foregroundStyle(Color.accentColor)
          }

          VStack(alignment: .leading, spacing: 3) {
            Text(item.name)
              .font(.caption.weight(.medium))
              .lineLimit(1)
              .truncationMode(.middle)

            if item.duration > 0 {
              HStack(spacing: 6) {
                GeometryReader { geo in
                  ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(0.1))
                    Capsule()
                      .fill(Color.accentColor)
                      .frame(width: max(4, geo.size.width * item.progress))
                  }
                }
                .frame(height: 3)

                Text(item.canResume ? Self.fmt(item.position) : Self.fmt(item.duration))
                  .font(.system(size: 10, design: .rounded).monospacedDigit())
                  .foregroundStyle(.secondary)
              }
            }
          }
          Spacer(minLength: 2)
        }
        .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
      }
      .buttonStyle(PressableStyle())

      if hover.value {
        Button(action: onRemove) {
          Image(systemName: "xmark")
            .font(.system(size: 9, weight: .bold))
            .foregroundStyle(.secondary)
            .frame(width: 18, height: 18)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .capsuleHoverHighlight()
        .help("Remove from recent list")
        .accessibilityLabel("Remove \(item.name) from recent list")
      }
    }
    .padding(.horizontal, 6)
    .padding(.vertical, 5)
    .hoverHighlight(cornerRadius: 8)
    .onHover { hover.value = $0 }
    .accessibilityAction(named: Text("Remove from recent list")) { onRemove() }
  }

  private static func fmt(_ seconds: Double) -> String {
    // Saved positions can be junk (huge or not a number); never trap converting them.
    let s = seconds.isFinite ? Int(min(max(seconds, 0), VideoMediaEngine.maxSeconds)) : 0
    let h = s / 3600
    let m = (s % 3600) / 60
    let rem = s % 60
    if h > 0 {
      return String(format: "%d:%02d:%02d", h, m, rem)
    }
    return String(format: "%d:%02d", m, rem)
  }
}
