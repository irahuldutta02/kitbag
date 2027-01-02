import AVFoundation
import AppKit
import Combine
import KitbagCore
import Speech

/// Runs one dictation at a time: shortcut -> record -> (Claude cleans it up) -> paste.
@MainActor
final class DictationModel: ObservableObject {
  enum Phase: Equatable { case idle, listening, processing }

  struct StartError: LocalizedError {
    let errorDescription: String?
  }

  let settings = DictationSettings()
  @Published private(set) var phase: Phase = .idle
  @Published private(set) var lastText = ""
  @Published private(set) var accessibilityGranted = AXIsProcessTrusted()
  /// True while a run started from the settings test box is in progress.
  @Published private(set) var testing = false
  private var testSink: ((String) -> Void)?
  /// Set while Help Me Write is using the microphone: the words go to it untouched, and it shows
  /// the recording itself instead of the pill.
  private var instructionSink: ((Result<String, StartError>) -> Void)?
  private lazy var helpMeWrite = HelpMeWriteController(model: self)

  lazy var local = LocalSetup(settings: settings)
  let claude = ClaudeSetup()
  private let appleCapture = SpeechCapture()
  private let whisper = WhisperCapture()
  private let tinyCapture = TinyASRCapture()
  let tiny = TinyASRSetup()
  let speechAssets = AppleSpeechAssets()
  /// An `AnalyzerCapture` once one has been needed; stored untyped because it needs macOS 26.
  private var analyzer: (any Recorder)?
  private lazy var recorder: any Recorder = appleCapture
  private let overlay = DictationOverlay()
  private let silencer = Silencer()
  private let hotKey = GlobalHotKey()
  private let escKey = GlobalHotKey()
  private let lockKey = GlobalHotKey()
  private var processing: Task<Void, Never>?
  private let guide = AccessibilityGuide()
  private let fnWatcher = FnKeyWatcher()
  private var fnDownAt: Date?
  private var lastTapAt: Date?
  private var locked = false  // started by a double click: stays on until the next double click
  private var abortStart = false
  private var stopAfterStart = false
  private var fnTriggered = false
  private static let holdThreshold = 0.3
  private static let doubleClickWindow = 0.45
  private var bag = Set<AnyCancellable>()
  private var starting = false
  private var hideTask: Task<Void, Never>?
  private var speakingToWrite: Bool { instructionSink != nil }
  /// Loudness of the microphone, for whoever draws the waveform.
  var levels: OverlayState { overlay.state }
  private var listeningSince: Date?
  /// False for a model that only serves the Settings page: it must not grab global shortcuts or listen for the Globe key.
  private(set) var started = false

  init() {
    // Needed by "Test dictation" in Settings too, which runs without start().
    escKey.onPress = { [weak self] in self?.cancel() }
    appleCapture.onLevel = { [weak self] in self?.overlay.state.push($0) }
    whisper.onLevel = { [weak self] in self?.overlay.state.push($0) }
    tinyCapture.onLevel = { [weak self] in self?.overlay.state.push($0) }
  }

  // MARK: Lifecycle

  func start() throws {
    started = true
    hotKey.onPress = { [weak self] in self?.toggle() }
    lockKey.onPress = { [weak self] in self?.lockToggle() }
    fnWatcher.onDown = { [weak self] in self?.fnDown() }
    fnWatcher.onUp = { [weak self] in self?.fnUp() }
    settings.$shortcut.dropFirst().sink { [weak self] _ in _ = self?.registerHotKey() }.store(in: &bag)
    settings.$lockShortcut.dropFirst().sink { [weak self] _ in _ = self?.registerHotKey() }.store(in: &bag)
    refreshStatus()
    guard registerHotKey() else {
      stop()  // nothing may be left listening when the tool fails to start
      throw StartError(
        errorDescription: String(localized: "\(settings.shortcut.display) is used by another app. Pick a different shortcut."))
    }
    helpMeWrite.start()
  }

  func stop() {
    started = false
    helpMeWrite.stop()
    cancel()
    silencer.restore()
    hotKey.unregister()
    escKey.unregister()
    lockKey.unregister()
    fnWatcher.stop()
    bag.removeAll()
    guide.close()
    local.stop()
  }

  /// Hold-to-talk needs the Globe key as the main shortcut; double-tapping it locks dictation on
  /// unless the lock shortcut was changed to a key combination.
  private var holdEnabled: Bool { settings.shortcut.isFn }
  private var doubleTapEnabled: Bool { settings.lockShortcut == nil }

