import AppKit
import KitbagCore
import SwiftUI

@MainActor
public final class DevToolsTool: KitbagTool {
  public static let descriptor = ToolDescriptor(
    id: "devtools", name: "Dev Tools", symbol: "chevron.left.forwardslash.chevron.right",
    make: { DevToolsTool() })

  private var model: DevToolsModel?
  private let services = ServicesModel()
  private let versions = VersionsModel()
  private let github = GitHubModel()
  public init() {}

  public func start() throws {
    model = DevToolsModel()
    services.startObserving()
    // So that Search can offer them before the tab has ever been opened.
    Task { [versions, github] in
      await versions.refresh()
      await github.refresh()
    }
  }

  public func stop() {
    services.setPolling(false)
    services.stopObserving()
    github.cancelLogin()
    model?.stop()
    model = nil
  }

  public func menuVisibilityChanged(_ visible: Bool) {
    services.setPolling(visible)
    if visible { Task { await github.refresh() } }
  }

  /// Everything the Dev Tools tab does in one step.
  public var searchItems: [SearchItem] {
    guard let model else { return [] }
    Task { [services] in await services.refresh() }  // for the next time Search opens
    func item(
      _ id: String, _ title: String, _ symbol: String, _ tint: Color, _ keywords: String = "",
      subtitle: String = "", run: @escaping @MainActor () -> Void
    ) -> SearchItem {
      SearchItem(
        id: "dev:\(id)", title: title, subtitle: subtitle, keywords: "dev tools " + keywords, kind: .command,
        symbol: symbol, tint: tint, run: run)
    }
    var items = [
      item("color", String(localized: "Pick Color"), "eyedropper", .pink, "eyedropper picker hex") { model.pickColor() },
      item("measure", String(localized: "Measure Screen"), "ruler", .orange, "ruler pixels size") { model.measure() },
      item("ports", String(localized: "Port Manager"), "network", .teal, "ports kill process localhost") {
        NotificationCenter.default.post(name: .kitbagOpenPopup, object: "portmanager")
      },
    ]
    if services.dockerReady {
      func power(_ id: String, _ title: String, keywords: String, set: @escaping @MainActor (Bool) -> Void) {
        let on = services.isOn(id)
        items.append(
          item(
            "power:\(id)", on ? String(localized: "Stop \(title)") : String(localized: "Start \(title)"),
            "power", on ? .green : .gray, keywords, subtitle: on ? String(localized: "Running") : ""
          ) { set(!on) })
      }
      power("docker", "Docker", keywords: "container engine") { [services] in services.toggleDocker($0) }
      items.append(
        item("docker:open", String(localized: "Open Docker Desktop"), "shippingbox.fill", .blue) {
          [services] in services.openDocker()
        })
      for s in ServicesModel.services.filter(services.serviceReady) {
        power(s.id, s.title, keywords: "database service") { [services] in services.toggle(s, $0) }
        guard services.isOn(s.id) else { continue }
        items.append(
          item(
            "copy:\(s.id)", String(localized: "Copy \(s.title) Connection String"), "doc.on.doc", s.tint, "database url"
          ) { model.copy(s.connection) })
        if let web = s.web.flatMap(URL.init(string:)) {
          items.append(
            item("web:\(s.id)", String(localized: "Open \(s.title) Web UI"), "safari", s.tint, "browser") {
              NSWorkspace.shared.open(web)
            })
        }
      }
    }
    for account in github.accounts where !account.active {
      items.append(
        item(
          "github:\(account.id)", String(localized: "Switch GitHub to @\(account.login)"), "person.crop.circle", .purple,
          "git account gh", subtitle: account.host
        ) { [github] in github.switchAccount(account) })
    }
    for kind in VersionsModel.Kind.allCases {
      let state = versions.state(kind)
      // The default is listed too, or a language with one version would be nowhere to be found.
      for version in state.versions {
        let current = version == state.defaultVersion
        items.append(
          item(
            "\(kind.rawValue):\(version)",
            current ? "\(kind.title) \(version)" : String(localized: "Use \(kind.title) \(version)"), kind.symbol, kind.tint,
            "switch change default version \(kind.manager)",
            subtitle: current ? String(localized: "Current default") : String(localized: "Make it the default")
          ) { [versions] in
            if current {
              NotificationCenter.default.post(name: .kitbagOpenTab, object: "devtools")
            } else {
              versions.setDefault(kind, version)
            }
          })
      }
    }
    return items
  }

  public func makeSettingsView() -> AnyView? {
    AnyView(DevToolsSettingsView(model: services, versions: versions, github: github))
  }

  public func makeMenuView() -> AnyView {
    guard let model else { return AnyView(EmptyView()) }
    return AnyView(DevToolsView(model: model, services: services, versions: versions, github: github))
  }
}
