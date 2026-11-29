import AppKit
import KitbagCore
import SwiftUI

/// The tab in the menu pop-up (if shown).
struct DictationView: View {
  @ObservedObject var model: DictationModel
  @StateObject private var copied = UIBox(false)

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack(spacing: 10) {
        StatusDot(
          color: model.phase == .listening
            ? KitbagUI.danger : (model.phase == .processing ? KitbagUI.warning : KitbagUI.success),
          active: model.phase != .idle,
          size: 7
        )
        VStack(alignment: .leading, spacing: 1) {
          Text(statusTitle).font(.callout.weight(.semibold))
          Text(statusText).font(.caption).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.8)
        }
        Spacer()
        Button(model.phase == .listening ? "Stop" : "Start") { model.toggle() }
          .disabled(model.phase == .processing)
          .buttonStyle(.borderedProminent)
          .tint(model.phase == .listening ? KitbagUI.danger : Color.accentColor)
          .controlSize(.small)
      }

      HStack(spacing: 6) {
        Text("Shortcut").font(.caption).foregroundStyle(.secondary)
        KeycapBadge(model.settings.shortcut.display)
        Spacer()
        Button("Dashboard") { DictationDashboard.show() }
          .controlSize(.mini)
          .buttonStyle(.bordered)
      }

      TodaySummary()

      Divider().opacity(0.45)
      HistoryList()
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .card(padding: 11)
  }

  /// The last 50 dictations, each with a copy button.
  private struct HistoryList: View {
    @ObservedObject var stats = DictationStats.shared
    @StateObject private var copied = UIBox<UUID?>(nil)

    var body: some View {
      let items = stats.history
      VStack(alignment: .leading, spacing: 6) {
        SectionEyebrow("Recent dictations")
        if items.isEmpty {
          VStack(spacing: 6) {
            Image(systemName: "text.bubble")
              .font(.system(size: 22, weight: .light))
              .foregroundStyle(.tertiary)
            Text("Nothing yet. Your last 50 dictations show up here.")
              .font(.caption)
              .foregroundStyle(.secondary)
              .multilineTextAlignment(.center)
          }
          .frame(maxWidth: .infinity)
          .frame(height: 180)
        } else {
          ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
              ForEach(Array(items.enumerated()), id: \.element.id) { i, item in
                if i > 0 { Divider().opacity(0.4) }
                row(item)
              }
            }
          }
          .frame(height: 180)
        }
      }
    }

    private func row(_ item: DictationSession) -> some View {
      HStack(alignment: .top, spacing: 8) {
        VStack(alignment: .leading, spacing: 2) {
          Text(item.text ?? "")
            .font(.callout)
            .lineLimit(3)
            .frame(maxWidth: .infinity, alignment: .leading)
          Text(item.date, format: .dateTime.month(.abbreviated).day().hour().minute())
            .font(.caption2)
            .foregroundStyle(.tertiary)
        }
        Button {
          NSPasteboard.general.clearContents()
          NSPasteboard.general.setString(item.text ?? "", forType: .string)
          withAnimation { copied.value = item.id }
          Task {
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            withAnimation { if copied.value == item.id { copied.value = nil } }
          }
        } label: {
          Image(systemName: copied.value == item.id ? "checkmark" : "doc.on.doc")
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(copied.value == item.id ? KitbagUI.success : .secondary)
            .frame(width: 22, height: 22)
        }
        .buttonStyle(.plain)
        .help("Copy")
      }
      .padding(.vertical, 6)
    }
  }

  private struct TodaySummary: View {
    @ObservedObject var stats = DictationStats.shared
    var body: some View {
      let t = DictationSummary(stats.sessions(since: Calendar.current.startOfDay(for: Date())))
      Text(
        "Today: \(DashboardView.duration(t.speakSeconds)) · \(t.words) words · \(DashboardView.money(t.cost))"
      )
      .font(.caption)
      .foregroundStyle(.secondary)
    }
  }

  private var statusTitle: LocalizedStringKey {
    switch model.phase {
    case .idle: return "Ready to dictate"
    case .listening: return "Listening…"
    case .processing: return "Polishing…"
    }
  }

  private var statusText: LocalizedStringKey {
    switch model.phase {
    case .idle:
      return model.settings.shortcut.isFn
        ? "Hold Globe key anywhere to speak" : "Press shortcut anywhere to speak"
    case .listening: return "Press Esc to cancel"
    case .processing: return "Transcribing & cleaning up"
    }
  }
}

