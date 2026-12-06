import KitbagCore
import SwiftUI

/// The window: scripts on the left; the editor above the terminal on the right.
struct ScriptRunnerView: View {
  @ObservedObject var model: ScriptRunnerModel
  @ObservedObject var pin: ScriptWindowState

  var body: some View {
    HSplitView {
      sidebar
        .frame(minWidth: 180, idealWidth: 220, maxWidth: 360, maxHeight: .infinity)
      VStack(spacing: 0) {
        toolbar
        Divider()
        if let notice = model.notice {
          Label(notice, systemImage: "exclamationmark.triangle.fill")
            .font(.caption)
            .foregroundStyle(KitbagUI.danger)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
        }
        if let script = model.selected {
          VSplitView {
            editor(script)
              .frame(minHeight: 120, idealHeight: 340, maxHeight: .infinity)
            terminal
              .frame(minHeight: 120, idealHeight: 280, maxHeight: .infinity)
          }
        } else {
          emptyState
        }
      }
      .frame(minWidth: 460, maxWidth: .infinity, maxHeight: .infinity)
    }
    .frame(minWidth: 660, minHeight: 440)
  }

  // MARK: Sidebar

  private var sidebar: some View {
    VStack(spacing: 8) {
      TextField("Search scripts", text: $model.search)
        .textFieldStyle(.roundedBorder)
        .padding(.horizontal, 10)
        .padding(.top, 10)

      ScrollView {
        LazyVStack(spacing: 2) {
          ForEach(model.filtered) { row($0) }
        }
        .padding(.horizontal, 8)
      }
      .contentMargins(.trailing, 12, for: .scrollContent)  // keeps rows clear of the scroll bar

      Divider()
      HStack(spacing: 6) {
        Button {
          model.newScript()
        } label: {
          Label("New", systemImage: "plus")
        }
        .help("New script (⌘N)")
        Spacer()
        Button {
          model.refresh()
        } label: {
          Image(systemName: "arrow.clockwise")
        }
        .help("Reload the folder")
        Button {
          model.chooseFolder()
        } label: {
          Image(systemName: "folder")
        }
        .help("Scripts folder: \(model.folder.path). Click to change.")
      }
      .controlSize(.small)
      .padding(.horizontal, 10)

      Text((model.folder.path as NSString).abbreviatingWithTildeInPath)
        .font(.caption2)
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .truncationMode(.middle)
        .padding(.horizontal, 10)
        .padding(.bottom, 8)
    }
  }

