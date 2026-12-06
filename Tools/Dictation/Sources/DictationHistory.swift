import AppKit
import KitbagCore
import SwiftUI

/// The History window: your recent dictations, available even while Dictation is switched off.
public enum DictationHistory {
  private static var window: NSWindow?

  @MainActor public static func show() {
    if window == nil {
      let w = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 440, height: 560),
        styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
        backing: .buffered, defer: false)
      w.title = String(localized: "Dictation History")
      w.titlebarAppearsTransparent = true
      w.isMovableByWindowBackground = true
      w.contentViewController = NSHostingController(rootView: HistoryWindowView())
      w.isReleasedWhenClosed = false
      w.setContentSize(NSSize(width: 440, height: 560))
      w.minSize = NSSize(width: 360, height: 360)
      w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
      w.level = .floating
      w.center()
      window = w
    }
    NSApp.activate(ignoringOtherApps: true)
    window?.makeKeyAndOrderFront(nil)
  }
}

private struct HistoryWindowView: View {
  @ObservedObject private var stats = DictationStats.shared

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack {
        Text("Dictation History").font(.title3.weight(.semibold))
        Spacer()
        if !stats.history.isEmpty {
          Button("Clear", role: .destructive) { clear() }.controlSize(.small)
        }
      }
      DictationHistoryList(height: nil)
      Text(footer)
        .font(.caption)
        .foregroundStyle(.secondary)
    }
    .padding(.horizontal, 18)
    .padding(.top, 34)
    .padding(.bottom, 14)
    .frame(minWidth: 360, minHeight: 360)
  }

  private var footer: LocalizedStringKey {
    let n = DictationStats.historyLimit
    return n == 0
      ? "History is off. Turn it on in Dictation settings."
      : "Keeps your last \(n) dictations. Change this in Dictation settings."
  }

  private func clear() {
    guard
      Shell.confirm(
        String(localized: "Clear dictation history?"),
        String(localized: "The text of your past dictations is removed. Your statistics stay."),
        action: String(localized: "Clear"))
    else { return }
    stats.clearHistory()
  }
}

/// The recent dictations, each with a copy button. Shared by the menu tab and the History window.
struct DictationHistoryList: View {
  /// Fixed height for the menu tab; nil fills the space it is given.
  var height: CGFloat?
  @ObservedObject var stats = DictationStats.shared
  @StateObject private var copied = UIBox<UUID?>(nil)

  var body: some View {
    let items = stats.history
    VStack(alignment: .leading, spacing: 6) {
      SectionEyebrow("Recent dictations")
      if items.isEmpty {
        VStack(spacing: 6) {
          Image(systemName: "text.bubble")
            .font(.system(size: 22, weight: .light))
            .foregroundStyle(.tertiary)
          Text(emptyText)
            .font(.caption)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, minHeight: height ?? 200)
      } else {
        ScrollView {
          LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(Array(items.enumerated()), id: \.element.id) { i, item in
              if i > 0 { Divider().opacity(0.4) }
              row(item)
            }
          }
        }
        .contentMargins(.trailing, 12, for: .scrollContent)  // keeps rows clear of the scroll bar
        .frame(height: height)
      }
    }
  }

  private var emptyText: LocalizedStringKey {
    let n = DictationStats.historyLimit
    return n == 0
      ? "History is off. Turn it on in Dictation settings."
      : "Nothing yet. Your last \(n) dictations show up here."
  }

  private func row(_ item: DictationSession) -> some View {
    HStack(alignment: .top, spacing: 8) {
      VStack(alignment: .leading, spacing: 2) {
        Text(item.text ?? "")
          .font(.callout)
          .lineLimit(height == nil ? 8 : 3)
          .textSelection(.enabled)
          .frame(maxWidth: .infinity, alignment: .leading)
        Text(item.date, format: .dateTime.month(.abbreviated).day().hour().minute())
          .font(.caption2)
          .foregroundStyle(.tertiary)
      }
      Button {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(item.text ?? "", forType: .string)
        withAnimation { copied.value = item.id }
        Task {
          try? await Task.sleep(nanoseconds: 1_200_000_000)
          withAnimation { if copied.value == item.id { copied.value = nil } }
        }
      } label: {
        Image(systemName: copied.value == item.id ? "checkmark" : "doc.on.doc")
          .font(.system(size: 12, weight: .medium))
          .foregroundStyle(copied.value == item.id ? KitbagUI.success : .secondary)
          .frame(width: 22, height: 22)
      }
      .buttonStyle(.plain)
      .help("Copy")
    }
    .padding(.vertical, 6)
  }
}
