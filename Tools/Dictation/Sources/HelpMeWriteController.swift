import AppKit
import Combine
import KitbagCore

/// What the Help Me Write window shows.
@MainActor
final class HelpMeWriteState: ObservableObject {
  enum Phase: Equatable { case typing, listening, transcribing, writing, result }
  @Published var phase = Phase.typing
  /// What is in the text box: the request, or a change to the draft.
  @Published var input = "" {
    didSet {
      guard input != oldValue else { return }
      menuIndex = 0
      menuClosed = false
    }
  }
  /// The prompt shortcut the text will be used with.
  @Published var shortcut: PromptShortcut?
  @Published var shortcuts: [PromptShortcut] = []
  /// The highlighted row of the "/" list.
  @Published var menuIndex = 0
  /// Esc hides the list until something else is typed.
  @Published var menuClosed = false
  @Published var draft = ""
  @Published var error: String?
  @Published var selection = ""
  @Published var seesScreen = false
  /// Screen context is wanted but macOS hasn't allowed it.
  @Published var screenBlocked = false
  /// Bumped to move the keyboard back into the text box.
  @Published var focus = 0

  /// The "/" list; empty when it isn't open.
  var menu: [PromptShortcut] {
    guard !menuClosed, shortcut == nil, phase == .typing || phase == .result,
      let slash = PromptShortcut.slash(in: input)
    else { return [] }
    return PromptShortcut.matches(slash.query, in: shortcuts)
  }

  func moveInMenu(_ step: Int) {
    let count = menu.count
    if count > 0 { menuIndex = (menuIndex + step + count) % count }
  }
}

/// Runs Help Me Write: hold the keys, speak or type what you want, and the answer is inserted where
/// you were typing.
@MainActor
final class HelpMeWriteController {
  private unowned let model: DictationModel
  private var settings: DictationSettings { model.settings }
  let state = HelpMeWriteState()
  private let watcher = HoldKeyWatcher()
  private lazy var panel = HelpMeWritePanel(controller: self)
  private var context = WritingContext()
  private var shot: Task<Data?, Never>?
  private var copying: Task<Void, Never>?
  private var writing: Task<Void, Never>?
  /// The last request sent, for "Try again".
  private var lastRequest: WritingRequest?
  /// What was in the text box for it, to put back if writing is stopped or fails.
  private var sent: (shortcut: PromptShortcut?, text: String) = (nil, "")
  /// Claude Code, started as soon as the window opens so the answer comes sooner.
  private let starter = ClaudeStarter()
  private var spoken = false
  /// Listening has ended but the words aren't back yet.
  private var awaitingWords = false
  /// The answer on screen before the one being written, to go back to if that is stopped.
  private var previousDraft = ""
  private var bag = Set<AnyCancellable>()
  private var running = false

  var isOpen: Bool { panel.isShown }

  init(model: DictationModel) {
    self.model = model
    watcher.onAction = { [weak self] in self?.handle($0) }
  }

  // MARK: Lifecycle

  func start() {
    running = true
    settings.$speakKeys.combineLatest(settings.$typeKeys).dropFirst()
      .sink { [weak self] speak, type in self?.watcher.start(speakKeys: speak, typeKeys: type) }
      .store(in: &bag)
    watcher.start(speakKeys: settings.speakKeys, typeKeys: settings.typeKeys)
  }

  func stop() {
    running = false
    close()
    watcher.stop()
    bag.removeAll()
  }

  /// Also used to listen again once Accessibility has been allowed.
  func pause(_ paused: Bool) {
    guard running else { return }
    if paused {
      watcher.stop()
    } else {
      watcher.start(speakKeys: settings.speakKeys, typeKeys: settings.typeKeys)
    }
  }

  // MARK: Gestures

  private func handle(_ action: HoldGesture.Action) {
    // A plain dictation is under way: a window opening now would take the text it is about to paste.
    if !isOpen && model.phase != .idle { return }
    switch action {
    case .startSpeak: speak()
    case .endSpeak: finishSpeaking()
    case .cancelSpeak: abandonSpeaking()
    case .openType: openType()
    case .typeReleased: takeKeyboard()
    case .cancelType:  // it was ⌥ plus a key after all
      if state.phase == .typing && state.input.isEmpty && state.draft.isEmpty && !panel.isKey && !panel.containsMouse {
        close()
      }
    }
  }

  /// Reads where the person is and opens the window there, without taking the keyboard yet.
  private func open() {
    state.shortcuts = settings.shortcuts.filter(\.isUsable)
    reset()
    context = ContextReader.readText()
    startScreenshot()
    if settings.writeProvider == "claude", let setup = claudeSetup { starter.prepare(launch: setup) }
    state.selection = context.selection
    state.screenBlocked = settings.writeSeesScreen && !context.isSecure && !CGPreflightScreenCaptureAccess()
    state.seesScreen = shot != nil
    if context.isSecure { state.error = String(localized: "This is a password field, so nothing on it was read.") }
    panel.show()
  }

  private func startScreenshot() {
    shot = nil
    guard settings.writeSeesScreen, !context.isSecure, CGPreflightScreenCaptureAccess(), let app = context.app
    else { return }
    shot = Task { await ContextReader.screenshot(of: app) }
  }