  func registerHotKey() -> Bool {
    guard started else { return true }
    lockKey.unregister()
    var ok = true
    if let lock = settings.lockShortcut {
      ok = lockKey.register(keyCode: lock.keyCode, modifiers: lock.modifiers)
    }
    if holdEnabled {
      hotKey.unregister()
    } else {
      ok = hotKey.register(keyCode: settings.shortcut.keyCode, modifiers: settings.shortcut.modifiers) && ok
    }
    if ok && (holdEnabled || doubleTapEnabled) {
      fnWatcher.start()  // only once the shortcuts are in place
    } else {
      fnWatcher.stop()
    }
    return ok
  }

  /// The lock shortcut as a key combination: switches dictation on (staying on) or off.
  private func lockToggle() {
    if speakingToWrite { return }
    fnTriggered = false
    switch phase {
    case .idle:
      locked = true
      begin()
    case .listening:
      if locked { finish() } else { locked = true }
    case .processing: break
    }
  }

  /// Frees the shortcut while the person is choosing a new one.
  func pauseHotKey(_ paused: Bool) {
    guard started else { return }
    helpMeWrite.pause(paused)
    if paused {
      hotKey.unregister()
      lockKey.unregister()
      fnWatcher.stop()
    } else {
      _ = registerHotKey()
    }
  }

  func refreshStatus() {
    claude.refresh()
    local.refresh()
    let granted = AXIsProcessTrusted()
    if granted && !accessibilityGranted {  // the keys can be heard now
      _ = registerHotKey()
      helpMeWrite.pause(false)
    }
    accessibilityGranted = granted
  }

  // MARK: Dictation

  // MARK: Globe (fn) key: hold to speak, or double click to start and double click to stop

  private func fnDown() {
    if speakingToWrite { return }
    let now = Date()
    fnDownAt = now
    if locked {  // second click of the stop
      if doubleTapEnabled, let t = lastTapAt, now.timeIntervalSince(t) < Self.doubleClickWindow {
        lastTapAt = nil
        finish()
      }
      return
    }
    if holdEnabled && phase == .idle && !starting {
      fnTriggered = true
      abortStart = false
      stopAfterStart = false
      begin()
    }
  }

  private func fnUp() {
    if speakingToWrite { return }
    guard let down = fnDownAt else { return }
    fnDownAt = nil
    let now = Date()
    let held = now.timeIntervalSince(down)
    if locked {
      if held < Self.holdThreshold { lastTapAt = now }
      return
    }
    if held >= Self.holdThreshold {  // hold to speak: let go to finish
      lastTapAt = nil
      if holdEnabled {
        if phase == .listening { finish() } else if starting { stopAfterStart = true }
      }
      return
    }
    if doubleTapEnabled, let t = lastTapAt, now.timeIntervalSince(t) < Self.doubleClickWindow {  // double click: keep going
      lastTapAt = nil
      locked = true
      abortStart = false  // the first tap of this double click may already have asked a start to give up
      if phase == .idle && !starting { begin() }
      return
    }
    lastTapAt = now  // a single click: not dictation (yet), so drop the recording quietly
    if holdEnabled { stopSilently() }
  }

  private func stopSilently() {
    if speakingToWrite { return }  // a stray Globe tap is not Help Me Write's business
    if starting {
      abortStart = true
    } else if phase == .listening {
      escKey.unregister()
      recorder.cancel()
      silencer.restore()
      phase = .idle
      overlay.hide()
    }
  }

  /// Start/stop from the test box in settings: the text goes to `sink` instead of being pasted elsewhere.
  func toggleTest(_ sink: @escaping (String) -> Void) {
    if phase == .idle && !starting {
      testSink = sink
      testing = true
    }
    toggle()
  }

  private func endTest() {
    testSink = nil
    testing = false
  }

  // MARK: Listening for Help Me Write

  /// Records an instruction. False when the microphone is busy. `done` is called once, with the words
  /// or the reason there are none, unless `cancelInstruction()` is called first.
  func beginInstruction(_ done: @escaping (Result<String, StartError>) -> Void) -> Bool {
    guard phase == .idle, !starting else { return false }
    instructionSink = done
    abortStart = false
    stopAfterStart = false
    fnTriggered = false
    begin()
    return true
  }

  func finishInstruction() {
    guard speakingToWrite else { return }
    if phase == .listening { finish() } else if starting { stopAfterStart = true }
  }

  func cancelInstruction() {
    guard speakingToWrite else { return }
    instructionSink = nil
    cancel()
  }

  func toggle() {
    if speakingToWrite { return }  // the microphone is Help Me Write's until it is done
    fnTriggered = false
    switch phase {
    case .idle: begin()
    case .listening: finish()
    case .processing: break
    }
  }

