import AppKit
import SwiftUI

/// A short message shown at the bottom of a Kitbag surface (Settings window, menu pop-up, tool
/// pop-ups): a success or a failure. It waits while the pointer is over it and is read aloud.
@MainActor
public final class Toast: ObservableObject {
  public static let shared = Toast()
  @Published public private(set) var message: String?
  @Published public private(set) var isError = false
  private var generation = 0

  public func show(_ text: String, error: Bool = false) {
    message = text
    isError = error
    schedule()
    NSAccessibility.post(
      element: NSApp as Any, notification: .announcementRequested,
      userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.high.rawValue])
  }

  public func hide() {
    generation += 1
    message = nil
  }

  /// While the pointer is over the toast it stays; when it leaves, the countdown starts again.
  public func hold(_ on: Bool) {
    if on { generation += 1 } else if message != nil { schedule() }
  }

  private func schedule() {
    generation += 1
    let mine = generation
    let seconds: UInt64 = isError ? 10 : 4
    Task {
      try? await Task.sleep(nanoseconds: seconds * 1_000_000_000)
      if mine == generation { message = nil }
    }
  }
}

public struct ToastOverlay: View {
  @ObservedObject private var toast = Toast.shared
  public init() {}

  public var body: some View {
    if let m = toast.message {
      HStack(spacing: 9) {
        Image(systemName: toast.isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
          .font(.system(size: 14, weight: .semibold))
          .foregroundStyle(toast.isError ? KitbagUI.danger : KitbagUI.success)
        Text(m)
          .font(.callout.weight(.medium))
          .lineLimit(3)
        Button {
          toast.hide()
        } label: {
          Image(systemName: "xmark")
            .font(.system(size: 10, weight: .bold))
            .frame(width: 20, height: 20)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
        .capsuleHoverHighlight()
        .accessibilityLabel("Dismiss")
      }
      .padding(.leading, 14)
      .padding(.trailing, 10)
      .padding(.vertical, 9)
      .glass(Capsule())
      .shadow(color: .black.opacity(0.16), radius: 12, y: 4)
      .padding(.bottom, 20)
      .padding(.horizontal, 12)
      .onHover { toast.hold($0) }
      .accessibilityElement(children: .combine)
    }
  }
}
