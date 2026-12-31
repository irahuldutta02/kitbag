import AppKit
import KitbagCore
import SwiftUI

/// The parts of the settings page, one shown at a time.
private enum SettingsTab: String, CaseIterable {
  case start, voice, cleanup, write, history

  var title: LocalizedStringKey {
    switch self {
    case .start: return "Start"
    case .voice: return "Voice"
    case .cleanup: return "Clean-up"
    case .write: return "Help Me Write"
    case .history: return "History"
    }
  }
}

/// What the page itself remembers while it is open.
@MainActor private final class PageState: ObservableObject {
  @Published var tab = SettingsTab.start
  @Published var trial = ""
  @Published var globeKeyIsFree = true
  @Published var advancedCleanup = false
  @Published var recording = false
  @Published var recordingLock = false
  @Published var editingShortcut: UUID?
  var keyMonitor: Any?
}

/// The Dictation page of the Kitbag window: what needs doing first, then one topic per tab.
struct DictationSettingsView: View {
  @ObservedObject var model: DictationModel
  @ObservedObject var settings: DictationSettings
  @ObservedObject var local: LocalSetup
  @ObservedObject var claude: ClaudeSetup
  @ObservedObject var tiny: TinyASRSetup
  @ObservedObject var assets: AppleSpeechAssets
  @StateObject private var page = PageState()
  @ObservedObject private var permissions = PermissionCenter.shared

  init(model: DictationModel) {
    self.model = model
    settings = model.settings
    local = model.local
    claude = model.claude
    tiny = model.tiny
    assets = model.speechAssets
  }

  /// Opens the page on a given tab, by name.
  init(model: DictationModel, tab: String) {
    self.init(model: model)
    let state = PageState()
    state.tab = SettingsTab(rawValue: tab) ?? .start
    _page = StateObject(wrappedValue: state)
  }

