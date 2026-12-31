import AppKit
import KitbagCore
import SwiftUI

@MainActor final class SettingsNav: ObservableObject {
  @Published var page = "fileshelf"
}

/// The Settings tab of a Kitbag window: a floating glass sidebar of grouped tools plus Settings, and one page per
/// tool with a header, its on/off switch and its options. The terminal is a drawer (⌘J).
struct SettingsView: View {
  @ObservedObject var manager: ToolManager
  @ObservedObject var nav: SettingsNav
  @ObservedObject private var terminal = TerminalModel.shared
  @ObservedObject private var layout = LauncherLayout.shared
  @StateObject private var drawer = UIBox<CGFloat>(256)

  /// Tools that can be shown: standalone ones, plus integrations that are installed or installable.
  private var tools: [ToolDescriptor] {
    manager.descriptors.filter {
      $0.showsTab && ($0.requiresApp == nil || manager.isAvailable($0) || $0.brewCask != nil)
    }
  }

  /// Kitbag's small apps all live under the one Apps row; their pages open from the Apps page.
  private static let appsIDs = ["launcher"]
  private static var appPageIDs: Set<String> { LauncherLayout.appIDs }
  private static let includedInDevTools = ["portmanager"]

  private var appsTools: [ToolDescriptor] {
    Self.appsIDs.compactMap { id in tools.first { $0.id == id } }
  }

  /// Every tool except the Apps row and the apps inside it, in one flat list.
  private var toolRows: [ToolDescriptor] {
    tools.filter {
      !Self.appsIDs.contains($0.id) && !Self.appPageIDs.contains($0.id)
        && !Self.includedInDevTools.contains($0.id)
    }
  }

  var body: some View {
    HStack(spacing: 0) {
      sidebar.frame(width: 242).padding(10)
      detail
    }
    .background { WindowBackdrop() }
    .background {  // ⌘J shows or hides the terminal
      Button("") { terminal.isOpen.toggle() }
        .keyboardShortcut("j", modifiers: .command)
        .opacity(0)
    }
    .frame(minWidth: 820, minHeight: 560)
  }

  /// Matches the window's own corner radius, so the sidebar and floating button follow its outline.
  static let cornerRadius: CGFloat = 18

  // MARK: Terminal row, in the sidebar (⌘J)

  private var terminalRow: some View {
    Button {
      terminal.isOpen.toggle()
    } label: {
      HStack(spacing: 10) {
        Look.tile(Image(systemName: "terminal").font(.system(size: 11.5, weight: .semibold)), .black, size: 24)
        Text("Terminal").font(.callout.weight(terminal.isOpen ? .semibold : .regular)).lineLimit(1)
        Spacer(minLength: 4)
        if terminal.running { StatusDot(color: KitbagUI.warning, active: true, size: 6) }
        KeycapBadge("⌘J")
      }
      .padding(.horizontal, 8)
      .padding(.vertical, 6)
      .foregroundStyle(Color.primary)
      .background(
        terminal.isOpen ? Color.accentColor.opacity(0.18) : .clear,
        in: RoundedRectangle(cornerRadius: 10, style: .continuous)
      )
      .hoverHighlight(cornerRadius: 10, tint: Color.primary)
      .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
    .buttonStyle(.plain)
    .help("Show or hide the terminal (⌘J)")
    .accessibilityLabel(terminal.running ? "Terminal, command running" : "Terminal")
    .accessibilityAddTraits(terminal.isOpen ? .isSelected : [])
  }

  // MARK: Floating glass sidebar, like System Settings on macOS 26

  private var sidebar: some View {
    VStack(alignment: .leading, spacing: 2) {
      ScrollView {
        VStack(alignment: .leading, spacing: 2) {
          sectionHeader("Tools")
          ForEach(toolRows) { d in
            toolRow(d)
          }
          // The small apps sit below the tools, as one row; their pages open from it.
          if !appsTools.isEmpty { sectionHeader("Apps").padding(.top, 8) }
          ForEach(appsTools) { d in
            toolRow(d, alsoSelectedOn: Self.appPageIDs)
          }
        }
      }
      .scrollIndicators(.hidden)

      Divider().opacity(0.45).padding(.vertical, 6)

      row(id: "general", title: Text("General"), tint: .gray, enabledDot: nil) {
        Image(systemName: "gearshape.fill")
          .font(.system(size: 12.5, weight: .medium))
      }
      row(id: "welcome", title: Text("Welcome & Permissions"), tint: .blue, enabledDot: nil) {
        Image(systemName: "hand.raised.fill")
          .font(.system(size: 11.5, weight: .semibold))
      }
      row(id: "diagnostics", title: Text("Diagnostics"), tint: .orange, enabledDot: nil) {
        Image(systemName: "waveform.path.ecg")
          .font(.system(size: 11.5, weight: .semibold))
      }
      terminalRow
    }
    .padding(10)
    .frame(maxHeight: .infinity, alignment: .top)
    .glass(RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous))
  }

