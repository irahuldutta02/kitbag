import AppKit
import ApplicationServices
import KitbagCore
import SwiftUI

/// What the tab remembers while it is open.
@MainActor private final class TabState: ObservableObject {
  @Published var query = ""
  @Published var copied: UUID?
  /// Which copy the badge belongs to, so an older timer can't clear a newer badge.
  var copiedStamp = UUID()
  @Published var hovered: UUID?
  /// The row the arrow keys are on.
  @Published var selected: UUID?
}

@MainActor private final class TrustState: ObservableObject {
  @Published var trusted = AXIsProcessTrusted()
}

/// The tab in the menu pop-up: recording status, search, history, and Clear.
struct ClipboardView: View {
  @ObservedObject var model: ClipboardModel
  @StateObject private var ui = TabState()

  var body: some View {
    let items = model.filtered(ui.query)
    VStack(alignment: .leading, spacing: 9) {
      // Status strip
      HStack(spacing: 8) {
        StatusDot(
          color: model.paused ? KitbagUI.warning : KitbagUI.success,
          active: !model.paused,
          size: 7
        )
        VStack(alignment: .leading, spacing: 1) {
          Text(model.paused ? "History paused" : "Recording copies")
            .font(.callout.weight(.semibold))
          HStack(spacing: 4) {
            if model.paused {
              Text("New copies won't be saved").font(.caption).foregroundStyle(.secondary)
            } else if model.skippedPrivate {
              Label("Left out a private copy", systemImage: "eye.slash")
                .font(.caption).foregroundStyle(.secondary)
            } else {
              KeycapBadge(model.shortcut.display)
              Text("opens at cursor").font(.caption).foregroundStyle(.secondary)
            }
          }
        }
        Spacer(minLength: 4)
        Toggle(
          "Save what I copy",
          isOn: Binding(get: { !model.paused }, set: { model.paused = !$0 })
        )
        .toggleStyle(.switch)
        .controlSize(.small)
        .labelsHidden()
        .help(model.paused ? "Resume recording" : "Pause recording")
      }

      if !model.shortcutWorks {
        Label(
          "\(model.shortcut.display) is taken by another app. Pick another in Settings.",
          systemImage: "exclamationmark.triangle.fill"
        )
        .font(.caption)
        .foregroundStyle(KitbagUI.warning)
      }

      SearchFieldBar(
        "Search clipboard…", text: $ui.query, autoFocus: true,
        plainPlaceholder: String(localized: "Search clipboard…"),
        onSubmit: { if let item = selectedItem(in: items) { copy(item) } },
        onMove: { move($0, in: items) })

      if items.isEmpty {
        VStack(spacing: 6) {
          Image(systemName: ui.query.isEmpty ? "doc.on.clipboard" : "magnifyingglass")
            .font(.system(size: 22, weight: .light))
            .foregroundStyle(.tertiary)
          Text(ui.query.isEmpty ? "Nothing copied yet" : "No matches")
            .font(.callout)
            .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 22)
      } else {
        MeasuredScroll(maxHeight: 300, scrollTarget: ui.selected) {
          LazyVStack(spacing: 2) {
            ForEach(items) { item in row(item).id(item.id) }
          }
        }
      }

      if let undo = model.undoMessage {
        HStack(spacing: 8) {
          Image(systemName: "arrow.uturn.backward.circle").foregroundStyle(.secondary)
          Text(undo).font(.caption)
          Spacer()
          Button("Undo") { model.undoRemoval() }.controlSize(.small)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .accessibilityElement(children: .combine)
      }

      Divider().opacity(KitbagUI.dividerOpacity)

      HStack {
        Text(model.items.count == 1 ? "1 item" : "\(model.items.count) items")
          .font(.caption)
          .foregroundStyle(.secondary)
        Spacer()
        Menu {
          Button("Clear History (Keep Pinned)") { model.clear(keepPinned: true, undoable: true) }
          Button("Clear Everything…", role: .destructive) { clearEverything() }
        } label: {
          HStack(spacing: 3) {
            Text("Clear")
            Image(systemName: "chevron.down").font(.system(size: 8.5, weight: .bold))
          }
          .font(.caption.weight(.medium))
          .foregroundStyle(model.items.isEmpty ? .tertiary : .secondary)
          .padding(.horizontal, 7)
          .padding(.vertical, 3)
          .hoverHighlight(cornerRadius: 6)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .disabled(model.items.isEmpty)
      }
    }
    .card(padding: 11)
  }

  // MARK: Actions

  private func clearEverything() {
    let pinned = model.items.filter(\.pinned).count
    guard
      Shell.confirm(
        String(localized: "Clear the whole clipboard history?"),
        pinned > 0
          ? String(localized: "This includes \(pinned) pinned item(s).")
          : String(localized: "Everything you copied is removed."),
        action: String(localized: "Clear Everything"))
    else { return }
    model.clear(keepPinned: false, undoable: true)
  }

  private func selectedItem(in items: [ClipItem]) -> ClipItem? {
    items.first { $0.id == ui.selected } ?? items.first
  }

  private func move(_ step: Int, in items: [ClipItem]) {
    guard !items.isEmpty else { return }
    let i = items.firstIndex { $0.id == ui.selected } ?? (step > 0 ? -1 : items.count)
    ui.selected = items[max(0, min(items.count - 1, i + step))].id
  }

  private func copy(_ item: ClipItem) {
    model.copy(item)
    ui.copied = item.id
    let stamp = UUID()
    ui.copiedStamp = stamp
    Task {
      try? await Task.sleep(nanoseconds: 1_200_000_000)
      if ui.copiedStamp == stamp { ui.copied = nil }
    }
  }

  private func row(_ item: ClipItem) -> some View {
    ClipRow(model: model, item: item, detail: Self.detail(item))
      .overlay(alignment: .trailing) {
        if ui.copied == item.id {
          Label("Copied", systemImage: "checkmark")
            .font(.caption.weight(.semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(KitbagUI.success, in: Capsule())
            .padding(.trailing, 4)
        } else if ui.hovered == item.id || ui.selected == item.id {
          HStack(spacing: 2) {
            Button {
              model.togglePin(item.id)
            } label: {
              Image(systemName: item.pinned ? "pin.slash" : "pin")
                .font(.system(size: 11, weight: .medium))
                .frame(width: 22, height: 22)
                .contentShape(Circle())
            }
            .capsuleHoverHighlight()
            .help(item.pinned ? "Unpin" : "Pin to top")
            .accessibilityLabel(item.pinned ? "Unpin" : "Pin to top")

            Button {
              model.delete(item.id, undoable: true)
            } label: {
              Image(systemName: "trash")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(KitbagUI.danger)
                .frame(width: 22, height: 22)
                .contentShape(Circle())
            }
            .capsuleHoverHighlight(tint: KitbagUI.danger)
            .help("Delete")
            .accessibilityLabel("Delete")
          }
          .buttonStyle(.plain)
          .foregroundStyle(.secondary)
          .padding(.horizontal, 3)
          .padding(.vertical, 2)
          .background(.regularMaterial, in: Capsule())
          .padding(.trailing, 4)
        }
      }
      .background {
        if ui.hovered == item.id || ui.selected == item.id {
          RoundedRectangle(cornerRadius: 8, style: .continuous)
            .fill(Color.primary.opacity(ui.selected == item.id ? 0.11 : 0.075))
        }
      }
      .contentShape(Rectangle())
      .onTapGesture { copy(item) }
      .onHover { ui.hovered = $0 ? item.id : (ui.hovered == item.id ? nil : ui.hovered) }
      .help("Click to copy")
      .contextMenu {
        Button("Copy") { copy(item) }
        Button(item.pinned ? "Unpin" : "Pin to Top") { model.togglePin(item.id) }
        Divider()
        Button("Delete", role: .destructive) { model.delete(item.id, undoable: true) }
      }
      .accessibilityAddTraits(.isButton)
      .accessibilityAction(named: item.pinned ? "Unpin" : "Pin") { model.togglePin(item.id) }
      .accessibilityAction(named: "Delete") { model.delete(item.id, undoable: true) }
  }

  /// "Safari · 5 min. ago": where the copy came from and how old it is.
  private static func detail(_ item: ClipItem) -> String? {
    let ago = RelativeDateTimeFormatter()
    ago.unitsStyle = .abbreviated
    let when = -item.date.timeIntervalSinceNow < 5
      ? String(localized: "now") : ago.localizedString(for: item.date, relativeTo: Date())
    return [item.app, when].compactMap { $0 }.joined(separator: " · ")
  }
}

/// Keeps one permission guide for the life of the settings view (a plain property would be rebuilt on every refresh).
@MainActor
final class GuideHolder: ObservableObject { let guide = AccessibilityGuide() }

struct ClipboardSettingsView: View {
  @ObservedObject var model: ClipboardModel
  @StateObject private var access = TrustState()
  @StateObject private var guideHolder = GuideHolder()
  private var guide: AccessibilityGuide { guideHolder.guide }

  var body: some View {
    Toggle(
      "Save what I copy",
      isOn: Binding(get: { !model.paused }, set: { model.paused = !$0 })
    )
    Picker("Keep the last", selection: $model.limit) {
      ForEach(ClipboardModel.limits, id: \.self) { Text("\($0) items").tag($0) }
    }
    ShortcutRecorderRow(
      "Open the history",
      current: KeyShortcut(
        keyCode: model.shortcut.keyCode, modifiers: model.shortcut.modifiers,
        label: model.shortcut.label),
      defaultShortcut: KeyShortcut(
        keyCode: ClipShortcut.default.keyCode, modifiers: ClipShortcut.default.modifiers,
        label: ClipShortcut.default.label),
      allowsClear: false,
      onPause: { model.pauseHotKey($0) },
      onSet: { new in
        guard let new else { return false }
        return model.setShortcut(
          ClipShortcut(keyCode: new.keyCode, modifiers: new.modifiers, label: new.label))
      })
    LabeledContent("Paste into the app in front") {
      if access.trusted {
        Label("Allowed", systemImage: "checkmark.circle.fill").foregroundStyle(KitbagUI.success)
      } else {
        Button("Allow Accessibility…") { guide.begin { access.trusted = true } }
      }
    }
    .onDisappear { guide.close() }
  }
}