/// Which "setup" groups the person opened.
@MainActor private final class SetupDisclosure: ObservableObject {
  @Published var whisper = false
  @Published var local = false
  @Published var prompt = false
  @Published var test = false
  @Published var initialized = false
}

/// Today's totals in one line.
private struct TodayLine: View {
  @ObservedObject var stats = DictationStats.shared
  var body: some View {
    let t = DictationSummary(stats.sessions(since: Calendar.current.startOfDay(for: Date())))
    if t.sessions == 0 {
      Text("Nothing dictated today").foregroundStyle(.secondary)
    } else {
      Text(
        "Today: \(DashboardView.duration(t.speakSeconds)) · \(t.words) words · \(DashboardView.money(t.cost))"
      )
    }
  }
}

/// Language and model download for Apple's newer speech model.
private struct AppleModelRows: View {
  @ObservedObject var assets: AppleSpeechAssets
  @ObservedObject var settings: DictationSettings

  var body: some View {
    Picker("Language", selection: $settings.language) {
      Text("System language").tag("")
      ForEach(choices, id: \.id) { Text($0.name).tag($0.id) }
    }
    .task(id: settings.language) { await assets.refresh(language: settings.language) }
    LabeledContent("Model") {
      switch assets.state {
      case .checking:
        ProgressView().controlSize(.small)
      case .unsupported:
        Text("Not available for this language")
      case .missing:
        Button(assets.error == nil ? "Download" : "Try Again") { assets.download() }.controlSize(.small)
      case .downloading:
        HStack(spacing: 6) {
          ProgressView(value: assets.progress).frame(width: 90)
          Text("\(Int(assets.progress * 100))%").monospacedDigit()
          Button("Cancel") { assets.cancel() }.controlSize(.small)
        }
      case .ready:
        Label("Ready · runs on this Mac", systemImage: "checkmark.circle.fill")
          .foregroundStyle(KitbagUI.success)
      }
    }
    if let error = assets.error {
      Label(error, systemImage: "exclamationmark.triangle.fill")
        .font(.callout).foregroundStyle(KitbagUI.danger)
    }
    Label(
      "Apple's newer speech model, managed by macOS. Each language downloads once.",
      systemImage: "info.circle"
    )
    .font(.callout).foregroundStyle(.secondary)
  }

  /// The model's languages, plus the one picked under another engine so the picker can still show it.
  private var choices: [DictationSettings.ModelChoice] {
    var ids = assets.languages
    let picked = settings.language
    if !picked.isEmpty && !ids.contains(picked) { ids.append(picked) }
    return ids.map { .init(id: $0, name: DictationSettings.languageName($0)) }.sorted { $0.name < $1.name }
  }
}

/// A key drawn like a keycap.
private struct Keycap: View {
  let text: String
  var highlighted = false
  var body: some View {
    Text(text)
      .font(.system(size: 15, weight: .semibold, design: .rounded))
      .foregroundStyle(highlighted ? Color.accentColor : .primary)
      .padding(.horizontal, 13)
      .padding(.vertical, 6)
      .background(
        .quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 8, style: .continuous)
      )
      .overlay(
        RoundedRectangle(cornerRadius: 8, style: .continuous)
          .strokeBorder(
            highlighted ? Color.accentColor.opacity(0.6) : Color.primary.opacity(0.14),
            lineWidth: highlighted ? 1 : 0.75
          )
      )
  }
}

/// Options on the Dictation page of the Kitbag window. Each group is its own section.
struct DictationSettingsView: View {
  @ObservedObject var model: DictationModel
  @ObservedObject var settings: DictationSettings
  @ObservedObject var local: LocalSetup
  @ObservedObject var claude: ClaudeSetup
  @StateObject private var picker = ShortcutPicker()
  @StateObject private var ui = SetupDisclosure()
  @StateObject private var testBox = UIBox("")