  private func sectionHeader(_ title: LocalizedStringKey) -> some View {
    SectionEyebrow(title)
      .padding(.horizontal, 10)
      .padding(.top, 4)
      .padding(.bottom, 2)
      .accessibilityAddTraits(.isHeader)
  }

  private func toolRow(_ d: ToolDescriptor, alsoSelectedOn: Set<String> = []) -> some View {
    let active = manager.isAvailable(d) && manager.isEnabled(d.id)
    return row(
      id: d.id, title: Text(d.name), tint: Look.tint(d.id), enabledDot: active,
      alsoSelectedOn: alsoSelectedOn
    ) {
      ToolIcon(d).scaleEffect(0.86)
    }
  }

  private func row<I: View>(
    id: String,
    title: Text,
    tint: Color,
    enabledDot: Bool?,
    alsoSelectedOn: Set<String> = [],
    @ViewBuilder icon: () -> I
  ) -> some View {
    let selected = nav.page == id || alsoSelectedOn.contains(nav.page)
    return Button {
      nav.page = id
    } label: {
      HStack(spacing: 10) {
        Look.tile(icon(), tint, size: 24)
        title
          .font(.callout.weight(selected ? .semibold : .regular))
          .lineLimit(1)
        Spacer(minLength: 4)
        if let on = enabledDot {
          Circle()
            .fill(
              selected
                ? (on ? Color.white : Color.white.opacity(0.35))
                : (on ? KitbagUI.success : Color.secondary.opacity(0.28))
            )
            .frame(width: 6, height: 6)
            .padding(.trailing, 3)
        }
      }
      .padding(.horizontal, 8)
      .padding(.vertical, 6)
      .foregroundStyle(selected ? Color.white : Color.primary)
      .background(
        selected ? Color.accentColor : .clear,
        in: RoundedRectangle(cornerRadius: 10, style: .continuous)
      )
      .hoverHighlight(cornerRadius: 10, tint: selected ? nil : Color.primary)
      .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
    .buttonStyle(.plain)
    .accessibilityAddTraits(selected ? .isSelected : [])
    .accessibilityValue(enabledDot.map { $0 ? Text("On") : Text("Off") } ?? Text(""))
  }

  // MARK: Detail

  /// Above each app's page: back to the list, then the app's name, which opens a menu of the others.
  private var appsBar: some View {
    let current = layout.all.first { $0.id == nav.page }
    return HStack(spacing: 6) {
      Button { nav.page = "launcher" } label: {
        HStack(spacing: 5) {
          Image(systemName: "chevron.left").font(.system(size: 11, weight: .semibold))
          Text("Apps").font(.callout.weight(.medium))
        }
        .padding(.horizontal, 11)
        .frame(height: 28)
        .contentShape(Capsule())
        .capsuleHoverHighlight()
        .background(Color.primary.opacity(0.08), in: Capsule())
      }
      .buttonStyle(.plain)
      .help("Back to all apps")

      Menu {
        ForEach(layout.all.filter(\.hasSettings)) { app in
          Button { nav.page = app.id } label: { Label { Text(app.name) } icon: { Image(systemName: app.symbol) } }
        }
      } label: {
        HStack(spacing: 5) {
          Text(current?.name ?? "").font(.callout.weight(.medium))
          Image(systemName: "chevron.up.chevron.down").font(.system(size: 9, weight: .semibold)).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 11)
        .frame(height: 28)
        .contentShape(Capsule())
        .capsuleHoverHighlight()
        .background(Color.primary.opacity(0.08), in: Capsule())
      }
      .menuStyle(.button)
      .buttonStyle(.plain)
      .menuIndicator(.hidden)
      .fixedSize()
      .help("Switch to another app's settings")
      Spacer()
    }
    .padding(.horizontal, 20)
    .padding(.top, 10)
    .padding(.bottom, 4)
  }

  private var detail: some View {
    VStack(spacing: 0) {
      if Self.appPageIDs.contains(nav.page) { appsBar }
      Form {
        if nav.page == "general" {
          AppearanceSection()
          MenuShortcutSection()
          LoginItemSection()
          BackupSettingsSections()
          UpdatesSection()
        } else if nav.page == "welcome" {
          WelcomePage(nav: nav)
        } else if nav.page == "diagnostics" {
          DiagnosticsPage()
        } else if Self.appPageIDs.contains(nav.page),
          let d = manager.descriptors.first(where: { $0.id == nav.page })
        {
          ToolPage(descriptor: d, manager: manager).id(d.id)
        } else if let d = tools.first(where: { $0.id == nav.page }) {
          ToolPage(descriptor: d, manager: manager).id(d.id)
          // Add-ons without a tab of their own (Blip) live on the File Shelf page.
          if d.id == "fileshelf" {
            ForEach(manager.descriptors.filter { !$0.showsTab }) {
              ToolPage(descriptor: $0, manager: manager, addOn: true)
            }
          }
          if d.id == "devtools" {
            ForEach(manager.descriptors.filter { Self.includedInDevTools.contains($0.id) }) {
              ToolPage(descriptor: $0, manager: manager, addOn: true, addOnTitle: "Included tools")
            }
          }
          // Every small app is listed here, with its Settings button.
          if d.id == "launcher" {
            AppsArranger(layout: layout, nav: nav, manager: manager)
          }
        }
      }
      .formStyle(.grouped)
      .scrollContentBackground(.hidden)
      .overlay(alignment: .bottom) { ToastOverlay() }

      if terminal.isOpen {
        Divider()
          .overlay(  // drag the edge to resize the drawer
            Color.clear.frame(height: 8).contentShape(Rectangle())
              .onHover { $0 ? NSCursor.resizeUpDown.push() : NSCursor.pop() }
              .gesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .global).onChanged { g in
                  drawer.value = min(520, max(140, drawer.value - g.translation.height))
                }
              )
          )
          .help("Drag to resize")
        TerminalView(model: terminal)
          .padding(.horizontal, 16)
          .padding(.top, 12)
          .padding(.bottom, 16)
          .frame(height: drawer.value)
      }
    }
  }
}