  private func row(_ script: ScriptFile) -> some View {
    let selected = model.selected?.id == script.id
    return Button {
      model.select(script)
    } label: {
      HStack(spacing: 8) {
        Text(script.language == .python ? "PY" : "JS")
          .font(.system(size: 9, weight: .bold, design: .rounded))
          .foregroundStyle(script.language == .python ? Color.white : Color.black)
          .frame(width: 22, height: 18)
          .background(
            script.language == .python ? Color.blue : Color.yellow,
            in: RoundedRectangle(cornerRadius: 4, style: .continuous))
        VStack(alignment: .leading, spacing: 0) {
          Text(script.name).font(.callout).lineLimit(1).truncationMode(.middle)
          if !script.subfolder.isEmpty {
            Text(script.subfolder)
              .font(.caption2)
              .foregroundStyle(selected ? Color.white.opacity(0.75) : Color.secondary)
              .lineLimit(1)
          }
        }
        Spacer(minLength: 4)
        let running = model.runningCount(script)
        if running > 1 {
          Text("\(running)")
            .font(.caption2.weight(.semibold).monospacedDigit())
            .foregroundStyle(selected ? Color.white : KitbagUI.success)
        }
        if running > 0 {
          StatusDot(color: KitbagUI.success, active: true, size: 6)
            .accessibilityLabel("Running")
        }
      }
      .padding(.horizontal, 7)
      .padding(.vertical, 5)
      .foregroundStyle(selected ? Color.white : Color.primary)
      .background(
        selected ? Color.accentColor : .clear,
        in: RoundedRectangle(cornerRadius: 7, style: .continuous)
      )
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .contextMenu {
      Button("Rename…") { model.rename(script) }
      Button("Show in Finder") {
        model.select(script)
        model.revealInFinder()
      }
      Divider()
      Button("Move to Trash…", role: .destructive) { model.delete(script) }
    }
  }

  // MARK: Toolbar

  private var toolbar: some View {
    HStack(spacing: 10) {
      Text(model.selected?.name ?? "")
        .font(.callout.weight(.semibold))
        .lineLimit(1)
        .truncationMode(.middle)
      if let script = model.selected {
        TextField(
          "Arguments (optional)",
          text: Binding(
            get: { model.arguments(for: script.id) },
            set: { model.setArguments($0, for: script.id) })
        )
        .textFieldStyle(.roundedBorder)
        .font(.system(size: 11.5, design: .monospaced))
        .frame(maxWidth: 260)
        .onSubmit { model.run() }
      }
      Spacer(minLength: 0)
      if model.session?.running == true {
        Button {
          model.stopSelected()
        } label: {
          Label("Stop", systemImage: "stop.fill")
        }
        .tint(KitbagUI.danger)
        .buttonStyle(.borderedProminent)
        .help("Stop the script (⌘.)")
      } else {
        Button {
          model.run()
        } label: {
          Label("Run", systemImage: "play.fill")
        }
        .buttonStyle(.borderedProminent)
        .disabled(model.selected == nil)
        .help("Save and run (⌘R)")
      }
      if model.session != nil {
        Button {
          model.runInNewTab()
        } label: {
          Label("Run in New Tab", systemImage: "plus.rectangle.on.rectangle")
        }
        .help("Run another copy in its own terminal tab (⌘T)")
        .fixedSize()  // in a narrow window the name and arguments give way, not the button
      }
      Button {
        pin.pinned.toggle()
      } label: {
        Image(systemName: pin.pinned ? "pin.fill" : "pin")
      }
      .help(pin.pinned ? "Pinned on top. Click to unpin" : "Pin on top")
    }
    .padding(.horizontal, 12)
    .padding(.vertical, 8)
  }

  // MARK: Editor and terminal

  @ViewBuilder private func editor(_ script: ScriptFile) -> some View {
    if let error = model.loadError {
      Text(error)
        .font(.callout)
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    } else {
      CodeEditor(
        initialText: model.text, language: script.language, editable: true,
        onChange: { model.edit($0) }
      )
      .id(model.revision)  // another file gets a fresh editor and undo history
    }
  }

  private var terminal: some View {
    VStack(spacing: 0) {
      if !model.currentTabs.sessions.isEmpty { tabBar }
      terminalScreen
    }
    .background(Color(white: 0.09))
  }

  private var tabBar: some View {
    let tabs = model.currentTabs
    return ScrollView(.horizontal, showsIndicators: false) {
      HStack(spacing: 4) {
        ForEach(Array(tabs.sessions.enumerated()), id: \.element.id) { index, session in
          tab(session, index: index, selected: index == tabs.selected)
        }
        Button {
          model.runInNewTab()
        } label: {
          Image(systemName: "plus")
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(Color.white.opacity(0.7))
            .frame(width: 24, height: 22)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Run in a new tab (⌘T)")
        .accessibilityLabel("Run in New Tab")
      }
      .padding(.horizontal, 8)
      .padding(.vertical, 5)
    }
    .background(Color.white.opacity(0.05))
  }

  private func tab(_ session: RunSession, index: Int, selected: Bool) -> some View {
    HStack(spacing: 2) {
      Button {
        model.selectTab(index)
      } label: {
        HStack(spacing: 6) {
          Circle()
            .fill(color(session))
            .frame(width: 6, height: 6)
          Text("Run \(session.number)")
            .font(.system(size: 11.5, weight: selected ? .semibold : .regular))
        }
        .padding(.leading, 9)
        .frame(height: 22)
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .help(session.running ? "Running" : session.outcome?.summary ?? "")
      Button {
        model.closeTab(session)
      } label: {
        Image(systemName: "xmark")
          .font(.system(size: 8, weight: .bold))
          .frame(width: 20, height: 22)
          .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .opacity(0.65)
      .help("Close tab")
      .accessibilityLabel("Close Run \(session.number)")
    }
    .foregroundStyle(Color.white.opacity(selected ? 0.95 : 0.65))
    .background(
      Color.white.opacity(selected ? 0.16 : 0.04),
      in: RoundedRectangle(cornerRadius: 6, style: .continuous))
  }

  /// Green while running; then grey if it succeeded and orange if it didn't.
  private func color(_ session: RunSession) -> Color {
    if !session.finished { return KitbagUI.success }
    return session.outcome?.succeeded == true ? Color.white.opacity(0.35) : KitbagUI.warning
  }

  private var terminalScreen: some View {
    ZStack {
      Color(white: 0.09)
      if let session = model.session {
        TerminalHost(session: session)
          .id(ObjectIdentifier(session))
          .padding(.leading, 8)
          .padding(.vertical, 6)
      } else {
        Text("Press Run (⌘R) to start the script. Type here to answer its questions.")
          .font(.system(size: 11.5, design: .monospaced))
          .foregroundStyle(Color.white.opacity(0.45))
          .multilineTextAlignment(.center)
          .padding()
      }
    }
  }

  private var emptyState: some View {
    VStack(spacing: 10) {
      Image(systemName: "terminal")
        .font(.system(size: 30, weight: .light))
        .foregroundStyle(.tertiary)
      Text("No scripts yet").font(.callout.weight(.semibold))
      Text("Choose the folder where you keep your Python and JavaScript files, or create a new one.")
        .font(.caption)
        .foregroundStyle(.secondary)
        .multilineTextAlignment(.center)
        .frame(maxWidth: 300)
      HStack {
        Button("Choose Folder…") { model.chooseFolder() }
          .buttonStyle(.borderedProminent)
        Button("New Script…") { model.newScript() }
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
  }
}

/// Shows a run's terminal, then starts its script and gives it the keyboard.
private struct TerminalHost: NSViewRepresentable {
  let session: RunSession

  func makeNSView(context: Context) -> TerminalContainer {
    TerminalContainer(session: session)
  }

  func updateNSView(_ view: TerminalContainer, context: Context) {}
}

/// Holds a terminal and sizes it only once this view has a real size. A new view starts out empty,
/// and a terminal squeezed to nothing rewraps its text into a couple of columns and loses most of it.
final class TerminalContainer: NSView {
  private let session: RunSession
  private var shown = false

  init(session: RunSession) {
    self.session = session
    super.init(frame: .zero)
    session.terminal.removeFromSuperview()
    addSubview(session.terminal)
  }

  required init?(coder: NSCoder) { fatalError() }

  override func setFrameSize(_ newSize: NSSize) {
    super.setFrameSize(newSize)
    fit()
  }

  override func layout() {
    super.layout()
    fit()
  }

  private func fit() {
    let terminal = session.terminal
    // Another container may have taken the terminal since.
    guard terminal.superview === self, bounds.width >= 100, bounds.height >= 40 else { return }
    if terminal.frame != bounds { terminal.frame = bounds }
    guard !shown else { return }
    shown = true
    // Not during layout. The script starts here, so it sees the real number of columns.
    DispatchQueue.main.async { [session] in
      session.startIfNeeded()
      if session.running { terminal.window?.makeFirstResponder(terminal) }
    }
  }
}