  var body: some View {
    if let e = local.error {
      Section {
        HStack(spacing: 8) {
          Label(e, systemImage: "exclamationmark.triangle.fill")
            .foregroundStyle(KitbagUI.danger)
            .font(.callout)
          Spacer()
          Button("Dismiss") { local.error = nil }.controlSize(.small)
        }
      }
    }
    shortcutSection
    speechSection
    cleanupSection
    promptSection
    testSection
    permissionsSection
    statisticsSection
  }

  // MARK: Shortcut

  @ViewBuilder private var shortcutSection: some View {
    Section {
      HStack(spacing: 10) {
        Keycap(
          text: picker.recording ? "Press new keys…" : settings.shortcut.display,
          highlighted: picker.recording)
        Spacer()
        if !settings.shortcut.isFn && !picker.recording {
          Button("Use Globe key") { settings.shortcut = .fn }.controlSize(.small)
        }
        Button(picker.recording ? "Cancel" : "Change") {
          picker.recording ? stopRecording() : startRecording()
        }
        .controlSize(.small)
      }
      if settings.shortcut.isFn {
        hint("Hold to talk, release to paste", "hand.tap.fill")
        hint("Double-tap to start hands-free, double-tap again to stop", "repeat")
        HStack {
          hint("Set “Press 🌐 key to” to Do Nothing", "info.circle")
          Spacer()
          Button("Open Keyboard Settings…") { model.openKeyboardSettings() }.controlSize(.small)
        }
      } else {
        hint("Press to start, press again to finish", "hand.tap.fill")
      }
      hint("Esc cancels while listening", "escape")
    } header: {
      Text("Shortcut")
    }
    .onDisappear { if picker.recording { stopRecording() } }
  }

  private func hint(_ text: LocalizedStringKey, _ symbol: String) -> some View {
    Label(text, systemImage: symbol).font(.callout).foregroundStyle(.secondary)
  }

  // MARK: Speech to text

  private var whisperReady: Bool { local.whisperBinary != nil && local.whisperModelReady }

  @ViewBuilder private var speechSection: some View {
    Section {
      Picker("Speech to text", selection: $settings.speechTab) {
        Text("Apple").tag("apple")
        Text("Whisper").tag("whisper")
      }
      .pickerStyle(.segmented)
      .labelsHidden()
      .onAppear {
        local.refresh()
        if !claude.checked { claude.refresh() }
        if !ui.initialized {
          ui.whisper = !whisperReady
          ui.local = !localReady
          ui.initialized = true
        }
      }

      if settings.engine == "whisper" {
        status(ready: whisperReady, ok: "Ready · runs on this Mac", todo: "Finish setup below")
        Picker("Language", selection: $settings.whisperLanguage) {
          ForEach(LocalSetup.whisperLanguages) { Text($0.name).tag($0.id) }
        }
        if settings.whisperLanguage == "auto" {
          LabeledContent("Languages I speak") {
            Menu {
              ForEach(LocalSetup.whisperLanguages.filter { $0.id != "auto" }) { l in
                Toggle(
                  l.name,
                  isOn: Binding(
                    get: { settings.allowedLanguages.contains(l.id) },
                    set: { settings.setAllowed(l.id, $0) }))
              }
            } label: {
              Text(allowedSummary)
                .lineLimit(1)
                .truncationMode(.tail)
            }
            .frame(maxWidth: 220, alignment: .trailing)
          }
          hint(
            "Auto-detect finds the language of each recording. Pick languages you speak to narrow it down, or leave it on any language.",
            "info.circle")
        }
        DisclosureGroup("Whisper setup", isExpanded: $ui.whisper) { whisperRows }
      } else {
        appleSpeechRows
      }
    } header: {
      Text("Speech to text")
    }
  }

  /// The Apple tab: pick the recognizer (macOS 26 and later has two), then its own options.
  @ViewBuilder private var appleSpeechRows: some View {
    if AppleSpeechAssets.isSupported {
      Picker("Recognition", selection: $settings.engine) {
        Text("Classic").tag("apple")
        Text("New on-device model").tag("analyzer")
      }
    }
    if settings.engine == "analyzer" {
      AppleModelRows(assets: model.speechAssets, settings: settings)
    } else {
      Picker("Language", selection: $settings.language) {
        Text("System language").tag("")
        ForEach(DictationSettings.languages) { Text($0.name).tag($0.id) }
      }
      hint("Built into macOS. No download needed, though it supports fewer languages.", "info.circle")
    }
  }

