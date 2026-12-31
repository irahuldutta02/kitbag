import KitbagCore
import SwiftUI

struct KeyboardCleanerView: View {
  @ObservedObject var lock: KeyboardLock
  @ObservedObject private var permissions = PermissionCenter.shared

  private var allowed: Bool { permissions.state(.accessibility) == .granted }

  var body: some View {
    VStack(spacing: 12) {
      Image(systemName: lock.locked ? "lock.fill" : "keyboard")
        .font(.system(size: 30, weight: .medium))
        .foregroundStyle(lock.locked ? Color.white : Color.accentColor)
        .frame(width: 72, height: 72)
        .background(
          lock.locked ? Color.accentColor : Color.accentColor.opacity(0.14), in: Circle())

      VStack(spacing: 3) {
        Text(lock.locked ? "Keyboard locked" : "Clean your keyboard")
          .font(.title3.weight(.semibold))
        Group {
          if lock.locked {
            Text("Wipe away. Unlocks by itself in \(Self.clock(lock.remaining)), or click Unlock.")
              .monospacedDigit()
          } else {
            Text("Your mouse and trackpad keep working.")
          }
        }
        .font(.callout)
        .foregroundStyle(.secondary)
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
      }
      .frame(height: 62, alignment: .top)

      Picker("Unlock after", selection: $lock.seconds) {
        ForEach(KeyboardLock.durations, id: \.self) { s in
          Text(s < 60 ? "\(s) sec" : "\(s / 60) min").tag(s)
        }
      }
      .pickerStyle(.segmented)
      .labelsHidden()
      .disabled(lock.locked)
      .help("Unlock automatically after this long")

      Button {
        if lock.locked {
          lock.unlock()
        } else if allowed {
          lock.lock()
        } else {
          Task { await permissions.request(.accessibility) }
        }
      } label: {
        Text(lock.locked ? "Unlock Keyboard" : allowed ? "Lock Keyboard" : "Allow Accessibility…")
          .frame(maxWidth: .infinity)
      }
      .buttonStyle(.borderedProminent)
      .controlSize(.large)

      Text(lock.problem ?? note)
        .font(.caption)
        .foregroundStyle(lock.problem == nil ? Color.secondary : KitbagUI.danger)
        .multilineTextAlignment(.center)
        .frame(height: 30, alignment: .top)
    }
    .frame(maxWidth: .infinity)
    .onAppear { permissions.startWatching() }
    .onDisappear {  // closing the window must never leave the keyboard locked
      permissions.stopWatching()
      lock.unlock()
    }
  }

  private var note: String {
    lock.powerButtonWorks
      ? String(localized: "macOS didn't let the power button be turned off, so avoid pressing it.")
      : String(localized: "Locks the power button too. Holding it down still forces a shutdown.")
  }

  private static func clock(_ seconds: Int) -> String {
    String(format: "%d:%02d", seconds / 60, seconds % 60)
  }
}
