import AppKit
import KitbagCore
import SwiftUI

/// The tab in the menu pop-up (if shown).
struct DictationView: View {
  @ObservedObject var model: DictationModel
  @StateObject private var copied = UIBox(false)

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack(spacing: 10) {
        StatusDot(
          color: model.phase == .listening
            ? KitbagUI.danger : (model.phase == .processing ? KitbagUI.warning : KitbagUI.success),
          active: model.phase != .idle,
          size: 7
        )
        VStack(alignment: .leading, spacing: 1) {
          Text(statusTitle).font(.callout.weight(.semibold))
          Text(statusText).font(.caption).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.8)
        }
        Spacer()
        Button(model.phase == .listening ? "Stop" : "Start") { model.toggle() }
          .disabled(model.phase == .processing)
          .buttonStyle(.borderedProminent)
          .tint(model.phase == .listening ? KitbagUI.danger : Color.accentColor)
          .controlSize(.small)
      }

      HStack(spacing: 6) {
        Text("Shortcut").font(.caption).foregroundStyle(.secondary)
        KeycapBadge(model.settings.shortcut.display)
        Spacer()
        Button("Dashboard") { DictationDashboard.show() }
          .controlSize(.mini)
          .buttonStyle(.bordered)
      }

      TodaySummary()

      Divider().opacity(0.45)
      DictationHistoryList(height: 180)
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .card(padding: 11)
  }

  private struct TodaySummary: View {
    @ObservedObject var stats = DictationStats.shared
    var body: some View {
      let t = DictationSummary(stats.sessions(since: Calendar.current.startOfDay(for: Date())))
      Text(
        "Today: \(DashboardView.duration(t.speakSeconds)) · \(t.words) words · \(DashboardView.money(t.cost))"
      )
      .font(.caption)
      .foregroundStyle(.secondary)
    }
  }

  private var statusTitle: LocalizedStringKey {
    switch model.phase {
    case .idle: return "Ready to dictate"
    case .listening: return "Listening…"
    case .processing: return "Polishing…"
    }
  }

  private var statusText: LocalizedStringKey {
    switch model.phase {
    case .idle:
      return model.settings.shortcut.isFn
        ? "Hold Globe key anywhere to speak" : "Press shortcut anywhere to speak"
    case .listening: return "Press Esc to cancel"
    case .processing: return "Transcribing & cleaning up"
    }
  }
}