  /// Once the held keys are up: reads the selection with ⌘C if Accessibility couldn't, then takes the
  /// keyboard. The order matters, as ⌘C must reach the other app while it still has the keyboard.
  private func takeKeyboard() {
    guard isOpen else { return }
    let previous = copying
    copying = Task {
      await previous?.value
      await readSelectionIfNeeded()
      guard !Task.isCancelled, isOpen else { return }
      panel.takeKeyboard()
      state.focus += 1
    }
  }

  private func readSelectionIfNeeded() async {
    guard context.needsCopy, !context.isSecure, let app = context.app else { return }
    context.needsCopy = false
    let text = await ContextReader.copySelection(from: app)
    guard !Task.isCancelled, !text.isEmpty else { return }
    context.selection = text
    state.selection = text
  }

  private func openType() {
    if !isOpen { open() } else if state.phase == .listening { return }
    if state.phase == .typing || state.phase == .result { state.focus += 1 }
  }

  // MARK: Speaking

  private func speak() {
    if isOpen {
      // Speaking again changes the draft, or adds to what was being typed.
      guard state.phase == .typing || state.phase == .result else { return }
    } else {
      open()
      guard !context.isSecure else { return takeKeyboard() }
    }
    let before = state.phase
    let started = model.beginInstruction { [weak self] result in self?.heard(result, from: before) }
    guard started else {
      state.error = String(localized: "Dictation is using the microphone.")
      return takeKeyboard()
    }
    state.error = nil
    state.phase = .listening
  }

  /// The hold turned out to be a shortcut or an accidental tap.
  private func abandonSpeaking() {
    guard state.phase == .listening else { return }
    model.cancelInstruction()
    restorePhase()
    if state.input.isEmpty && state.draft.isEmpty && !panel.isKey { close() }
  }

  private func finishSpeaking() {
    guard state.phase == .listening else { return }
    awaitingWords = true
    state.phase = .transcribing
    model.finishInstruction()
  }

  private func restorePhase() {
    state.phase = state.draft.isEmpty ? .typing : .result
    state.focus += 1
  }

  private func heard(_ result: Result<String, DictationModel.StartError>, from before: HelpMeWriteState.Phase) {
    guard isOpen else { return }
    awaitingWords = false
    switch result {
    case .success(let words):
      state.phase = .transcribing
      copying = Task {
        await readSelectionIfNeeded()  // the keys are up by now
        guard !Task.isCancelled, isOpen else { return }
        panel.takeKeyboard()
        let typed = state.input.trimmingCharacters(in: .whitespacesAndNewlines)
        send(typed.isEmpty ? words : typed + " " + words, spoken: true)
      }
    case .failure(let error):
      guard let message = error.errorDescription else {  // Esc
        if state.input.isEmpty && state.draft.isEmpty { close() } else { restorePhase() }
        return
      }
      restorePhase()
      state.error = message
      takeKeyboard()
    }
  }

  // MARK: Writing

  /// Return in the text box.
  func submit() {
    guard state.phase == .typing || state.phase == .result else { return }
    let menu = state.menu
    if !menu.isEmpty { return choose(menu[min(state.menuIndex, menu.count - 1)]) }
    let text = state.input.trimmingCharacters(in: .whitespacesAndNewlines)
    if state.shortcut == nil, let typed = PromptShortcut.parse(text, in: state.shortcuts) {
      state.shortcut = typed.shortcut
      state.input = typed.text
      return submit()
    }
    guard !text.isEmpty || state.shortcut != nil else {
      if state.phase == .result { insert() }
      return
    }
    let previous = copying
    copying = Task {
      await previous?.value
      guard !Task.isCancelled, isOpen else { return }
      send(text, spoken: false)
    }
  }

  /// Picks a prompt shortcut. With something to use it on, it runs at once; otherwise it waits for text.
  func choose(_ shortcut: PromptShortcut) {
    guard state.phase == .typing || state.phase == .result else { return }
    if let slash = PromptShortcut.slash(in: state.input) { state.input = slash.before }
    state.shortcut = shortcut
    if state.input.allSatisfy(\.isWhitespace) && state.selection.isEmpty && state.draft.isEmpty {
      state.input = ""
      state.focus += 1
    } else {
      submit()
    }
  }

  private func send(_ text: String, spoken: Bool) {
    self.spoken = spoken
    sent = (state.shortcut, text)
    let request = WritingRequest(
      instruction: state.shortcut?.prompt ?? text, typed: state.shortcut == nil ? "" : text, context: context, draft: state.draft,
      preferences: settings.writePreferences)
    write(request)
  }

  func retry() {
    guard state.phase == .result || state.phase == .typing, let lastRequest else { return }
    spoken = false
    write(lastRequest)
  }