/// Shared look: colored icon tiles, per-tool colors and descriptions.
enum Look {
  static func tint(_ id: String) -> Color {
    [
      "fileshelf": .blue, "systemmonitor": .green, "speedtest": .orange, "devtools": .purple,
      "audio": .pink, "blip": .indigo, "apps": .teal, "launcher": .blue, "dictation": .red,
      "clipboard": Color(red: 0.0, green: 0.55, blue: 0.76),
      "authenticator": Color(red: 0.0, green: 0.60, blue: 0.50), "calculator": .brown, "portmanager": .teal,
      "mirror": Color(red: 0.80, green: 0.56, blue: 0.0), "videoplayer": Color(red: 0.96, green: 0.35, blue: 0.24),
      "scriptrunner": .indigo, "caffeinate": .orange, "typingpractice": .green, "keyboardcleaner": .gray,
      "snippets": .teal,
    ][id] ?? .gray
  }

  static let blurb: [String: LocalizedStringKey] = [
    "fileshelf":
      "A temporary shelf for files while you move, convert, or compress them between apps.",
    "systemmonitor":
      "Live CPU, memory, storage, network throughput, and battery health at a glance.",
    "speedtest": "Measure download, upload, and latency against Cloudflare's servers in one tap.",
    "devtools":
      "Pick screen colors, measure pixels, and manage GitHub accounts, Docker, databases, Node, and Python.",
    "audio": "Switch audio output and input devices instantly, or combine multiple outputs.",
    "authenticator":
      "Two-factor codes in your menu bar with QR scanning and encrypted storage.",
    "clipboard": "Searchable clipboard history. ⌥⌘V pastes from anywhere.",
    "launcher":
      "All your small apps in one place.",
    "apps":
      "Quick on/off switches for Google Drive, Proton Drive, Wispr Flow, OpenWhispr, and FineTune.",
    "mirror": "See yourself in a small window, or in a tab of a Kitbag window.",
    "portmanager": "See what is listening on your ports, group them, and stop a port or a whole group.",
    "calculator":
      "A quick calculator.",
    "caffeinate": "Keep your Mac awake for a while, or until you turn it off.",
    "typingpractice": "Timed typing tests with your speed, accuracy, and best score.",
    "keyboardcleaner": "Lock the keyboard while you wipe it.",
    "snippets": "Type :name in any app and get your text.",
    "scriptrunner":
      "Edit and run your own Python and JavaScript files in a real terminal.",
    "dictation":
      "Speak and have your words cleaned up and pasted where you type, or ask for a draft, rewrite or reply.",
    "videoplayer":
      "Play local MKV, MP4, and HEVC videos in your chosen browser with audio tracks, subtitles, and hardware upscaling.",
  ]

