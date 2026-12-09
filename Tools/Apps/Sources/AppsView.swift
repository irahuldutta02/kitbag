import KitbagCore
import SwiftUI

struct AppsView: View {
  @ObservedObject var model: AppsModel

  var body: some View {
    let groups = model.groupedVisible
    VStack(spacing: 8) {
      if groups.isEmpty {
        VStack(spacing: 8) {
          Image(systemName: "square.grid.2x2")
            .font(.system(size: 24, weight: .light))
            .foregroundStyle(.tertiary)
          Text("No apps selected")
            .font(.callout.weight(.semibold))
          Text("Choose which companion apps to manage in Settings ▸ Quick Toggle.")
            .font(.caption)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 18)
        .card()
      } else {
        VStack(alignment: .leading, spacing: 0) {
          ForEach(Array(groups.enumerated()), id: \.element.id) { gi, group in
            HStack(spacing: 4) {
              Image(systemName: group.symbol)
                .font(.system(size: 9, weight: .semibold))
              SectionEyebrow(group.title)
            }
            .foregroundStyle(.secondary)
            .padding(.horizontal, 4)
            .padding(.top, gi == 0 ? 0 : 8)
            .padding(.bottom, 2)
            ForEach(group.apps) { app in row(app) }
          }
        }
        .card(padding: 8)
      }

      if let n = model.notice {
        Label(n, systemImage: "exclamationmark.triangle.fill")
          .font(.caption)
          .foregroundStyle(KitbagUI.danger)
      }
    }
  }

  private func row(_ app: ManagedApp) -> some View {
    let installed = model.installed.contains(app.id)
    let on = model.running.contains(app.id)
    return HStack(spacing: 8) {
      Image(nsImage: model.icon(app, size: 22))
        .resizable()
        .frame(width: 22, height: 22)
        .opacity(installed ? 1 : 0.4)
      Text(app.name).font(.callout.weight(.medium)).lineLimit(1)
      StatusDot(color: on ? KitbagUI.success : .secondary.opacity(0.6), active: on, size: 5.5)
        .help(on ? "Running" : "Stopped")
      Spacer(minLength: 4)
      if model.busy.contains(app.id) { ProgressView().controlSize(.small) }
      Toggle(app.name, isOn: Binding(get: { on }, set: { model.set(app, on: $0) }))
        .labelsHidden()
        .toggleStyle(.switch)
        .controlSize(.small)
        .disabled(!installed || model.busy.contains(app.id))
    }
    .padding(.horizontal, 4)
    .padding(.vertical, 2)
    .hoverHighlight(cornerRadius: 7)
  }
}

/// Pick which apps the Apps tab lists, and open macOS's menu bar list.
struct AppsSettingsView: View {
  @ObservedObject var model: AppsModel

  var body: some View {
    ForEach(AppCategory.allCases) { category in
      let apps = AppsModel.catalog.filter { $0.category == category }
      if !apps.isEmpty {
        Section {
          ForEach(apps) { app in
            appRow(app)
          }
        } header: {
          Label(category.name, systemImage: category.symbol)
        }
      }
    }
  }

  /// The app and its switch on top, its options underneath. The switch only decides whether the app is
  /// listed in Quick Toggle; starting and stopping it is done from that list. Apps that aren't
  /// installed are shown but can't be switched.
  private func appRow(_ app: ManagedApp) -> some View {
    let installed = model.installed.contains(app.id)
    let shown = installed && !model.hidden.contains(app.id)
    let iconSize: CGFloat = 28
    let spacing: CGFloat = 10
    return VStack(alignment: .leading, spacing: 8) {
      HStack(spacing: spacing) {
        Image(nsImage: model.icon(app, size: iconSize))
          .resizable()
          .frame(width: iconSize, height: iconSize)
          .opacity(installed ? 1 : 0.4)
        VStack(alignment: .leading, spacing: 1) {
          Text(app.name)
          Text(installed ? (shown ? "Shown in Quick Toggle" : "Hidden") : "Not installed")
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        Spacer()
        Toggle(app.name, isOn: Binding(get: { shown }, set: { model.setShown(app, $0) }))
          .labelsHidden()
          .toggleStyle(.switch)
          .controlSize(.small)
          .disabled(!installed)
      }
      if installed && shown {
        appOptions(app).padding(.leading, iconSize + spacing)
      }
    }
    .padding(.vertical, 2)
  }

  private func appOptions(_ app: ManagedApp) -> some View {
    HStack(spacing: 16) {
      if app.background {
        Toggle(
          "Keep window hidden",
          isOn: Binding(
            get: { !model.windowAllowed.contains(app.id) },
            set: { model.setWindowAllowed(app, !$0) })
        )
        .help(
          "When on, \(app.name) runs in the background and its window is hidden whenever it pops up. Needs Accessibility access for Kitbag."
        )
      }
      Spacer(minLength: 0)
      if app.category != .utilities {
        Button("Menu bar icon…") { AppMenuIcon.openSystemSettings() }
          .help("Manage \(app.name)'s menu bar icon in System Settings")
      }
    }
    .toggleStyle(.checkbox)
    .controlSize(.small)
  }
}