  private func write(_ request: WritingRequest) {
    writing?.cancel()
    lastRequest = request
    previousDraft = state.draft
    state.shortcut = nil
    state.input = ""
    state.error = nil
    state.draft = ""
    state.phase = .writing
    writing = Task {
      var request = request
      do {
        // The picture was started when the window opened; it may have been switched off since.
        request.screenshot = state.seesScreen ? await shot?.value : nil
        try Task.checkCancellation()
        if state.selection.isEmpty { request.selection = "" }
        let text = try await generate(request)
        try Task.checkCancellation()
        state.draft = text
        state.phase = .result
        // A terminal runs what is pasted, so there the person always looks first.
        if spoken && settings.writeInsertsSpoken && !context.isTerminal { return insert() }
      } catch {
        guard !Task.isCancelled else { return }
        state.draft = previousDraft
        restoreInput()
        state.phase = previousDraft.isEmpty ? .typing : .result
        state.error = error.localizedDescription
      }
      state.focus += 1
    }
  }

  private func restoreInput() {
    state.shortcut = sent.shortcut
    state.input = sent.text
  }

  private func generate(_ request: WritingRequest) async throws -> String {
    let cancel = CancelFlag()
    let show = Shell.Listener { [weak self] piece in
      guard let self, self.state.phase == .writing, !cancel.isCancelled() else { return }
      self.state.draft += piece
    }
    if settings.writeProvider == "local" {
      guard await model.local.ensureServer() else {
        throw BackendFailure(message: String(localized: "Ollama isn't running."))
      }
      let server = model.local.server, tag = settings.localModel
      return try await background(cancel: cancel) {
        try server.write(model: tag, request: request, cancel: cancel, listener: show)
      }
    }
    guard let setup = claudeSetup else {
      throw BackendFailure(message: String(localized: "Claude Code isn't installed. See Dictation settings."))
    }
    let text = try await background(cancel: cancel) { [starter] in
      try starter.write(launch: setup, request: request, cancel: cancel, listener: show)
    }
    if isOpen { starter.prepare(launch: setup) }  // for "make it shorter"
    return text
  }

  private var claudeSetup: ClaudeLaunch? {
    model.claude.setup(
      model: settings.writeModel, effort: settings.writeEffort, prompt: writingInstructions())
  }

  /// Stops writing and goes back to what was there before.
  func stopWriting() {
    guard state.phase == .writing || state.phase == .transcribing else { return }
    copying?.cancel()
    if awaitingWords {  // nothing was sent yet
      awaitingWords = false
      model.cancelInstruction()
    } else {
      writing?.cancel()
      restoreInput()
      state.draft = previousDraft
    }
    restorePhase()
  }

  // MARK: Using the answer

  func insert() {
    let text = state.draft
    guard state.phase == .result, !text.isEmpty else { return }
    let app = context.app
    close()
    Task { [model] in
      if let app, !app.isTerminated, NSWorkspace.shared.frontmostApplication != app {
        app.activate()
        try? await Task.sleep(nanoseconds: 250_000_000)
      }
      try? await Task.sleep(nanoseconds: 100_000_000)  // the other window takes the keyboard back
      // Never paste into some other app; without Accessibility it can't be pasted at all.
      let there = app == nil || NSWorkspace.shared.frontmostApplication == app
      if there && Paster.paste(text) { return }
      if !there {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
      }
      model.showNotice(String(localized: "Copied. Press ⌘V to paste"))
    }
  }

  func copy() {
    guard !state.draft.isEmpty else { return }
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(state.draft, forType: .string)
    close()
  }

  /// The screen could be added to this request (it was off in settings, so none was taken).
  var canAddScreen: Bool {
    !state.seesScreen && !state.screenBlocked && !context.isSecure && context.app != nil
      && CGPreflightScreenCaptureAccess()
  }

  func removeSelection() { state.selection = "" }

  func toggleScreen() {
    if state.screenBlocked {
      close()
      Task { await PermissionCenter.shared.request(.screenRecording) }
      return
    }
    if shot == nil {
      context.screenshot = nil
      if let app = context.app, CGPreflightScreenCaptureAccess(), !context.isSecure {
        shot = Task { await ContextReader.screenshot(of: app) }
      }
    }
    state.seesScreen = shot != nil && !state.seesScreen
  }

  /// The microphone button: start or finish speaking without holding any keys.
  func toggleMicrophone() {
    if state.phase == .listening { finishSpeaking() } else { speak() }
  }

  /// Esc: first stops what is going on, then closes.
  func escape() {
    if !state.menu.isEmpty {
      state.menuClosed = true
      return
    }
    switch state.phase {
    case .writing, .transcribing: stopWriting()
    default: close()
    }
  }

  func close() {
    model.cancelInstruction()  // does nothing unless it is recording for us
    writing?.cancel()
    copying?.cancel()
    shot?.cancel()
    starter.release()
    panel.hide()
    reset()
  }

  private func reset() {
    writing = nil
    copying = nil
    shot = nil
    lastRequest = nil
    sent = (nil, "")
    awaitingWords = false
    previousDraft = ""
    context = WritingContext()
    state.phase = .typing
    state.input = ""
    state.shortcut = nil
    state.draft = ""
    state.error = nil
    state.selection = ""
    state.seesScreen = false
    state.screenBlocked = false
  }

  var usesClaude: Bool { settings.writeProvider == "claude" }

  var levels: OverlayState { model.levels }
}
