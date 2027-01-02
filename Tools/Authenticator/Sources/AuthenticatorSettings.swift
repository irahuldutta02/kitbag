import AppKit
import KitbagCore
import SwiftUI

/// The Authenticator page in the Kitbag window: options, import, permissions.
struct AuthenticatorSettingsView: View {
  @ObservedObject var model: AuthenticatorModel

  var body: some View {
    Section {
      ShortcutRecorderRow(
        "Show codes at the cursor", current: model.shortcut,
        defaultShortcut: AuthenticatorModel.defaultShortcut, works: model.shortcutWorks,
        onPause: { model.pauseHotKey($0) }, onSet: { model.setShortcut($0) })
    } header: {
      Text("Shortcut")
    }

    Section("Accounts") {
      HStack {
        if model.locked {
          Text("Locked")
          Spacer()
          Button("Unlock…") { model.unlock(interactive: true) }.controlSize(.small)
        } else {
          Text(model.entries.count == 1 ? "1 account" : "\(model.entries.count) accounts")
          Spacer()
        }
        Button("Add…") { model.addManually() }.controlSize(.small).disabled(model.locked)
        Button("Scan Screen") { model.scanScreen() }.controlSize(.small).disabled(model.locked)
        Button("Use Camera") { model.scanCamera() }.controlSize(.small).disabled(model.locked)
        Button("Delete…") { AccountDeleter.show(model: model) }
          .controlSize(.small)
          .disabled(model.entries.isEmpty)
      }
      Toggle("Clear a copied code from the clipboard after 30 seconds", isOn: $model.clearAfterCopy)
      if let e = model.storageError { Text(e).font(.caption).foregroundStyle(.red) }
    }

    Section {
      ForEach(ImportSource.allCases) { source in
        VStack(alignment: .leading, spacing: 4) {
          HStack {
            Label(source.name, systemImage: source.symbol)
            Spacer()
            if source == .google {
              Menu("Import…") {
                Button("Scan QR Code on Screen") { model.scanScreen(forImport: true) }
                Button("Scan QR Code with Camera") { model.scanCamera(forImport: true) }
                Button("Scan QR Code from Image…") { model.scanImageFile(forImport: true) }
                Button("Paste Link or QR from Clipboard") { model.pasteFromClipboard(forImport: true) }
              }
              .menuStyle(.button).controlSize(.small).fixedSize()
            } else {
              Button("Choose File…") { model.importFrom(source) }.controlSize(.small)
            }
          }
          Text(source.howTo).font(.caption).foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
      }
    } header: {
      Text("Import")
    }
    .disabled(model.locked)

    Section {
      LabeledContent("Screen recording") {
        if CGPreflightScreenCaptureAccess() {
          Label("Allowed", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
        } else {
          Button("Open Settings") { Dialogs.openScreenRecordingSettings() }.controlSize(.small)
        }
      }
      LabeledContent("Camera") {
        if CameraScanner.cameraAllowed {
          Label("Allowed", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
        } else if CameraScanner.cameraDenied {
          Button("Open Settings") { CameraScanner.openCameraSettings() }.controlSize(.small)
        } else {
          Text("Asked when you first use it").foregroundStyle(.secondary)
        }
      }
    } header: {
      Text("Permissions")
    }
    .onAppear { model.unlock(interactive: false) }  // silent; stays locked if macOS would ask for a password

  }
}