  var body: some View {
    Section {
      Picker("Section", selection: $page.tab) {
        ForEach(SettingsTab.allCases, id: \.self) { Text($0.title).tag($0) }
      }
      .pickerStyle(.segmented)
      .labelsHidden()
      .controlSize(.large)
      .frame(maxWidth: .infinity)
      .onAppear {
        permissions.startWatching()
        refresh()
      }
      .onDisappear {
        permissions.stopWatching()
        if page.recording || page.recordingLock { stopRecording() }
      }
      // Coming back from System Settings, where most of the setup happens.
      .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in refresh() }
      .onChange(of: permissions.state(.accessibility)) { _, _ in model.refreshStatus() }
      .onChange(of: page.tab) { _, _ in if page.recording || page.recordingLock { stopRecording() } }
      .task(id: "\(ObjectIdentifier(model))\(settings.language)") { await assets.refresh(language: settings.language) }
    }
    if let error = local.error {
      Section { errorRow(error) { local.error = nil } }
    }
    switch page.tab {
    case .start:
      statusSection
      shortcutSections
      trialSection
    case .voice: voiceSections
    case .cleanup: cleanupSections
    case .write: writeSections
    case .history: historySections
    }
  }

  private func refresh() {
    model.refreshStatus()
    page.globeKeyIsFree = DictationReadiness.globeKeyIsFree()
  }

  // MARK: Start: what is missing

  private var readiness: DictationReadiness {
    var r = DictationReadiness()
    r.microphone = permissions.state(.microphone) == .granted
    r.speechRecognition = permissions.state(.speechRecognition) == .granted
    r.accessibility = permissions.state(.accessibility) == .granted
    r.engine = settings.engine
    r.voiceReady = voiceReady
    r.cleanupReady = settings.provider == "off" || settings.provider == "apple" && AppleModel.status == .ready
      || writerReady(settings.provider)
    r.helpMeWriteOn = settings.speakKeys != .off || settings.typeKeys != .off
    r.helpMeWriteReady = writerReady(settings.writeProvider)
    r.helpMeWriteSharesCleanup = settings.writeProvider == settings.provider
    r.usesGlobeKey = settings.shortcut.isFn || settings.lockShortcut == nil
    r.globeKeyIsFree = page.globeKeyIsFree
    return r
  }

  private var whisperReady: Bool { local.whisperBinary != nil && local.whisperModelReady }
  private var localReady: Bool { local.ollamaPath != nil && local.localReady }

  private var voiceReady: Bool {
    switch settings.engine {
    case "whisper": return whisperReady
    case "tinyasr": return TinyASRSetup.isReady(all: settings.tinyLanguages)
    case "analyzer": return assets.state == .ready || assets.state == .checking
    default: return true
    }
  }

  /// Claude takes a moment to answer; until then nothing is reported as missing.
  private func writerReady(_ provider: String) -> Bool {
    switch provider {
    case "claude": return claude.ready || !claude.checked
    case "local": return localReady
    default: return false
    }
  }

  @ViewBuilder private var statusSection: some View {
    let issues = readiness.issues
    let blocked = issues.contains { !$0.isOptional }
    Section {
      HStack(spacing: 12) {
        Image(systemName: blocked ? "wrench.and.screwdriver.fill" : model.started ? "checkmark.circle.fill" : "power.circle.fill")
          .font(.system(size: 26))
          .foregroundStyle(blocked ? KitbagUI.warning : model.started ? KitbagUI.success : .secondary)
          .frame(width: 32)
        VStack(alignment: .leading, spacing: 2) {
          Text(blocked ? "Almost there" : model.started ? "Ready to dictate" : "Dictation didn't start")
            .font(.headline)
          Text(blocked ? "Finish these steps first." : model.started ? howTo : "Turn it off and on again with the switch above.")
            .font(.callout).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
      }
      .padding(.vertical, 3)
      .accessibilityElement(children: .combine)
      ForEach(issues) { issueRow($0) }
    }
  }

  private var howTo: LocalizedStringKey {
    settings.shortcut.isFn
      ? "Hold 🌐 fn and speak."
      : "Press \(settings.shortcut.display) and speak."
  }

  private func issueRow(_ issue: DictationReadiness.Issue) -> some View {
    let text: (title: LocalizedStringKey, button: LocalizedStringKey)
    switch issue {
    case .microphone: text = ("Allow the microphone", "Allow…")
    case .speechRecognition: text = ("Allow speech recognition", "Allow…")
    case .accessibility: text = ("Allow Accessibility", "Allow…")
    case .voice: text = ("Finish the voice download", "Set Up")
    case .cleanup: text = ("Set up clean-up", "Set Up")
    case .helpMeWrite: text = ("Set up Help Me Write", "Set Up")
    case .globeKey: text = ("Set “Press 🌐 key to” to Do Nothing", "Open…")
    }
    return HStack(spacing: 12) {
      Image(systemName: issue.isOptional ? "circle.dashed" : "exclamationmark.circle.fill")
        .foregroundStyle(issue.isOptional ? Color.secondary : KitbagUI.warning)
        .frame(width: 32)
      Text(text.title)
      Spacer()
      if issue.isOptional { Pill("Optional") }
      Button(text.button) { fix(issue) }
        .controlSize(.small)
    }
  }

  private func fix(_ issue: DictationReadiness.Issue) {
    switch issue {
    case .microphone: Task { await permissions.request(.microphone) }
    case .speechRecognition: Task { await permissions.request(.speechRecognition) }
    case .accessibility: model.allowAutoPaste()
    case .voice: page.tab = .voice
    case .cleanup: page.tab = .cleanup
    case .helpMeWrite: page.tab = .write
    case .globeKey: model.openKeyboardSettings()
    }
  }

  // MARK: Start: try it

  @ViewBuilder private var trialSection: some View {
    Section {
      ZStack(alignment: .topLeading) {
        editor($page.trial, size: 13, height: 56)
        if page.trial.isEmpty {
          Text(trialHint)
            .font(.system(size: 13)).foregroundStyle(.tertiary)
            .padding(.horizontal, 11).padding(.vertical, 6)
            .allowsHitTesting(false)
        }
      }
      HStack {
        Button {
          let page = page
          model.toggleTest { result in
            page.trial += (page.trial.isEmpty || page.trial.hasSuffix("\n") ? "" : " ") + result
          }
        } label: {
          Label(
            model.phase == .listening ? "Stop" : "Speak",
            systemImage: model.phase == .listening ? "stop.fill" : "mic.fill")
        }
        .buttonStyle(.borderedProminent)
        .tint(model.phase == .listening ? KitbagUI.danger : .accentColor)
        .disabled(model.phase == .processing)
        if model.phase == .processing { ProgressView().controlSize(.small) }
        Spacer()
        if !page.trial.isEmpty { Button("Clear") { page.trial = "" }.controlSize(.small) }
      }
    }
  }

  private var trialHint: LocalizedStringKey {
    switch model.phase {
    case .idle: return "Click Speak to try it."
    case .listening: return "Listening…"
    case .processing: return "Writing…"
    }
  }

  // MARK: Start: shortcuts

  @ViewBuilder private var shortcutSections: some View {
    Section {
      shortcutRow(
        settings.shortcut.isFn ? "Hold to talk" : "Press to talk", keys: settings.shortcut.display,
        recording: page.recording, reset: settings.shortcut.isFn ? nil : { settings.shortcut = .fn }
      ) { startRecording() }
      shortcutRow(
        "Hands-free", keys: settings.lockShortcut?.display ?? String(localized: "🌐 fn twice"),
        recording: page.recordingLock, reset: settings.lockShortcut == nil ? nil : { settings.lockShortcut = nil }
      ) { startRecording(lock: true) }
    } header: {
      Text("Dictation")
    }
    Section {
      holdPicker("Hold to ask by voice", $settings.speakKeys, other: settings.typeKeys)
      holdPicker("Hold to ask by typing", $settings.typeKeys, other: settings.speakKeys)
    } header: {
      Text("Help Me Write")
    }
  }

  private func shortcutRow(
    _ title: LocalizedStringKey, keys: String, recording: Bool, reset: (() -> Void)?, change: @escaping () -> Void
  ) -> some View {
    HStack(spacing: 10) {
      Text(title)
      Spacer()
      keycap(recording ? String(localized: "⌘, ⌥ or ⌃ and a key…") : keys, highlighted: recording)
      if recording {
        Button("Cancel") { stopRecording() }.controlSize(.small)
      } else {
        if let reset { Button("Reset", action: reset).controlSize(.small) }
        Button("Change", action: change).controlSize(.small)
      }
    }
  }

  /// A choice of keys that leaves out the ones the other action uses.
  private func holdPicker(_ title: LocalizedStringKey, _ keys: Binding<HoldKeys>, other: HoldKeys) -> some View {
    Picker(title, selection: keys) {
      ForEach(HoldKeys.allCases.filter { $0 == .off || $0 != other }) { Text($0.display).tag($0) }
    }
  }

  private func startRecording(lock: Bool = false) {
    if page.recording || page.recordingLock { stopRecording() }
    if lock { page.recordingLock = true } else { page.recording = true }
    model.pauseHotKey(true)
    page.keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { e in
      if e.keyCode == 53 {  // esc
        stopRecording()
        return nil
      }
      let mods = Shortcut.carbonModifiers(e.modifierFlags)
      guard KeyShortcut.isUsableGlobally(mods) else {
        NSSound.beep()
        return nil
      }  // needs at least one modifier key
      let chosen = Shortcut(keyCode: UInt32(e.keyCode), modifiers: mods, label: Shortcut.label(for: e))
      if lock { settings.lockShortcut = chosen } else { settings.shortcut = chosen }
      stopRecording()
      return nil
    }
  }

  private func stopRecording() {
    if let m = page.keyMonitor { NSEvent.removeMonitor(m) }
    page.keyMonitor = nil
    page.recording = false
    page.recordingLock = false
    model.pauseHotKey(false)
  }

  // MARK: Voice

  @ViewBuilder private var voiceSections: some View {
    Section {
      choice("Apple", "Built in", "apple.logo", settings.speechTab == "apple") {
        settings.speechTab = "apple"
      }
      choice("Whisper", "Detects your language", "waveform", settings.speechTab == "whisper") {
        settings.speechTab = "whisper"
      }
      if TinyASR.isBuiltIn {
        choice("TinyASR", "Fast and small, detects your language", "hare", settings.speechTab == "tinyasr") {
          settings.speechTab = "tinyasr"
        }
      }
    }
    Section {
      switch settings.engine {
      case "whisper": whisperRows
      case "tinyasr": tinyRows
      default: appleRows
      }
    }
  }

  @ViewBuilder private var appleRows: some View {
    if settings.engine == "analyzer" {
      Picker("Language", selection: $settings.language) {
        Text("My Mac's language").tag("")
        ForEach(analyzerLanguages) { Text($0.name).tag($0.id) }
      }
    } else {
      Picker("Language", selection: $settings.language) {
        Text("My Mac's language").tag("")
        ForEach(DictationSettings.languages) { Text($0.name).tag($0.id) }
      }
    }
    if AppleSpeechAssets.isSupported {
      Picker("Version", selection: $settings.engine) {
        Text("Classic").tag("apple")
        Text("New, on this Mac").tag("analyzer")
      }
    }
    if settings.engine == "analyzer" {
      LabeledContent("Download") {
        switch assets.state {
        case .checking: ProgressView().controlSize(.small)
        case .unsupported: Text("Not available for this language")
        case .missing: Button(assets.error == nil ? "Download" : "Try Again") { assets.download() }.controlSize(.small)
        case .downloading:
          progress(assets.progress)
          Button("Cancel") { assets.cancel() }.controlSize(.small)
        case .ready: done("Ready")
        }
      }
      if let error = assets.error { errorRow(error) }
    }
  }

  /// The model's languages, plus the one picked under another engine so the picker can still show it.
  private var analyzerLanguages: [DictationSettings.ModelChoice] {
    var ids = assets.languages
    let picked = settings.language
    if !picked.isEmpty && !ids.contains(picked) { ids.append(picked) }
    return ids.map { .init(id: $0, name: DictationSettings.languageName($0)) }.sorted { $0.name < $1.name }
  }

  @ViewBuilder private var whisperRows: some View {
    Picker("Language", selection: $settings.whisperLanguage) {
      ForEach(LocalSetup.whisperLanguages) { Text($0.id == "auto" ? "Detect" : LocalizedStringKey($0.name)).tag($0.id) }
    }
    if settings.whisperLanguage == "auto" {
      LabeledContent("Only these") {
        Menu {
          ForEach(LocalSetup.whisperLanguages.filter { $0.id != "auto" }) { l in
            Toggle(
              l.name,
              isOn: Binding(
                get: { settings.allowedLanguages.contains(l.id) }, set: { settings.setAllowed(l.id, $0) }))
          }
        } label: {
          Text(allowedSummary).lineLimit(1).truncationMode(.tail)
        }
        .fixedSize()
        .frame(maxWidth: 220, alignment: .trailing)
      }
    }
    LabeledContent("Whisper") {
      if let busy = local.whisperBusy, local.whisperProgress == nil {
        working(busy)
      } else if local.whisperBinary != nil {
        done("Installed")
        removeMenu("Uninstall Whisper…") { local.uninstallWhisper() }
      } else {
        Button("Install") { local.installWhisper() }.controlSize(.small)
      }
    }
    Picker("Model", selection: $settings.whisperModel) {
      ForEach(LocalSetup.whisperModels) { Text($0.name).tag($0.id) }
    }
    .onChange(of: settings.whisperModel) { _, _ in local.refresh() }
    LabeledContent("Download") {
      if local.whisperModelReady {
        done("Downloaded")
        removeMenu("Delete Model…") { local.deleteWhisperModel() }
      } else if let p = local.whisperProgress {
        progress(p)
      } else {
        Button("Download") { local.downloadWhisperModel() }.controlSize(.small)
      }
    }
  }

  private var allowedSummary: String {
    let names = settings.allowedLanguages.compactMap { code in
      LocalSetup.whisperLanguages.first { $0.id == code }?.name
    }
    return names.isEmpty ? String(localized: "Any language") : names.joined(separator: ", ")
  }

  @ViewBuilder private var tinyRows: some View {
    let chosen = settings.tinyLanguages
    ForEach(chosen, id: \.self) { language in
      LabeledContent(TinyASR.name(language)) {
        if let p = TinyASR.pack(for: language).flatMap({ tiny.progress[$0.id] }) {
          progress(p)
        } else {
          if TinyASRSetup.isReady(language: language) {
            done("Ready")
          } else {
            Button("Download") { tiny.download(chosen) }.controlSize(.small)
          }
          if chosen.count > 1 {
            removeMenu("Remove") {
              let rest = chosen.filter { $0 != language }
              if tiny.delete(language: language, keeping: rest) { settings.tinyLanguages = rest }
            }
          }
        }
      }
    }
    if tiny.progress.isEmpty, chosen.allSatisfy({ TinyASRSetup.isReady(language: $0) }), !TinyASRSetup.isReady(all: chosen) {
      LabeledContent("Language detection") {
        Button("Download") { tiny.download(chosen) }.controlSize(.small)
      }
    }
    if let error = tiny.error { errorRow(error) }
    Menu("Add Language") {
      ForEach(TinyASR.languages.filter { !chosen.contains($0.id) }, id: \.id) { language in
        Button(language.name) {
          settings.tinyLanguages.append(language.id)
          tiny.download(settings.tinyLanguages)
        }
      }
    }
    .fixedSize()
  }

  // MARK: Clean-up

  @ViewBuilder private var cleanupSections: some View {
    Section {
      choice("Claude", "Your words are sent to Claude", "claude", settings.provider == "claude") {
        settings.provider = "claude"
      }
      if AppleModel.status != .unsupported {
        choice("Apple Intelligence", "On this Mac, light fixes only", "apple.logo", settings.provider == "apple") {
          settings.provider = "apple"
        }
      }
      choice("Local model", "On this Mac", "desktopcomputer", settings.provider == "local") {
        settings.provider = "local"
      }
      choice("Off", "Paste as heard", "text.quote", settings.provider == "off") {
        settings.provider = "off"
      }
    }
    switch settings.provider {
    case "claude":
      Section {
        claudeRow
        modelPickers($settings.model, $settings.effort)
      }
    case "local":
      Section { localRows }
    case "apple" where AppleModel.status != .ready:
      Section {
        Label(
          AppleModel.status == .downloading
            ? "macOS is still downloading the model" : "Turn on Apple Intelligence in System Settings",
          systemImage: "exclamationmark.circle.fill"
        )
        .foregroundStyle(KitbagUI.warning)
      }
    default: EmptyView()
    }
    if settings.provider == "claude" || settings.provider == "local" {
      Section {
        DisclosureGroup(isExpanded: $page.advancedCleanup) {
          VStack(alignment: .leading, spacing: 6) {
            editor($settings.cleanupPrompt, size: 12, height: 160, monospaced: true)
            HStack {
              Spacer()
              Button("Reset to Default") { settings.resetPrompt() }
                .controlSize(.small)
                .disabled(!settings.isCustomPrompt)
            }
          }
        } label: {
          HStack(spacing: 8) {
            Text("Instructions")
            if settings.isCustomPrompt { Pill("Customized", style: .accent) }
          }
        }
      }
    }
  }

  /// One row that always says how Claude is doing, with the one button that helps.
  @ViewBuilder private var claudeRow: some View {
    HStack(spacing: 8) {
      if !claude.checked {
        working(String(localized: "Checking Claude Code…"))
        Spacer()
      } else {
        Image(systemName: claude.ready ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
          .foregroundStyle(claude.ready ? KitbagUI.success : KitbagUI.warning)
        Text(claude.installed ? claude.auth?.summary ?? String(localized: "Couldn't check sign-in") : String(localized: "Claude Code isn't installed"))
        Spacer()
        if let busy = claude.busy {
          working(busy)
        } else if !claude.installed {
          Button("Install") { claude.install() }.controlSize(.small)
        } else {
          if !claude.ready { Button("Sign In") { claude.signIn() }.controlSize(.small) }
          moreMenu {
            if let v = claude.version { Text("Claude Code \(v)") }
            Button("Update Claude Code") { claude.update() }
            Button("Check Again") { claude.refresh() }
          }
        }
      }
    }
    if let error = claude.error { errorRow(error) { claude.error = nil } }
  }

  @ViewBuilder private func modelPickers(_ model: Binding<String>, _ effort: Binding<String>) -> some View {
    let models = claude.models
    let current = ClaudeModel.find(model.wrappedValue, in: models)
    Picker("Model", selection: Binding(get: { current?.id ?? model.wrappedValue }, set: { model.wrappedValue = $0 })) {
      if current == nil { Text(verbatim: model.wrappedValue).tag(model.wrappedValue) }  // no longer offered
      ForEach(models) { Text(verbatim: $0.name).tag($0.id) }
    }
    let levels = DictationSettings.efforts.filter { $0.id.isEmpty || current?.efforts.contains($0.id) ?? true }
    if levels.count > 1 {
      Picker(
        "Effort",
        selection: Binding(
          get: { ClaudeModel.effort(effort.wrappedValue, for: model.wrappedValue, in: models) },
          set: { effort.wrappedValue = $0 })
      ) {
        ForEach(levels) { Text(LocalizedStringKey($0.name)).tag($0.id) }
      }
    }
  }

  @ViewBuilder private var localRows: some View {
    LabeledContent("Ollama") {
      if let busy = local.ollamaBusy, busy == "Removing…" || busy == "Installing…" {
        working(busy)
      } else if local.ollamaPath != nil {
        done("Installed")
        removeMenu("Uninstall Ollama…") { local.uninstallOllama() }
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
    }
    LabeledContent("Download") {
      if let busy = local.ollamaBusy, local.ollamaPath != nil {
        working(busy)
      } else if local.localReady {
        done("Downloaded")
        removeMenu("Delete Model…") { local.deleteLocalModel() }
      } else if local.ollamaPath == nil {
        Text("Install Ollama first").foregroundStyle(.secondary)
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

  // MARK: Help Me Write

  @ViewBuilder private var writeSections: some View {
    Section {
      choice("Claude", "Your request is sent to Claude", "claude", settings.writeProvider == "claude") {
        settings.writeProvider = "claude"
      }
      choice("Local model", "On this Mac", "desktopcomputer", settings.writeProvider == "local") {
        settings.writeProvider = "local"
      }
    }
    if settings.writeProvider == "claude" {
      Section {
        claudeRow
        modelPickers($settings.writeModel, $settings.writeEffort)
      }
    } else {
      Section { localRows } footer: {
        note("Clean-up uses the same model.")
      }
    }
    Section {
      Toggle(isOn: $settings.writeSeesScreen) {
        if settings.writeProvider == "claude" {
          titled("Read the current window", "A picture of it is sent to Claude")
        } else {
          Text("Read the current window")
        }
      }
      if settings.writeSeesScreen && permissions.state(.screenRecording) != .granted {
        HStack {
          Text("Allow Screen Recording")
          Spacer()
          Button("Allow…") { Task { await permissions.request(.screenRecording) } }.controlSize(.small)
        }
      }
      Toggle(isOn: Binding(get: { !settings.writeInsertsSpoken }, set: { settings.writeInsertsSpoken = !$0 })) {
        Text("Preview spoken requests before inserting")
      }
      TextField("About me", text: $settings.writePreferences, prompt: Text("Name, tone, sign-off…"), axis: .vertical)
        .lineLimit(1...4)
    }
    shortcutSection
  }

  private var shortcutSection: some View {
    Section("Prompt shortcuts") {
      ForEach(settings.shortcuts) { shortcut in
        if page.editingShortcut == shortcut.id {
          shortcutEditor(shortcut.id)
        } else {
          HStack {
            VStack(alignment: .leading, spacing: 2) {
              Text(shortcut.title.isEmpty ? String(localized: "Untitled") : "/" + shortcut.title)
              Text(shortcut.prompt).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            Button("Edit") { editShortcut(shortcut.id) }.controlSize(.small)
          }
        }
      }
      HStack {
        Button("Add Shortcut") {
          let new = PromptShortcut(name: "", prompt: "")
          editShortcut(new.id)
          settings.shortcuts.append(new)
        }
        let missing = PromptShortcut.builtIn.filter { b in !settings.shortcuts.contains { $0.id == b.id } }
        if !missing.isEmpty {
          Button("Restore Defaults") { settings.shortcuts = missing + settings.shortcuts }
        }
      }
      .controlSize(.small)
    }
  }

  private func shortcutEditor(_ id: UUID) -> some View {
    // By id, not position: the row may outlive its shortcut for a moment while it is being deleted.
    func field(_ key: WritableKeyPath<PromptShortcut, String>) -> Binding<String> {
      Binding(
        get: { settings.shortcuts.first { $0.id == id }?[keyPath: key] ?? "" },
        set: { value in
          if let i = settings.shortcuts.firstIndex(where: { $0.id == id }) { settings.shortcuts[i][keyPath: key] = value }
        })
    }
    return VStack(alignment: .leading, spacing: 8) {
      TextField("Name", text: field(\.name), prompt: Text("Name"))
        .textFieldStyle(.roundedBorder).labelsHidden()
      editor(field(\.prompt), size: 13, height: 70)
        .accessibilityLabel("Prompt")
      HStack {
        Button("Delete") {
          page.editingShortcut = nil
          settings.shortcuts.removeAll { $0.id == id }
        }
        Spacer()
        Button("Done") { editShortcut(nil) }
          .disabled(settings.shortcuts.first { $0.id == id }?.isUsable == false)
      }
      .controlSize(.small)
    }
    .padding(.vertical, 4)
  }

  /// Opens one shortcut for editing; one left without a name and prompt is dropped.
  private func editShortcut(_ id: UUID?) {
    page.editingShortcut = id
    settings.shortcuts.removeAll { $0.id != id && $0.name.isEmpty && $0.prompt.isEmpty }
  }

  // MARK: History

  @ViewBuilder private var historySections: some View {
    Section {
      TodayRow()
    }
    Section {
      DictationHistoryList(height: DictationStats.shared.history.isEmpty ? 110 : 260)
      Picker("Keep", selection: $settings.historyLimit) {
        ForEach(DictationSettings.historyChoices, id: \.self) { n in
          Text(n == 0 ? "Nothing" : "Last \(n)").tag(n)
        }
      }
      HStack {
        Spacer()
        Button("Open in Window") { DictationHistory.show() }.controlSize(.small)
      }
    }
  }

  // MARK: Pieces

  private func titled(_ title: LocalizedStringKey, _ detail: LocalizedStringKey) -> some View {
    VStack(alignment: .leading, spacing: 2) {
      Text(title)
      Text(detail).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
  }

  private func note(_ text: LocalizedStringKey) -> some View {
    Text(text).font(.caption).foregroundStyle(.secondary)
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(.horizontal, 10)  // in line with the section titles
  }

  /// One option of a list where exactly one is picked. The whole row is clickable.
  private func choice(
    _ title: LocalizedStringKey, _ detail: LocalizedStringKey, _ symbol: String, _ selected: Bool,
    pick: @escaping () -> Void
  ) -> some View {
    Button(action: pick) {
      HStack(spacing: 12) {
        Group {
          if symbol == "claude" {
            ClaudeLogo(size: 18)
          } else {
            Image(systemName: symbol)
              .font(.system(size: 15))
              .foregroundStyle(selected ? Color.accentColor : .secondary)
          }
        }
        .frame(width: 24)
        titled(title, detail)
        Spacer()
        Image(systemName: selected ? "checkmark.circle.fill" : "circle")
          .font(.system(size: 16))
          .foregroundStyle(selected ? Color.accentColor : Color.secondary.opacity(0.5))
      }
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .accessibilityElement(children: .combine)
    .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
  }

  private func keycap(_ text: String, highlighted: Bool) -> some View {
    Text(text)
      .font(.system(size: 13, weight: .semibold, design: .rounded))
      .foregroundStyle(highlighted ? Color.accentColor : .primary)
      .padding(.horizontal, 10).padding(.vertical, 5)
      .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
      .overlay(
        RoundedRectangle(cornerRadius: 7, style: .continuous)
          .strokeBorder(highlighted ? Color.accentColor.opacity(0.6) : Color.primary.opacity(0.14), lineWidth: 0.75))
      .fixedSize()
  }

  private func editor(_ text: Binding<String>, size: CGFloat, height: CGFloat, monospaced: Bool = false) -> some View {
    TextEditor(text: text)
      .font(.system(size: size, design: monospaced ? .monospaced : .default))
      .scrollContentBackground(.hidden)
      .padding(6)
      .frame(height: height)
      .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
      .overlay(
        RoundedRectangle(cornerRadius: 8, style: .continuous)
          .strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.75))
  }

  private func done(_ title: LocalizedStringKey) -> some View {
    Label(title, systemImage: "checkmark.circle.fill").foregroundStyle(KitbagUI.success)
  }

  private func working(_ text: String) -> some View {
    HStack(spacing: 6) {
      ProgressView().controlSize(.small)
      Text(text).foregroundStyle(.secondary).lineLimit(1)
    }
  }

  private func progress(_ value: Double) -> some View {
    HStack(spacing: 6) {
      ProgressView(value: value).frame(width: 90)
      Text("\(Int(value * 100))%").monospacedDigit()
    }
  }

  private func moreMenu<Items: View>(@ViewBuilder _ items: () -> Items) -> some View {
    Menu(content: items) { Image(systemName: "ellipsis.circle") }
      .menuStyle(.borderlessButton)
      .menuIndicator(.hidden)
      .fixedSize()
      .accessibilityLabel("More")
  }

  /// Removing things is rare, so it stays out of the way.
  private func removeMenu(_ title: LocalizedStringKey, _ action: @escaping () -> Void) -> some View {
    moreMenu { Button(title, role: .destructive, action: action) }
  }

  private func errorRow(_ text: String, dismiss: (() -> Void)? = nil) -> some View {
    HStack(spacing: 8) {
      Label(text, systemImage: "exclamationmark.triangle.fill")
        .font(.callout).foregroundStyle(KitbagUI.danger)
        .fixedSize(horizontal: false, vertical: true)
      Spacer()
      if let dismiss { Button("Dismiss", action: dismiss).controlSize(.small) }
    }
  }
}

/// Today's totals, with the way to the full dashboard.
private struct TodayRow: View {
  @ObservedObject var stats = DictationStats.shared

  var body: some View {
    let t = DictationSummary(stats.sessions(since: Calendar.current.startOfDay(for: Date())))
    HStack {
      if t.sessions == 0 {
        Text("Nothing dictated today").foregroundStyle(.secondary)
      } else {
        Text("\(t.words) words in \(DashboardView.duration(t.speakSeconds)) · \(DashboardView.money(t.cost))")
      }
      Spacer()
      Button("Open Dashboard") { DictationDashboard.show() }.controlSize(.small)
    }
  }
}
