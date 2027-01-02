import KitbagCore
import SwiftUI

/// The apps on this Mac, or one app with everything that goes with it.
struct UninstallerView: View {
  @ObservedObject var model: UninstallerModel

  var body: some View {
    VStack(spacing: 10) {
      if let app = model.selected { AppDetail(model: model, app: app) } else { AppList(model: model) }
    }
    .frame(height: 470, alignment: .top)
    .dropDestination(for: URL.self) { urls, _ in
      guard let url = urls.first else { return false }
      model.open(path: url.path)
      return true
    }
  }
}

private struct Notice: View {
  let text: String
  var body: some View {
    Label(text, systemImage: "exclamationmark.triangle.fill")
      .font(.caption)
      .foregroundStyle(KitbagUI.warning)
      .frame(maxWidth: .infinity, alignment: .leading)
      .fixedSize(horizontal: false, vertical: true)
  }
}

private struct AppList: View {
  @ObservedObject var model: UninstallerModel

  var body: some View {
    HStack(spacing: 8) {
      SearchFieldBar("Search apps", text: $model.query, autoFocus: true, plainPlaceholder: String(localized: "Search apps")) {
        if let first = model.shown.first { model.open(first) }
      }
      Picker("Sort by", selection: $model.order) {
        Text("Name").tag(UninstallerModel.Order.name)
        Text("Size").tag(UninstallerModel.Order.size)
      }
      .pickerStyle(.segmented)
      .labelsHidden()
      .fixedSize()
    }
    if let name = model.removed {
      Label("\(name) is in the Trash. Empty it to free the space.", systemImage: "checkmark.circle.fill")
        .font(.caption)
        .foregroundStyle(KitbagUI.success)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
    if let notice = model.notice { Notice(text: notice) }
    let shown = model.shown
    Group {
      if model.loading {
        ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
      } else if shown.isEmpty {
        Text("No matches").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
      } else {
        ScrollView {
          LazyVStack(spacing: 1) { ForEach(shown, id: \.path) { row($0) } }.padding(5)
        }
      }
    }
    .card(padding: 0)
    Text("Pick an app, or drop one here. Apps that come with macOS can't be removed.")
      .font(.caption)
      .foregroundStyle(.secondary)
  }

  private func row(_ app: InstalledApp) -> some View {
    Button { model.open(app) } label: {
      HStack(spacing: 10) {
        Image(nsImage: model.icon(app)).resizable().frame(width: 30, height: 30)
        VStack(alignment: .leading, spacing: 1) {
          HStack(spacing: 5) {
            Text(app.name).font(.callout.weight(.medium)).lineLimit(1)
            if !model.running(app).isEmpty { StatusDot(color: KitbagUI.success, active: true, size: 5).help("Running") }
          }
          if !app.version.isEmpty { Text(app.version).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
        }
        Spacer(minLength: 8)
        Text(model.sizes[app.path].map(UninstallerModel.bytes) ?? "…")
          .font(.callout.monospacedDigit())
          .foregroundStyle(.secondary)
        Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold)).foregroundStyle(.tertiary)
      }
      .padding(.horizontal, 8)
      .frame(height: 42)
      .contentShape(Rectangle())
    }
    .buttonStyle(PressableStyle())
    .hoverHighlight(cornerRadius: KitbagUI.innerRadius)
  }
}

private struct AppDetail: View {
  @ObservedObject var model: UninstallerModel
  let app: InstalledApp

