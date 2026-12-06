import KitbagCore
import SwiftUI

/// The Apps page: every Kitbag app in one list. The switch decides whether the app shows in the
/// Apps tab, the arrows set its place, and Settings opens that app's own page.
struct AppsArranger: View {
  @ObservedObject var layout: LauncherLayout
  @ObservedObject var nav: SettingsNav

  var body: some View {
    let apps = layout.all
    Section {
      ForEach(Array(apps.enumerated()), id: \.element.id) { index, app in
        row(app, isFirst: index == 0, isLast: index == apps.count - 1)
      }
    } header: {
      Text("Apps in the Apps tab")
    } footer: {
      Text("Turn an app off to hide it from the Apps tab. Use the arrows to set the order.")
    }
  }

  private func row(_ app: LauncherEntry, isFirst: Bool, isLast: Bool) -> some View {
    HStack(spacing: 12) {
      Look.tile(Image(systemName: app.symbol).font(.system(size: 13, weight: .medium)), app.tint, size: 28)
      Text(app.name).font(.callout.weight(.medium))
      Spacer(minLength: 8)
      if app.hasSettings {
        Button {
          nav.page = app.id
        } label: {
          Label("Settings", systemImage: "chevron.right")
            .labelStyle(TrailingIconLabelStyle())
        }
        .controlSize(.small)
      }
      HStack(spacing: 2) {
        arrow("chevron.up", disabled: isFirst) { layout.move(app.id, by: -1) }
        arrow("chevron.down", disabled: isLast) { layout.move(app.id, by: 1) }
      }
      Toggle("Show in Apps", isOn: Binding(
        get: { layout.isVisible(app.id) }, set: { layout.setVisible(app.id, $0) }))
        .labelsHidden()
        .toggleStyle(.switch)
    }
    .padding(.vertical, 2)
  }

  private func arrow(_ symbol: String, disabled: Bool, action: @escaping () -> Void) -> some View {
    Button(action: action) {
      Image(systemName: symbol)
        .font(.system(size: 10, weight: .bold))
        .frame(width: 22, height: 22)
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .foregroundStyle(disabled ? Color.secondary.opacity(0.4) : Color.secondary)
    .disabled(disabled)
  }
}

private struct TrailingIconLabelStyle: LabelStyle {
  func makeBody(configuration: Configuration) -> some View {
    HStack(spacing: 4) {
      configuration.title
      configuration.icon.font(.system(size: 9, weight: .bold))
    }
  }
}