  /// What a tool needs from macOS, shown under its description so nobody is surprised by a prompt.
  static let needs: [String: LocalizedStringKey] = [
    "clipboard": "Accessibility, to paste into the app in front.",
    "authenticator": "Camera or Screen Recording, only when you scan a QR code.",
    "dictation": "Microphone, Speech Recognition and Accessibility (Input Monitoring for the Globe key).",
    "snippets": "Accessibility, to see what you type and expand it.",
    "keyboardcleaner": "Accessibility, to lock the keys.",
    "mirror": "Camera.",
    "apps": "Accessibility, only to keep a companion app's window hidden.",
    "videoplayer": "Nothing from macOS. Needs FFmpeg (installed from here).",
  ]

  /// Tools whose settings view builds its own sections instead of one options section.
  static let ownSections: Set<String> = ["dictation", "authenticator", "apps", "videoplayer"]

  static let optionsTitle: [String: LocalizedStringKey] = [
    "fileshelf": "Behavior", "systemmonitor": "Monitoring", "devtools": "Runtimes & Services",
    "apps": "Quick Toggle", "dictation": "Dictation", "clipboard": "History",
    "scriptrunner": "Scripts", "snippets": "Snippets",
  ]

  static func tile<V: View>(_ icon: V, _ color: Color, size: CGFloat) -> some View {
    icon.foregroundStyle(.white)
      .frame(width: size, height: size)
      .background(
        color.gradient,
        in: RoundedRectangle(cornerRadius: size * 0.26, style: .continuous)
      )
  }
}

private struct ToolPage: View {
  let descriptor: ToolDescriptor
  @ObservedObject var manager: ToolManager
  var addOn = false
  var addOnTitle: LocalizedStringKey = "Integrations"
  @StateObject private var job = Installer()
  @StateObject private var idle = IdleTool()
  @ObservedObject private var layout = LauncherLayout.shared

  private var available: Bool { manager.isAvailable(descriptor) }
  /// One of the small apps: its switch means "show it in the Apps tab" (see `appSwitch` for the exception). Hiding it also stops its
  /// service; switching it back on only shows it again. The service is started from the Apps tab.
  private var isSmallApp: Bool { LauncherLayout.appIDs.contains(descriptor.id) }

  var body: some View {
    if addOn { addOnSection } else { header }
    if !addOn, available, enabled.wrappedValue,
      let tool = settingsTool, let settings = tool.makeSettingsView()
    {
      if Look.ownSections.contains(descriptor.id) {
        settings  // lays out its own sections
      } else {
        Section {
          settings
        } header: {
          Text(Look.optionsTitle[descriptor.id] ?? "Options")
        }
      }
    }
  }