  private var allowedSummary: String {
    let names = settings.allowedLanguages.compactMap { code in
      LocalSetup.whisperLanguages.first { $0.id == code }?.name
    }
    return names.isEmpty ? String(localized: "Any language") : names.joined(separator: ", ")
  }

  private func status(ready: Bool, ok: LocalizedStringKey, todo: LocalizedStringKey) -> some View {
    HStack(spacing: 8) {
      Image(systemName: ready ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
        .foregroundStyle(ready ? KitbagUI.success : KitbagUI.warning)
      Text(ready ? ok : todo).font(.callout.weight(.medium))
      Spacer()
    }
  }

  @ViewBuilder private var whisperRows: some View {
    LabeledContent("Engine") {
      if let busy = local.whisperBusy, local.whisperProgress == nil {
        HStack(spacing: 6) {
          ProgressView().controlSize(.small)
          Text(busy)
        }
      } else if local.whisperBinary != nil {
        HStack(spacing: 10) {
          installed
          Button("Uninstall", role: .destructive) { local.uninstallWhisper() }.controlSize(.small)
        }
      } else {
        Button("Install") { local.installWhisper() }.controlSize(.small)
      }
    }
    Picker("Model", selection: $settings.whisperModel) {
      ForEach(LocalSetup.whisperModels) { Text($0.name).tag($0.id) }
    }
    .onChange(of: settings.whisperModel) { _, _ in local.refresh() }
    LabeledContent("Model file") {
      if local.whisperModelReady {
        HStack(spacing: 10) {
          Label("Downloaded", systemImage: "checkmark.circle.fill").foregroundStyle(
            KitbagUI.success)
          Button("Delete", role: .destructive) { local.deleteWhisperModel() }.controlSize(.small)
        }
      } else if let p = local.whisperProgress {
        HStack(spacing: 6) {
          ProgressView(value: p).frame(width: 90)
          Text("\(Int(p * 100))%").monospacedDigit()
        }
      } else {
        Button("Download") { local.downloadWhisperModel() }.controlSize(.small)
      }
    }
  }

  // MARK: Cleanup

  private var localReady: Bool { local.ollamaPath != nil && local.localReady }

  @ViewBuilder private var cleanupSection: some View {
    Section {
      Picker("Cleanup", selection: $settings.provider) {
        Text("Claude Code").tag("claude")
        Text("Local Models").tag("local")
        if AppleModel.status != .unsupported { Text("Apple AI").tag("apple") }
        Text("Off").tag("off")
      }
      .pickerStyle(.segmented)
      .labelsHidden()

      switch settings.provider {
      case "claude":
        claudeStatus
        Picker("Model", selection: $settings.model) {
          ForEach(DictationSettings.models) { Text($0.name).tag($0.id) }
        }
        Picker("Effort", selection: $settings.effort) {
          ForEach(DictationSettings.efforts) { Text($0.name).tag($0.id) }
        }
        claudeActions
      case "local":
        status(ready: localReady, ok: "Ready · runs on this Mac", todo: "Finish setup below")
        DisclosureGroup("Local model setup", isExpanded: $ui.local) { localRows }
      case "apple":
        appleRows
      default:
        hint("Your words are pasted exactly as recognized.", "info.circle")
      }
    } header: {
      Text("Clean-up")
    } footer: {
      if settings.provider != "off" {
        Text(
          "Removes filler words and fixes punctuation while keeping the language and terms you spoke."
        )
      }
    }
  }

  @ViewBuilder private var appleRows: some View {
    switch AppleModel.status {
    case .ready: status(ready: true, ok: "Ready · runs on this Mac", todo: "")
    case .notEnabled: status(ready: false, ok: "", todo: "Turn on Apple Intelligence in System Settings")
    case .downloading: status(ready: false, ok: "", todo: "macOS is still downloading the model")
    case .unsupported: status(ready: false, ok: "", todo: "Not available on this Mac")
    }
    hint(
      "A small model: fast and private, but it tidies less than the others. If its answer strays from your words, they are pasted as spoken.",
      "info.circle")
  }

  // MARK: Claude Code status and actions

  private var claudeStatus: some View {
    HStack(spacing: 8) {
      Image(systemName: claude.ready ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
        .foregroundStyle(claude.ready ? KitbagUI.success : KitbagUI.warning)
      VStack(alignment: .leading, spacing: 1) {
        Group {
          if !claude.checked {
            Text("Checking Claude Code…")
          } else if !claude.installed {
            Text("Claude Code isn't installed")
          } else {
            Text(claude.auth?.summary ?? String(localized: "Couldn't check sign-in"))
          }
        }
        .font(.callout.weight(.medium))
        if let v = claude.version {
          Text("claude \(v)").font(.caption).foregroundStyle(.secondary)
        }
      }
      Spacer()
    }
  }

  @ViewBuilder private var claudeActions: some View {
    LabeledContent("Claude Code") {
      HStack(spacing: 8) {
        if let busy = claude.busy {
          ProgressView().controlSize(.small)
          Text(busy).font(.caption).foregroundStyle(.secondary)
        } else if !claude.installed {
          Button("Install") { claude.install() }.controlSize(.small).disabled(!claude.checked)
        } else {
          if !claude.ready { Button("Sign in") { claude.signIn() }.controlSize(.small) }
          Button("Update") { claude.update() }.controlSize(.small)
          Button("Refresh") { claude.refresh() }.controlSize(.small)
        }
      }
    }
    if let e = claude.error {
      HStack {
        Text(e).font(.caption).foregroundStyle(KitbagUI.danger)
        Spacer()
        Button("Dismiss") { claude.error = nil }.controlSize(.mini)
      }
    }
  }

  // MARK: Editable clean-up prompt

  @ViewBuilder private var promptSection: some View {
    // Apple's model uses its own short instructions, so there is nothing to edit for it.
    if settings.provider != "off" && settings.provider != "apple" {
      Section {
        DisclosureGroup(isExpanded: $ui.prompt) {
          TextEditor(text: $settings.cleanupPrompt)
            .font(.system(size: 12, design: .monospaced))
            .scrollContentBackground(.hidden)
            .padding(6)
            .frame(height: 160)
            .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
              RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.75)
            )
          HStack {
            Text("Sent to the model with every dictation. Keep the <transcript> convention.")
              .font(.caption).foregroundStyle(.secondary)
            Spacer()
            Button("Reset to Default") { settings.resetPrompt() }
              .controlSize(.small)
              .disabled(!settings.isCustomPrompt)
          }
        } label: {
          HStack(spacing: 8) {
            Text("Edit prompt")
            if settings.isCustomPrompt {
              Text("Customized")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(Color.accentColor)
                .padding(.horizontal, 6.5).padding(.vertical, 2)
                .background(Color.accentColor.opacity(0.14), in: Capsule())
            }
          }
        }
      } header: {
        Text("Clean-up Prompt")
      }
    }
  }

