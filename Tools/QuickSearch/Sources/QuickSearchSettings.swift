import KitbagCore
import SwiftUI

struct QuickSearchSettings: View {
  @ObservedObject var model: QuickSearchModel

  var body: some View {
    Section("Shortcut") {
      ShortcutRecorderRow(
        "Open Search", current: model.shortcut, defaultShortcut: QuickSearchModel.defaultShortcut,
        works: model.shortcutWorks || model.spotlightHasShortcut,
        onPause: { model.pauseShortcut($0) }, onSet: { model.setShortcut($0) })
      if model.spotlightHasShortcut {
        LabeledContent {
          Button("Open Keyboard Settings") {
            if let url = URL(string: "x-apple.systempreferences:com.apple.Keyboard-Settings.extension") {
              NSWorkspace.shared.open(url)
            }
          }
          .controlSize(.small)
        } label: {
          warning("macOS uses ⌘Space for Spotlight. Turn that off in Keyboard Shortcuts ▸ Spotlight.")
        }
      }
      Button("Try It") { model.showPanel() }
    }

    Section {
      Toggle("Find files by name", isOn: $model.searchesFiles)
      if model.searchesFiles {
        ForEach(model.folders, id: \.self) { folder in
          HStack {
            Text((folder as NSString).abbreviatingWithTildeInPath).lineLimit(1).truncationMode(.middle)
            Spacer()
            remove { model.setFolders(model.folders.filter { $0 != folder }) }
          }
        }
        Button("Add Folder…") { model.addFolder() }
      }
    } header: {
      Text("Files")
    } footer: {
      if let n = model.fileCount { Text("\(n) files and folders. Only names are read, and they stay on this Mac.") }
    }

    Section {
      ForEach(model.links.indices, id: \.self) { i in
        HStack {
          TextField("Name", text: link(i, \.name), prompt: Text("Name")).frame(width: 110)
          TextField("Keyword", text: link(i, \.keyword), prompt: Text("Keyword")).frame(width: 70)
          TextField("Address", text: link(i, \.url), prompt: Text("https://…{query}"))
          remove { model.setLinks(model.links.enumerated().filter { $0.offset != i }.map(\.element)) }
        }
        .labelsHidden()
      }
      Button("Add Quick Link") { model.setLinks(model.links + [QuickLink(name: "", keyword: "", url: "")]) }
    } header: {
      Text("Quick links")
    } footer: {
      Text("Type a keyword, a space and what to look for: “g weather”. {query} marks where it goes. The first link is used for web searches.")
    }
  }

  private func link(_ i: Int, _ field: WritableKeyPath<QuickLink, String>) -> Binding<String> {
    Binding(
      get: { model.links.indices.contains(i) ? model.links[i][keyPath: field] : "" },
      set: {
        guard model.links.indices.contains(i) else { return }
        var all = model.links
        all[i][keyPath: field] = $0
        model.setLinks(all)
      })
  }

  private func remove(_ action: @escaping () -> Void) -> some View {
    Button(action: action) { Image(systemName: "minus.circle") }
      .buttonStyle(.plain)
      .foregroundStyle(.secondary)
      .accessibilityLabel("Remove")
  }

  private func warning(_ text: LocalizedStringKey) -> some View {
    Label(text, systemImage: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(KitbagUI.warning)
  }
}