  private func begin() {
    guard !starting else { return }
    starting = true
    hideTask?.cancel()
    Task {
      defer {
        starting = false
        if phase != .listening {
          // It never got going: don't leave "locked" or "stop right after start" behind.
          locked = false
          stopAfterStart = false
          endTest()
          // A sink still here means it never started and nothing said why.
          if phase == .idle, let sink = instructionSink {
            instructionSink = nil
            sink(.failure(StartError(errorDescription: nil)))
          }
        }
      }
      local.refresh()
      let useWhisper = settings.engine == "whisper"
      let useAnalyzer = settings.engine == "analyzer"
      let useTiny = settings.engine == "tinyasr"
      if useTiny && !settings.tinyLanguages.contains(where: { TinyASRSetup.isReady(language: $0) }) {
        return flash(String(localized: "Download the TinyASR model in Dictation settings first"), error: true)
      }
      if useWhisper && (local.whisperBinary == nil || !local.whisperModelReady) {
        return flash(String(localized: "Set up Whisper in Dictation settings first"), error: true)
      }
      if useAnalyzer {
        await speechAssets.refresh(language: settings.language)
        guard speechAssets.state == .ready else {
          return flash(String(localized: "Download the speech model in Dictation settings first"), error: true)
        }
      }
      // Only the classic recognizer needs the Speech Recognition permission.
      guard await ensurePermissions(speech: !useWhisper && !useAnalyzer && !useTiny) else { return }
      if abortStart {
        abortStart = false
        return
      }
      silencer.silence()  // keep the Mac quiet while listening
      do {
        overlay.state.reset()
        if useWhisper {
          whisper.binary = local.whisperBinary
          whisper.modelPath = LocalSetup.whisperModelPath(settings.whisperModel)
          whisper.allowed = settings.allowedLanguages
          recorder = whisper
        } else if useTiny {
          recorder = tinyCapture
        } else if useAnalyzer, #available(macOS 26, *) {
          let capture = analyzer ?? AnalyzerCapture()
          capture.onLevel = { [state = overlay.state] in state.push($0) }
          analyzer = capture
          recorder = capture
        } else {
          recorder = appleCapture
        }
        try recorder.start(
          language: useWhisper ? settings.whisperLanguage : useTiny ? settings.tinyLanguages.joined(separator: ",") : settings.language)
        phase = .listening
        listeningSince = Date()
        if !speakingToWrite, settings.provider == "claude", let setup = cleanupSetup {
          starter.prepare(launch: setup)  // gets going while the person talks
        }
        if speakingToWrite {
          overlay.hide()  // Help Me Write draws its own waveform; drop any old notice
        } else if fnTriggered {  // a quick tap shouldn't flash the pill
          Task {
            try? await Task.sleep(nanoseconds: 250_000_000)
            if phase == .listening { overlay.show() }
          }
        } else {
          overlay.show()
        }
        _ = escKey.register(keyCode: 53, modifiers: 0)  // esc cancels while listening
        if stopAfterStart {
          stopAfterStart = false
          finish()
        }
      } catch {
        silencer.restore()
        flash(error.localizedDescription, error: true)
      }
    }
  }

  private func finishForHelpMeWrite(_ sink: @escaping (Result<String, StartError>) -> Void) {
    phase = .processing
    listeningSince = nil
    processing = Task {
      defer { if !Task.isCancelled { processing = nil; escKey.unregister() } }
      let raw = await recorder.stop()
      if Task.isCancelled { return }
      silencer.restore()
      phase = .idle
      instructionSink = nil
      var problem = String(localized: "Didn't catch that")
      if let failure = recorder.failure {
        problem = failure.localizedDescription
      }
      sink(raw.isEmpty ? .failure(StartError(errorDescription: problem)) : .success(raw))
    }
  }

  private func finish() {
    locked = false
    if let sink = instructionSink { return finishForHelpMeWrite(sink) }
    let sink = testSink
    endTest()
    phase = .processing
    _ = escKey.register(keyCode: 53, modifiers: 0)  // esc also cancels while it is being processed
    overlay.state.mode = .processing
    overlay.show()  // a quick release never showed the pill, so "Working…" needs it too
    let spoke = listeningSince.map { Date().timeIntervalSince($0) } ?? 0
    listeningSince = nil
    processing = Task {
      defer { if !Task.isCancelled { processing = nil; escKey.unregister(); starter.release() } }
      let raw = await recorder.stop()
      if Task.isCancelled { return }
      silencer.restore()  // recording is over: bring the sound back before the slow clean-up
      guard !raw.isEmpty else {
        phase = .idle
        var problem = String(localized: "Didn't catch that")
        if let failure = recorder.failure {
          problem = failure.localizedDescription
        }
        return flash(problem, error: true)
      }
      var text = raw
      var note: String?
      var usage = CleanText(text: raw, inputTokens: 0, outputTokens: 0, cost: 0)
      var usedModel: String?
      let prompt = settings.effectivePrompt
      switch settings.provider {
      case "claude":
        if let setup = cleanupSetup {
          do {
            let cancel = CancelFlag()
            usage = try await background(cancel: cancel) { [starter] in
              try starter.refine(launch: setup, transcript: raw, cancel: cancel)
            }
            text = usage.text
            usedModel = settings.model
          } catch {
            note = String(localized: "Claude couldn't clean it up, pasted as spoken")
          }
        } else {
          note = String(localized: "Claude Code isn't installed, pasted as spoken")
        }
      case "local":
        if await local.ensureServer() {
          do {
            let server = local.server, tag = settings.localModel, cancel = CancelFlag()
            usage = try await background(cancel: cancel) {
              try server.refine(model: tag, prompt: prompt, transcript: raw, cancel: cancel)
            }
            text = usage.text
            usedModel = settings.localModel
          } catch {
            note = String(localized: "The local model couldn't clean it up, pasted as spoken")
          }
        } else {
          note = String(localized: "Ollama isn't running, pasted as spoken")
        }
      case "apple":
        do {
          text = try await AppleModel.refine(raw)
          usedModel = "apple-on-device"
        } catch {
          note = String(localized: "Apple AI couldn't clean it up, pasted as spoken")
        }
      default: break
      }
      if Task.isCancelled { return }
      if let sink {
        phase = .idle
        sink(text)
        if let note { flash(note, error: true) } else { overlay.hide() }
        return
      }
      lastText = text
      phase = .idle
      usage.text = text
      DictationStats.shared.add(FinishedDictation(speakSeconds: spoke, raw: raw, result: usage, model: usedModel))
      if !Paster.paste(text) {
        flash(String(localized: "Copied. Press ⌘V to paste (allow Accessibility for auto-paste)"), error: true)
      } else if let note {
        flash(note, error: true)
      } else {
        overlay.hide()
      }
    }
  }

  /// Claude Code, started early for the clean-up of what is being said.
  private let starter = ClaudeStarter()
  private var cleanupSetup: ClaudeLaunch? {
    claude.setup(model: settings.model, effort: settings.effort, prompt: settings.effectivePrompt)
  }

  private func cancel() {
    starter.release()
    // Esc while Help Me Write records: tell it, so its window goes too.
    if let sink = instructionSink {
      instructionSink = nil
      cancel()
      sink(.failure(StartError(errorDescription: nil)))
      return
    }
    locked = false
    if phase == .processing {  // esc while it is being processed: drop it, paste nothing
      processing?.cancel()
      processing = nil
      recorder.cancel()  // frees the recorder (and its audio file) for the next recording
      escKey.unregister()
      silencer.restore()
      phase = .idle
      overlay.hide()
      endTest()
      return
    }
    if starting {  // still getting ready: make begin() give up instead of starting to listen afterwards
      abortStart = true
      stopAfterStart = false
    }
    guard phase == .listening else { return }
    escKey.unregister()
    recorder.cancel()
    silencer.restore()
    phase = .idle
    overlay.hide()
    endTest()
  }

  /// A short message in the pill, for Help Me Write once its window has closed.
  func showNotice(_ text: String) { flash(text, error: true) }

  private func flash(_ text: String, error: Bool) {
    if let sink = instructionSink {
      instructionSink = nil
      return sink(.failure(StartError(errorDescription: text)))
    }
    overlay.state.mode = .message(text, error: error)
    overlay.show()
    hideTask?.cancel()
    hideTask = Task {
      try? await Task.sleep(nanoseconds: 2_800_000_000)
      if !Task.isCancelled { overlay.hide() }
    }
  }

  private func ensurePermissions(speech: Bool) async -> Bool {
    if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
      _ = await AVCaptureDevice.requestAccess(for: .audio)
    }
    guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
      flash(String(localized: "Allow Microphone for Kitbag in System Settings"), error: true)
      Self.openPrivacy("Privacy_Microphone")
      return false
    }
    guard speech else { return true }  // Whisper only needs the microphone
    if SFSpeechRecognizer.authorizationStatus() == .notDetermined {
      await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
        SFSpeechRecognizer.requestAuthorization { _ in c.resume() }
      }
    }
    guard SFSpeechRecognizer.authorizationStatus() == .authorized else {
      flash(String(localized: "Allow Speech Recognition for Kitbag in System Settings"), error: true)
      Self.openPrivacy("Privacy_SpeechRecognition")
      return false
    }
    return true
  }

  private static func openPrivacy(_ pane: String) {
    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") {
      NSWorkspace.shared.open(url)
    }
  }

  // MARK: Settings actions

  func openKeyboardSettings() {
    if let url = URL(string: "x-apple.systempreferences:com.apple.Keyboard-Settings.extension") {
      NSWorkspace.shared.open(url)
    }
  }

  func allowAutoPaste() {
    guide.begin { [weak self] in self?.refreshStatus() }
  }
}
