import AppKit
import KitbagCore
import SwiftUI

/// What is ticked in the "Delete Accounts" window.
@MainActor
final class DeleteSelection: ObservableObject {
  @Published var chosen = Set<UUID>()
  @Published var query = ""
}

/// A window to pick accounts and delete several at once, or all of them.
@MainActor
enum AccountDeleter {
  private static var window: NSWindow?

  static func show(model: AuthenticatorModel) {
    let host = NSHostingController(rootView: DeleteAccountsView(model: model, selection: DeleteSelection()))
    let w =
      window
      ?? {
        let w = NSWindow(
          contentRect: NSRect(x: 0, y: 0, width: 420, height: 560), styleMask: [.titled, .closable],
          backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        w.followActiveSpace()
        w.center()
        window = w
        return w
      }()
    w.title = String(localized: "Delete Accounts")
    w.contentViewController = host
    w.setContentSize(NSSize(width: 420, height: 560))
    NSApp.activate(ignoringOtherApps: true)
    w.makeKeyAndOrderFront(nil)
  }

  static func close() {
    window?.orderOut(nil)
    window?.contentViewController = nil
  }
}

private struct DeleteAccountsView: View {
  @ObservedObject var model: AuthenticatorModel
  @ObservedObject var selection: DeleteSelection

  private var shown: [AuthEntry] {
    let q = selection.query.trimmingCharacters(in: .whitespaces)
    let all = model.entries.sorted {
      $0.primary.localizedCaseInsensitiveCompare($1.primary) == .orderedAscending
    }
    return q.isEmpty
      ? all
      : all.filter { $0.title.localizedCaseInsensitiveContains(q) || $0.issuer.localizedCaseInsensitiveContains(q) }
  }

  var body: some View {
    let list = shown
    VStack(spacing: 0) {
      HStack(spacing: 8) {
        Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
        TextField("Search accounts", text: $selection.query).textFieldStyle(.plain)
        Button("Select All") { selection.chosen.formUnion(list.map(\.id)) }.controlSize(.small)
        Button("Select None") { selection.chosen.subtract(list.map(\.id)) }.controlSize(.small)
      }
      .padding(12)
      Divider()
      if list.isEmpty {
        Text(model.entries.isEmpty ? "No accounts" : "No matches")
          .foregroundStyle(.secondary)
          .frame(maxWidth: .infinity, maxHeight: .infinity)
      } else {
        List(list) { entry in
          Toggle(isOn: binding(entry.id)) {
            VStack(alignment: .leading, spacing: 1) {
              Text(entry.primary).lineLimit(1)
              if let s = entry.secondary {
                Text(s).font(.caption).foregroundStyle(.secondary).lineLimit(1)
              }
            }
          }
          .toggleStyle(.checkbox)
        }
        .listStyle(.plain)
      }
      Divider()
      HStack {
        Button("Delete All…", role: .destructive) {
          if Dialogs.show(
            "Delete all \(model.entries.count) accounts?",
            "This can't be undone. Back up first if you may need them again.", second: "Delete All",
            destructive: true)
          {
            model.removeAll()
            AccountDeleter.close()
          }
        }
        .disabled(model.entries.isEmpty)
        Spacer()
        Button("Cancel") { AccountDeleter.close() }
        Button("Delete Selected (\(selection.chosen.count))", role: .destructive) {
          let n = selection.chosen.count
          if Dialogs.show(
            n == 1 ? "Delete 1 account?" : "Delete \(n) accounts?",
            "You will no longer see codes for \(n == 1 ? "it" : "them") here. Make sure you can still sign in another way, or that you have a backup. This can't be undone.",
            second: "Delete", destructive: true)
          {
            model.delete(ids: selection.chosen)
            AccountDeleter.close()
          }
        }
        .buttonStyle(.borderedProminent)
        .tint(KitbagUI.danger)
        .disabled(selection.chosen.isEmpty)
      }
      .padding(12)
    }
    .frame(minWidth: 420, minHeight: 560)
  }

  private func binding(_ id: UUID) -> Binding<Bool> {
    Binding(
      get: { selection.chosen.contains(id) },
      set: { on in if on { selection.chosen.insert(id) } else { selection.chosen.remove(id) } })
  }
}