  var body: some View {
    HStack(spacing: 10) {
      Button { model.back() } label: {
        Image(systemName: "chevron.left")
          .font(.system(size: 12, weight: .semibold))
          .frame(width: 26, height: 30)
          .contentShape(Rectangle())
      }
      .buttonStyle(PressableStyle())
      .hoverHighlight()
      .disabled(model.removing)
      .help("All apps")
      .accessibilityLabel("All apps")
      Image(nsImage: model.icon(app)).resizable().frame(width: 44, height: 44)
      VStack(alignment: .leading, spacing: 2) {
        HStack(spacing: 6) {
          Text(app.name).font(.headline).lineLimit(1)
          if !model.running(app).isEmpty { Pill("Running", style: .success) }
        }
        Text([app.version, app.bundleId].filter { !$0.isEmpty }.joined(separator: " · "))
          .font(.caption)
          .foregroundStyle(.secondary)
          .lineLimit(1)
          .truncationMode(.middle)
      }
      Spacer(minLength: 0)
    }
    if let notice = model.notice { Notice(text: notice) }
    if model.needsDiskAccess {
      Button("Open Full Disk Access…") {
        NSWorkspace.shared.open(
          URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!)
      }
      .controlSize(.small)
      .frame(maxWidth: .infinity, alignment: .leading)
    }
    Group {
      if let files = model.files {
        ScrollView {
          LazyVStack(spacing: 1) { ForEach(files, id: \.path) { row($0) } }.padding(5)
        }
      } else {
        ProgressView("Looking for its files…").controlSize(.small).font(.caption)
          .frame(maxWidth: .infinity, maxHeight: .infinity)
      }
    }
    .card(padding: 0)
    HStack(spacing: 10) {
      if let files = model.files {
        Toggle(
          "Select all",
          isOn: Binding(
            get: { model.chosen.count == files.count },
            set: { model.chosen = $0 ? Set(files.map(\.path)) : [] })
        )
        .toggleStyle(.checkbox)
        Spacer()
        Text("\(UninstallerModel.count(model.picked.count)) · \(UninstallerModel.total(model.picked))")
          .foregroundStyle(.secondary)
          .monospacedDigit()
      } else {
        Spacer()
      }
      Button { model.remove() } label: {
        HStack(spacing: 6) {
          if model.removing { ProgressView().controlSize(.mini) }
          Text("Move to Trash…")
        }
      }
      .buttonStyle(.borderedProminent)
      .tint(KitbagUI.danger)
      .disabled(model.picked.isEmpty || model.removing)
    }
    .font(.callout)
  }

  private func row(_ file: AppFile) -> some View {
    let on = Binding(
      get: { model.chosen.contains(file.path) },
      set: { if $0 { model.chosen.insert(file.path) } else { model.chosen.remove(file.path) } })
    return HStack(spacing: 9) {
      Toggle((file.path as NSString).lastPathComponent, isOn: on).toggleStyle(.checkbox).labelsHidden()
      Image(systemName: symbol(file.kind))
        .font(.system(size: 12, weight: .medium))
        .foregroundStyle(.secondary)
        .frame(width: 18)
        .help(label(file.kind))
      VStack(alignment: .leading, spacing: 1) {
        Text((file.path as NSString).lastPathComponent).font(.callout).lineLimit(1).truncationMode(.middle)
        Text(((file.path as NSString).deletingLastPathComponent as NSString).abbreviatingWithTildeInPath)
          .font(.caption)
          .foregroundStyle(.secondary)
          .lineLimit(1)
          .truncationMode(.middle)
      }
      Spacer(minLength: 6)
      if file.needsPassword {
        Image(systemName: "lock.fill")
          .font(.caption2)
          .foregroundStyle(.tertiary)
          .help("Belongs to the system. macOS asks for an administrator's password.")
      }
      Text(file.size.map(UninstallerModel.bytes) ?? "—")
        .font(.caption.monospacedDigit())
        .foregroundStyle(.secondary)
        .help(file.size == nil ? "Private to the app, so its size isn't known." : "")
    }
    .padding(.horizontal, 8)
    .frame(height: 38)
    .contentShape(Rectangle())
    .onTapGesture { on.wrappedValue.toggle() }
    .hoverHighlight(cornerRadius: KitbagUI.innerRadius)
    .contextMenu {
      Button("Show in Finder") {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: file.path)])
      }
    }
  }

  private func symbol(_ kind: AppFileKind) -> String {
    switch kind {
    case .app: "app.fill"
    case .data: "folder.fill"
    case .settings: "gearshape.fill"
    case .cache: "internaldrive.fill"
    case .logs: "doc.text.fill"
    case .startup: "bolt.fill"
    }
  }

  private func label(_ kind: AppFileKind) -> LocalizedStringKey {
    switch kind {
    case .app: "The app"
    case .data: "Its data"
    case .settings: "Settings"
    case .cache: "Temporary files"
    case .logs: "Logs"
    case .startup: "Starts in the background"
    }
  }
}
