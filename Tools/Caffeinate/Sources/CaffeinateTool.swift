import KitbagCore
import SwiftUI

/// Keeps the Mac awake while switched on. It has no window: the Apps tab row is its whole interface.
@MainActor
public final class CaffeinateTool: KitbagTool {
  public static let descriptor = ToolDescriptor(
    id: "caffeinate", name: "Caffeinate", symbol: "cup.and.saucer.fill", showsMenuTab: false,
    listedInApps: true, appsCategory: "utilities",
    rowDetail: { AnyView(CaffeinateDetail(model: .shared)) },
    rowAccessory: { isOn, set in
      AnyView(CaffeinateMenu(model: .shared, isOn: isOn, set: set))
    },
    make: { CaffeinateTool() })

  public init() {}

  public func start() throws {
    if try CaffeinateModel.shared.resume() { return }
    // No session to pick up (it ran out while Kitbag was closed), so switch off again. Deferred:
    // when you switch it on yourself, `switchedOnByUser` starts a session right after this.
    Task { @MainActor in
      if !CaffeinateModel.shared.running {
        NotificationCenter.default.post(name: .kitbagStopTool, object: "caffeinate")
      }
    }
  }

  public func switchedOnByUser() { try? CaffeinateModel.shared.begin() }

  public var activity: ToolActivity {
    let model = CaffeinateModel.shared
    let left = model.endDate.map { String(localized: "\(CaffeinateModel.remaining($0.timeIntervalSinceNow)) left") }
    return ToolActivity(isRunning: model.running, detail: left)
  }

  public func stop() { CaffeinateModel.shared.end() }

  public func makeMenuView() -> AnyView { AnyView(EmptyView()) }
}

/// The row's second line while a session runs: how long the Mac stays awake.
private struct CaffeinateDetail: View {
  @ObservedObject var model: CaffeinateModel

  var body: some View {
    if !model.running {
      EmptyView()
    } else if let end = model.endDate {
      TimelineView(.periodic(from: .now, by: 1)) { context in
        Text("Awake · \(CaffeinateModel.remaining(end.timeIntervalSince(context.date))) left")
      }
    } else {
      Text("Awake until you turn it off")
    }
  }
}

/// The row's duration menu. Picking a duration also switches Caffeinate on.
private struct CaffeinateMenu: View {
  @ObservedObject var model: CaffeinateModel
  let isOn: Bool
  let set: @MainActor (Bool) -> Void

  var body: some View {
    Menu {
      Section("Keep awake for") {
        ForEach(CaffeinateModel.durations, id: \.self) { minutes in
          Toggle(
            CaffeinateModel.label(minutes),
            isOn: Binding(
              get: { model.minutes == minutes },
              set: { _ in
                model.setMinutes(minutes)
                if !isOn { set(true) }
              }))
        }
      }
      Divider()
      Toggle(
        "Keep display on",
        isOn: Binding(get: { model.keepDisplayOn }, set: { model.setKeepDisplayOn($0) }))
    } label: {
      Image(systemName: "timer")
        .font(.system(size: 12, weight: .medium))
    }
    .menuStyle(.borderlessButton)
    .menuIndicator(.hidden)
    .fixedSize()
    .help("How long to stay awake")
    .accessibilityLabel("How long to stay awake")
  }
}