  // MARK: Test box

  @ViewBuilder private var testSection: some View {
    Section {
      DisclosureGroup("Test dictation", isExpanded: $ui.test) {
        TextEditor(text: $testBox.value)
          .font(.system(size: 13))
          .scrollContentBackground(.hidden)
          .padding(6)
          .frame(height: 110)
          .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
          .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
              .strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.75)
          )
        HStack {
          Text(testHint).font(.caption).foregroundStyle(.secondary)
          Spacer()
          Button("Clear") { testBox.value = "" }
            .controlSize(.small)
            .disabled(testBox.value.isEmpty)
          Button(model.phase == .listening ? "Stop" : "Start") {
            let box = testBox
            model.toggleTest { result in
              let sep = box.value.isEmpty || box.value.hasSuffix("\n") ? "" : " "
              box.value += sep + result
            }
          }
          .disabled(model.phase == .processing)
          .buttonStyle(.borderedProminent)
          .tint(model.phase == .listening ? KitbagUI.danger : Color.accentColor)
          .controlSize(.small)
        }
      }
    } header: {
      Text("Test")
    }
  }

  private var testHint: LocalizedStringKey {
    switch model.phase {
    case .idle: return "Press Start, speak, then press Stop. Uses your current settings."
    case .listening: return "Listening… press Stop when you're done."
    case .processing: return "Transcribing & cleaning up…"
    }
  }

  @ViewBuilder private var localRows: some View {
    LabeledContent("Ollama") {
      if let busy = local.ollamaBusy, busy == "Removing…" || busy == "Installing…" {
        HStack(spacing: 6) {
          ProgressView().controlSize(.small)
          Text(busy)
        }
      } else if local.ollamaPath != nil {
        HStack(spacing: 10) {
          installed
          Button("Uninstall", role: .destructive) { local.uninstallOllama() }.controlSize(.small)
        }
      } else {
        Button("Install") { local.installOllama() }.controlSize(.small)
      }
    }
    Picker("Model", selection: $settings.localModel) {
      ForEach(localChoices) { Text($0.name).tag($0.id) }
    }
    .onChange(of: settings.localModel) { _, _ in local.refresh() }
    LabeledContent("Other Ollama model") {
      TextField("Model", text: $settings.localModel)
        .labelsHidden()
        .textFieldStyle(.roundedBorder)
        .frame(width: 160)
        .multilineTextAlignment(.trailing)
    }
    LabeledContent("Model file") {
      if local.ollamaBusy != nil && local.localReady {
        HStack(spacing: 6) {
          ProgressView().controlSize(.small)
          Text(local.ollamaBusy ?? "")
        }
      } else if local.localReady {
        HStack(spacing: 10) {
          Label("Downloaded", systemImage: "checkmark.circle.fill").foregroundStyle(
            KitbagUI.success)
          Button("Delete", role: .destructive) { local.deleteLocalModel() }.controlSize(.small)
        }
      } else if local.ollamaPath == nil {
        Text("Install Ollama first").foregroundStyle(.secondary)
      } else if let busy = local.ollamaBusy {
        HStack(spacing: 6) {
          ProgressView().controlSize(.small)
          Text(busy).font(.caption).foregroundStyle(.secondary).lineLimit(1)
        }
      } else {
        Button("Download") { local.downloadLocalModel() }.controlSize(.small)
      }
    }
  }

  private var localChoices: [LocalSetup.Option] {
    let known = LocalSetup.localModels
    if known.contains(where: { $0.id == settings.localModel }) { return known }
    return known + [LocalSetup.Option(id: settings.localModel, name: settings.localModel)]
  }

  private var installed: some View {
    Label("Installed", systemImage: "checkmark.circle.fill").foregroundStyle(KitbagUI.success)
  }

  // MARK: Permissions and statistics

  @ViewBuilder private var permissionsSection: some View {
    Section {
      LabeledContent {
        if model.accessibilityGranted {
          Label("Allowed", systemImage: "checkmark.circle.fill").foregroundStyle(KitbagUI.success)
        } else {
          Button("Allow…") { model.allowAutoPaste() }.controlSize(.small)
        }
      } label: {
        VStack(alignment: .leading, spacing: 2) {
          Text("Accessibility")
          Text("Lets Kitbag paste your text and listen for the Globe key")
            .font(.caption)
            .foregroundStyle(.secondary)
        }
      }
    } header: {
      Text("Permissions")
    }
  }

  @ViewBuilder private var statisticsSection: some View {
    Section {
      HStack {
        TodayLine().font(.callout)
        Spacer()
        Button("Open Dashboard") { DictationDashboard.show() }.controlSize(.small)
      }
    } header: {
      Text("Statistics")
    }
  }

  // MARK: Choosing a shortcut

  private func startRecording() {
    picker.recording = true
    model.pauseHotKey(true)
    picker.monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { e in
      if e.keyCode == 53 {  // esc
        stopRecording()
        return nil
      }
      let mods = Shortcut.carbonModifiers(e.modifierFlags)
      guard mods != 0 else {
        NSSound.beep()
        return nil
      }  // needs at least one modifier key
      settings.shortcut = Shortcut(
        keyCode: UInt32(e.keyCode), modifiers: mods, label: Shortcut.label(for: e))
      stopRecording()
      return nil
    }
  }

  private func stopRecording() {
    if let m = picker.monitor { NSEvent.removeMonitor(m) }
    picker.monitor = nil
    picker.recording = false
    model.pauseHotKey(false)
  }
}

@MainActor private final class ShortcutPicker: ObservableObject {
  @Published var recording = false
  var monitor: Any?
}