  /// The running tool, or for a small app that is off, one that only serves its settings.
  private var settingsTool: (any KitbagTool)? {
    if let tool = manager.active[descriptor.id] {
      idle.drop()  // it read the settings before this one could change them
      return tool
    }
    return isSmallApp ? idle.tool(for: descriptor) : nil
  }

  // MARK: Page header: big icon, name, description, on/off

  private var header: some View {
    Section {
      HStack(spacing: 14) {
        Look.tile(bigIcon, Look.tint(descriptor.id), size: 50)
        VStack(alignment: .leading, spacing: 3) {
          Text(descriptor.name).font(.title3.weight(.semibold))
          if let b = Look.blurb[descriptor.id] {
            Text(b)
              .font(.callout)
              .foregroundStyle(.secondary)
              .fixedSize(horizontal: false, vertical: true)
          }
          if let n = Look.needs[descriptor.id] {
            Label { Text(n) } icon: { Image(systemName: "lock.shield") }
              .font(.caption)
              .foregroundStyle(.secondary)
              .fixedSize(horizontal: false, vertical: true)
          }
        }
        Spacer(minLength: 12)
        if available {
          Toggle("Enabled", isOn: enabled).labelsHidden().toggleStyle(.switch)
        } else {
          installControl
        }
      }
      .padding(.vertical, 4)
      if let err = manager.errors[descriptor.id] {
        Label(err, systemImage: "exclamationmark.triangle.fill")
          .font(.caption)
          .foregroundStyle(KitbagUI.danger)
      }
    }
  }

  @ViewBuilder private var bigIcon: some View {
    if descriptor.customIcon != nil {
      ToolIcon(descriptor).scaleEffect(1.55)
    } else {
      Image(systemName: descriptor.symbol).font(.system(size: 23, weight: .medium))
    }
  }

  private var enabled: Binding<Bool> {
    if isSmallApp { return manager.appSwitch(descriptor.id, layout) }
    return Binding(
      get: { manager.isEnabled(descriptor.id) },
      set: { manager.setEnabled(descriptor.id, $0) })
  }

  // MARK: Add-on (Blip): its own section on another tool's page

  private var addOnSection: some View {
    Section {
      HStack(spacing: 12) {
        Look.tile(ToolIcon(descriptor), Look.tint(descriptor.id), size: 28)
        VStack(alignment: .leading, spacing: 1) {
          Text(descriptor.name).font(.callout.weight(.medium))
          Group {
            if !available {
              Text("Not installed")
            } else if descriptor.id == "blip" {
              Text("Adds “Send with Blip” to the shelf")
            } else {
              Text(Look.blurb[descriptor.id] ?? "")
            }
          }
          .font(.caption).foregroundStyle(.secondary)
        }
        Spacer()
        if available {
          Toggle("Enabled", isOn: enabled)
            .labelsHidden()
            .toggleStyle(.switch)
            .disabled(job.installing)
        } else {
          installControl
        }
      }
      if available, manager.isEnabled(descriptor.id), let tool = manager.active[descriptor.id],
        let settings = tool.makeSettingsView()
      {
        settings
      }
      if available, descriptor.brewCask != nil {
        HStack {
          Text("Installed with Homebrew").foregroundStyle(.secondary)
          Spacer()
          if job.installing {
            ProgressView().controlSize(.small)
          } else {
            Button("Uninstall", role: .destructive) { uninstall() }.controlSize(.small)
          }
        }
      }
      if let e = job.error { Text(e).font(.caption).foregroundStyle(KitbagUI.danger) }
    } header: {
      Text(addOnTitle)
    }
  }

  @ViewBuilder private var installControl: some View {
    if job.installing {
      HStack(spacing: 6) {
        ProgressView().controlSize(.small)
        Text("Working with Homebrew… this can take a few minutes. Watch it in the Terminal (⌘J).")
          .font(.caption)
          .foregroundStyle(.secondary)
          .frame(maxWidth: 210, alignment: .trailing)
          .multilineTextAlignment(.trailing)
      }
    } else {
      Button("Install") { install() }.controlSize(.small).buttonStyle(.borderedProminent)
    }
  }

