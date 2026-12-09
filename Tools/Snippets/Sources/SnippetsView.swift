import ApplicationServices
import KitbagCore
import SwiftUI

/// The snippet being added or changed.
@MainActor
final class SnippetEditor: ObservableObject {
  @Published var editing: Snippet?
  @Published var name = ""
  @Published var keyword = ""
  @Published var text = ""
  @Published var error: String?
  @Published var query = ""

  func open(_ s: Snippet?) {
    let s = s ?? Snippet(name: "", text: "", keyword: "")
    name = s.name
    keyword = s.keyword
    text = s.text
    error = nil
    editing = s
  }

  func save(to store: SnippetStore) {
    guard var s = editing else { return }
    let key = keyword.trimmingCharacters(in: .whitespaces)
    if key.isEmpty {
      error = String(localized: "Type a keyword, such as :name.")
    } else if text.isEmpty {
      error = String(localized: "Type the text it should turn into.")
    } else if store.isTaken(key, except: s.id) {
      error = String(localized: "\(key) is already used by another snippet.")
    } else {
      let title = name.trimmingCharacters(in: .whitespaces)
      s.name = title.isEmpty ? key : title
      s.keyword = key
      s.text = text
      store.upsert(s)
      editing = nil
    }
  }
}

/// The Snippets window: the list, or the one being edited.
struct SnippetsView: View {
  @ObservedObject var store: SnippetStore
  @ObservedObject var watcher: TypingWatcher
  @ObservedObject var editor: SnippetEditor
  let allow: () -> Void

  var body: some View {
    VStack(spacing: 8) {
      if editor.editing != nil { form } else { list }
    }
    .frame(height: 400, alignment: .top)
  }

  private var filtered: [Snippet] {
    let q = editor.query.trimmingCharacters(in: .whitespaces)
    guard !q.isEmpty else { return store.snippets }
    return store.snippets.filter {
      [$0.name, $0.keyword, $0.text].contains { $0.localizedCaseInsensitiveContains(q) }
    }
  }

  // MARK: List

  @ViewBuilder private var list: some View {
    if !watcher.watching && !AXIsProcessTrusted() {
      HStack {
        Text("Expanding needs Accessibility access.").font(.caption)
        Spacer()
        Button("Allow…", action: allow).controlSize(.small)
      }
      .card(padding: 9)
    }
    SearchFieldBar("Search snippets", text: $editor.query, plainPlaceholder: "Search snippets")
    if filtered.isEmpty {
      VStack(spacing: 8) {
        Text(store.snippets.isEmpty ? "No snippets yet" : "No matches")
          .font(.callout.weight(.semibold))
        if store.snippets.isEmpty {
          Text("Type a short keyword anywhere and it expands into your saved text.")
            .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
          Button("Create your first snippet") { editor.open(nil) }
            .buttonStyle(.borderedProminent)
        }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      .card()
    } else {
      ScrollView {
        LazyVStack(spacing: 2) {
          ForEach(filtered) { row($0) }
        }
      }
      .frame(maxHeight: .infinity)
      .card(padding: 5)
    }
    if let message = store.message {
      Text(message).font(.caption).foregroundStyle(.secondary).lineLimit(3)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
    HStack {
      Button { editor.open(nil) } label: { Label("New", systemImage: "plus") }
      Spacer()
      Button("Import…") { store.chooseImport() }
      Button("Export…") { store.chooseExport() }.disabled(store.snippets.isEmpty)
    }
  }

  private func row(_ s: Snippet) -> some View {
    Button { editor.open(s) } label: {
      HStack(spacing: 8) {
        VStack(alignment: .leading, spacing: 1) {
          Text(s.name).font(.callout.weight(.medium)).lineLimit(1)
          Text(s.text.split(whereSeparator: \.isNewline).joined(separator: " "))
            .font(.caption).foregroundStyle(.secondary).lineLimit(1)
        }
        Spacer(minLength: 4)
        Text(s.keyword)
          .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
          .foregroundStyle(.secondary)
          .lineLimit(1)
      }
      .padding(.horizontal, 7)
      .frame(height: 38)
      .contentShape(Rectangle())
    }
    .buttonStyle(PressableStyle())
    .hoverHighlight(cornerRadius: KitbagUI.innerRadius)
  }

  // MARK: Editing

  @ViewBuilder private var form: some View {
    let isNew = !store.snippets.contains { $0.id == editor.editing?.id }
    VStack(alignment: .leading, spacing: 5) {
      Text("Name").font(.caption.weight(.semibold))
      TextField("e.g. Email signature", text: $editor.name)
        .textFieldStyle(.roundedBorder)
        .accessibilityLabel("Name")
      Text("Keyword").font(.caption.weight(.semibold)).padding(.top, 4)
      TextField(":name", text: $editor.keyword)
        .textFieldStyle(.roundedBorder)
        .accessibilityLabel("Keyword")
        .font(.system(size: 13, design: .monospaced))
      Text("Text").font(.caption.weight(.semibold)).padding(.top, 4)
      TextEditor(text: $editor.text)
        .accessibilityLabel("Text")
        .font(.system(size: 13))
        .scrollContentBackground(.hidden)
        .padding(6)
        .background(
          Color.primary.opacity(0.06),
          in: RoundedRectangle(cornerRadius: KitbagUI.innerRadius, style: .continuous))
      Menu("Insert variable") {
        ForEach(
          [
            ("Date", "{date}"), ("Time", "{time}"),
            ("Date and time", "{datetime format=\"dd/MM/yyyy HH:mm\"}"),
            ("Clipboard", "{clipboard}"), ("Cursor position", "{cursor}"),
          ], id: \.1
        ) { item in
          Button(item.0) { editor.text += item.1 }
        }
      }
      .menuStyle(.borderlessButton)
      .fixedSize()
      if let error = editor.error {
        Text(error).font(.caption).foregroundStyle(KitbagUI.danger)
      }
    }
    HStack {
      if !isNew {
        Button("Delete", role: .destructive) { delete() }
      }
      Spacer()
      Button("Cancel") { editor.editing = nil }
        .keyboardShortcut(.cancelAction)
      Button("Save") { editor.save(to: store) }
        .buttonStyle(.borderedProminent)
        .keyboardShortcut(.return, modifiers: .command)
    }
  }

  private func delete() {
    guard let s = editor.editing,
      Shell.confirm(
        String(localized: "Delete \(s.keyword.isEmpty ? s.name : s.keyword)?"),
        String(localized: "This snippet is removed. This can't be undone."),
        action: String(localized: "Delete"))
    else { return }
    store.delete(s.id)
    editor.editing = nil
  }
}

/// The Snippets page in Settings.
struct SnippetsSettingsView: View {
  @ObservedObject var store: SnippetStore

  var body: some View {
    LabeledContent("Snippets") { Text("\(store.snippets.count)") }
    LabeledContent("Your snippets") {
      Button("Open Snippets") {
        NotificationCenter.default.post(name: .kitbagOpenPopup, object: "snippets")
      }
    }
    LabeledContent("JSON file") {
      HStack {
        Button("Import…") { store.chooseImport() }
        Button("Export…") { store.chooseExport() }.disabled(store.snippets.isEmpty)
      }
    }
    if let message = store.message {
      Text(message).font(.caption).foregroundStyle(.secondary)
    }
  }
}