  // MARK: Actions

  private func uninstall() {
    guard let cask = descriptor.brewCask,
      Shell.confirm(
        String(localized: "Uninstall this app?"),
        String(localized: "The app is quit and removed."), action: String(localized: "Uninstall"))
    else { return }
    job.installing = true
    job.error = nil
    Task {
      if let id = descriptor.requiresApp {
        NSRunningApplication.runningApplications(withBundleIdentifier: id).forEach {
          $0.terminate()
        }
        try? await Task.sleep(nanoseconds: 1_500_000_000)
      }
      job.error = await Shell.brewUninstallCask(cask)
      job.installing = false
      manager.refreshAvailability()
      try? await Task.sleep(nanoseconds: 1_500_000_000)
      manager.refreshAvailability()
    }
  }

  private func install() {
    guard let cask = descriptor.brewCask else { return }
    job.installing = true
    job.error = nil
    Task {
      job.error = await Shell.brewInstallCask(cask)
      job.installing = false
      manager.refreshAvailability()
      try? await Task.sleep(nanoseconds: 1_500_000_000)  // LaunchServices can lag a moment
      manager.refreshAvailability()
    }
  }
}

@MainActor private final class IdleTool: ObservableObject {
  private var made: (any KitbagTool)?

  func tool(for descriptor: ToolDescriptor) -> any KitbagTool {
    if let made { return made }
    let tool = descriptor.make()
    tool.startForSettings()
    made = tool
    return tool
  }

  func drop() {
    guard let tool = made else { return }
    made = nil
    Task { @MainActor in tool.stop() }
  }

  deinit {
    let tool = made
    Task { @MainActor in tool?.stop() }
  }
}

@MainActor private final class Installer: ObservableObject {
  @Published var installing = false
  @Published var error: String?
}

/// Frosted backdrop behind the window's content; the slider fades its tint so the desktop shows through.
private struct WindowBackdrop: View {
  var body: some View {
    ZStack {
      BehindWindowBlur()
      GlassTint()
    }
    .ignoresSafeArea()
  }
}

private struct BehindWindowBlur: NSViewRepresentable {
  func makeNSView(context: Context) -> NSVisualEffectView {
    let v = NSVisualEffectView()
    v.blendingMode = .behindWindow
    v.material = .underWindowBackground
    v.state = .active
    return v
  }
  func updateNSView(_ v: NSVisualEffectView, context: Context) {}
}

/// Light, dark or follow the system, for every Kitbag window and the menu.
@MainActor
final class AppearancePreference: ObservableObject {
  static let shared = AppearancePreference()
  private static let key = "kitbag.appearance"

  @Published var choice: String {
    didSet {
      UserDefaults.standard.set(choice, forKey: Self.key)
      apply()
    }
  }

  private init() { choice = UserDefaults.standard.string(forKey: Self.key) ?? "system" }

  func apply() {
    switch choice {
    case "light": NSApp.appearance = NSAppearance(named: .aqua)
    case "dark": NSApp.appearance = NSAppearance(named: .darkAqua)
    default: NSApp.appearance = nil
    }
  }
}

private struct AppearanceSection: View {
  @ObservedObject private var glass = GlassStyle.shared
  @ObservedObject private var appearance = AppearancePreference.shared

  var body: some View {
    Section {
      Picker("Appearance", selection: $appearance.choice) {
        Text("Match System").tag("system")
        Text("Light").tag("light")
        Text("Dark").tag("dark")
      }
      .pickerStyle(.segmented)
      LabeledContent("Surface translucency") {
        HStack(spacing: 10) {
          Slider(value: $glass.transparency, in: 0...1).frame(width: 220)
          Text("\(Int((glass.transparency * 100).rounded()))%")
            .font(.callout.monospacedDigit())
            .foregroundStyle(.secondary)
            .frame(width: 40, alignment: .trailing)
          Button("Reset") { glass.transparency = GlassStyle.defaultTransparency }
            .controlSize(.small)
            .disabled(abs(glass.transparency - GlassStyle.defaultTransparency) < 0.005)
        }
      }
    } header: {
      Text("Appearance")
    }
  }
}
