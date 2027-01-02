import AppKit
import KitbagCore

/// A terminal for one script run: draws what Rust's `Terminal` (Rust/core/src/terminal.rs) holds, sends
/// it keys, and supports scrollback, selecting and copying text, pasting, and dropped files.
final class ScriptTerminalView: NSView {
  var onExit: (@MainActor (ScriptOutcome) -> Void)?
  private(set) var hasExited = false
  let terminal: Terminal

  /// What the terminal tells, from its own thread.
  private final class Host: TerminalHost, @unchecked Sendable {
    @MainActor weak var view: ScriptTerminalView?
    private func onMain(_ work: @escaping @MainActor (ScriptTerminalView) -> Void) {
      DispatchQueue.main.async { MainActor.assumeIsolated { if let view = self.view { work(view) } } }
    }
    func changed() { onMain { $0.changed() } }
    func ended(outcome: ScriptOutcome) {
      onMain {
        $0.hasExited = true
        $0.onExit?(outcome)
      }
    }
  }

  private let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
  private lazy var boldFont = NSFont.monospacedSystemFont(ofSize: 12, weight: .semibold)
  private let cellWidth: CGFloat
  private let cellHeight: CGFloat
  private let padding: CGFloat = 2
  private let background = NSColor(white: 0.09, alpha: 1)
  private let foreground = NSColor(white: 0.92, alpha: 1)

  private var drawPending = false
  private var selection: TerminalSelection?

  override init(frame: NSRect) {
    let size = ("M" as NSString).size(withAttributes: [.font: NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)])
    cellWidth = max(size.width.rounded(.up), 6)
    cellHeight = (size.height).rounded(.up)
    let host = Host()
    terminal = Terminal(cols: 80, rows: 24, host: host)
    super.init(frame: frame)
    host.view = self
    registerForDraggedTypes([.fileURL])
    wantsLayer = true
    resizeScreen()
  }

  required init?(coder: NSCoder) { fatalError() }

  override var acceptsFirstResponder: Bool { true }
  override var isFlipped: Bool { true }
  override var isOpaque: Bool { true }

  // MARK: Output and the program

  func feed(text: String) { terminal.show(text: text) }

  /// What the terminal shows (scrollback and screen) as plain text.
  var text: String { terminal.text() }
  var cols: Int { Int(terminal.info().cols) }

  private func changed() {
    guard !drawPending else { return }
    drawPending = true
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.016) { [weak self] in
      self?.drawPending = false
      self?.needsDisplay = true
    }
  }

  // MARK: Size

  override func setFrameSize(_ newSize: NSSize) {
    super.setFrameSize(newSize)
    resizeScreen()
  }

  private func resizeScreen() {
    let c = max(Int((bounds.width - padding * 2) / cellWidth), 2)
    let r = max(Int((bounds.height - padding * 2) / cellHeight), 1)
    guard terminal.resize(cols: UInt32(c), rows: UInt32(r)) else { return }
    selection = nil
    needsDisplay = true
  }

  // MARK: Drawing

  private enum Style {
    static let bold: UInt8 = 1, dim: UInt8 = 2, underline: UInt8 = 8, inverse: UInt8 = 16
    static let strike: UInt8 = 32, hidden: UInt8 = 64
  }

  private func color(_ c: UInt32?, default fallback: NSColor) -> NSColor {
    guard let c else { return fallback }
    func part(_ shift: UInt32) -> CGFloat { CGFloat((c >> shift) & 255) / 255 }
    return NSColor(srgbRed: part(16), green: part(8), blue: part(0), alpha: 1)
  }

  override func draw(_ dirty: NSRect) {
    background.setFill()
    bounds.fill()
    let frame = terminal.frame(selection: selection)
    for run in frame.runs { draw(run) }
    if let cursor = frame.cursor, !hasExited { draw(cursor) }
    drawScroller(frame.info)
  }

  private func draw(_ run: TerminalRun) {
    func has(_ style: UInt8) -> Bool { run.style & style != 0 }
    var fg = color(run.foreground, default: foreground)
    var bg = color(run.background, default: background)
    if has(Style.inverse) { swap(&fg, &bg) }
    if run.selected { (fg, bg) = (.white, .selectedTextBackgroundColor) }
    let characters = run.text.unicodeScalars
    let step = cellWidth * (run.wide ? 2 : 1)
    var cell = NSRect(
      x: padding + CGFloat(run.col) * cellWidth, y: padding + CGFloat(run.row) * cellHeight, width: step, height: cellHeight)
    let whole = NSRect(x: cell.minX, y: cell.minY, width: step * CGFloat(characters.count), height: cellHeight)
    if run.selected || run.background != nil || has(Style.inverse) {
      bg.setFill()
      whole.fill()
    }
    guard !has(Style.hidden) else { return }
    if has(Style.dim) { fg = fg.withAlphaComponent(0.6) }
    let look: [NSAttributedString.Key: Any] = [.font: has(Style.bold) ? boldFont : font, .foregroundColor: fg]
    for c in characters {  // one by one, so every character stays in its column
      if c != " " { String(Character(c)).draw(at: cell.origin, withAttributes: look) }
      cell.origin.x += step
    }
    fg.setFill()
    if has(Style.underline) { NSRect(x: whole.minX, y: whole.maxY - 1.5, width: whole.width, height: 1).fill() }
    if has(Style.strike) { NSRect(x: whole.minX, y: whole.midY, width: whole.width, height: 1).fill() }
  }

  /// A thin marker on the right edge showing where in the output you are, while scrolled back.
  private func drawScroller(_ info: TerminalInfo) {
    guard info.back > 0, info.above > 0 else { return }
    let height = max(bounds.height * CGFloat(info.rows) / CGFloat(info.above + info.rows), 24)
    let top = (bounds.height - height) * CGFloat(info.above - info.back) / CGFloat(info.above)
    NSColor.white.withAlphaComponent(0.3).setFill()
    NSBezierPath(roundedRect: NSRect(x: bounds.width - 6, y: top, width: 4, height: height), xRadius: 2, yRadius: 2).fill()
  }

  private func draw(_ cursor: TerminalCursor) {
    let rect = NSRect(
      x: padding + CGFloat(cursor.col) * cellWidth, y: padding + CGFloat(cursor.row) * cellHeight,
      width: cellWidth, height: cellHeight)
    NSColor.controlAccentColor.setFill()
    NSColor.controlAccentColor.setStroke()
    if window?.firstResponder === self && window?.isKeyWindow == true {
      NSBezierPath(rect: rect).fill()
      cursor.text.draw(at: rect.origin, withAttributes: [.font: font, .foregroundColor: background])
    } else {
      NSBezierPath(rect: rect.insetBy(dx: 0.5, dy: 0.5)).stroke()
    }
  }

  override func becomeFirstResponder() -> Bool { needsDisplay = true; return true }
  override func resignFirstResponder() -> Bool { needsDisplay = true; return true }

  // MARK: Keys

  func send(txt: String) { terminal.send(text: txt) }

  override func keyDown(with event: NSEvent) {
    let flags = event.modifierFlags.intersection([.shift, .control, .option, .command])
    let code = Int(event.keyCode)
    let esc = "\u{1b}"

    // Command: move around the output, or edit the line the way Terminal does. Other Command
    // shortcuts (Copy, Paste, ...) belong to the window and must not type into the script.
    if flags.contains(.command) {
      switch code {
      case 126: scroll(toLine: 0)  // ⌘↑: the start of the output
      case 125: scroll(toLine: nil)  // ⌘↓: back to the bottom
      case 123: send(txt: "\u{01}")  // ⌘←: start of the line
      case 124: send(txt: "\u{05}")  // ⌘→: end of the line
      case 51: send(txt: "\u{15}")  // ⌘⌫: clear the line
      default: break
      }
      return
    }

    let info = terminal.info()
    let page = max(Int(info.rows) - 1, 1)
    // Page keys and Shift-Home/End move through the output instead of going to the program (which
    // gets them on the full-screen display of less, vim and the like).
    switch code {
    case 116 where flags.contains(.shift) || !info.alternate: return scroll(by: page)
    case 121 where flags.contains(.shift) || !info.alternate: return scroll(by: -page)
    case 115 where flags.contains(.shift): return scroll(toLine: 0)
    case 119 where flags.contains(.shift): return scroll(toLine: nil)
    default: break
    }

    if info.back > 0 { scroll(toLine: nil) }
    let app = info.applicationKeys
    // xterm's modifier number: 1 + Shift(1) + Option(2) + Control(4).
    let modifier = 1 + (flags.contains(.shift) ? 1 : 0) + (flags.contains(.option) ? 2 : 0) + (flags.contains(.control) ? 4 : 0)
    func arrow(_ letter: String) -> String {
      if modifier == 1 { return app ? "\(esc)O\(letter)" : "\(esc)[\(letter)" }
      if flags == .option, letter == "C" { return "\(esc)f" }  // Option→ : a word forward
      if flags == .option, letter == "D" { return "\(esc)b" }  // Option← : a word back
      return "\(esc)[1;\(modifier)\(letter)"
    }
    func tilde(_ n: Int) -> String { modifier == 1 ? "\(esc)[\(n)~" : "\(esc)[\(n);\(modifier)~" }
    let functionKeys: [Int: String] = [
      122: "\(esc)OP", 120: "\(esc)OQ", 99: "\(esc)OR", 118: "\(esc)OS", 96: "\(esc)[15~", 97: "\(esc)[17~",
      98: "\(esc)[18~", 100: "\(esc)[19~", 101: "\(esc)[20~", 109: "\(esc)[21~", 103: "\(esc)[23~", 111: "\(esc)[24~",
    ]
    var out: String?
    switch code {
    case 126: out = arrow("A")
    case 125: out = arrow("B")
    case 124: out = arrow("C")
    case 123: out = arrow("D")
    case 115: out = modifier == 1 ? "\(esc)[H" : "\(esc)[1;\(modifier)H"
    case 119: out = modifier == 1 ? "\(esc)[F" : "\(esc)[1;\(modifier)F"
    case 116: out = tilde(5)
    case 121: out = tilde(6)
    case 117: out = tilde(3)
    case 51: out = flags.contains(.option) ? "\(esc)\u{7f}" : "\u{7f}"  // Option⌫ deletes a word
    case 36, 76: out = "\r"
    case 48: out = flags.contains(.shift) ? "\(esc)[Z" : "\t"
    case 53: out = esc
    default:
      if let f = functionKeys[code] { out = f; break }
      guard var chars = event.characters, !chars.isEmpty else { return }
      if flags.contains(.option), !flags.contains(.control), let base = event.charactersIgnoringModifiers {
        chars = esc + base  // Option as Meta, as most terminals do
      }
      out = chars
    }
    if let out { send(txt: out) }
  }

  // MARK: Mouse and scrolling

  /// Moves the view `lines` back into the output (negative: towards the bottom).
  private func scroll(by lines: Int) {
    terminal.scrollBy(lines: Int32(clamping: lines))
    needsDisplay = true
  }

  /// Shows the output from `line` at the top, or the bottom when nil.
  private func scroll(toLine line: Int?) {
    let info = terminal.info()
    scroll(by: (line.map { max(Int(info.above) - $0, 0) } ?? 0) - Int(info.back))
  }

  private var scrollRemainder: CGFloat = 0

  override func scrollWheel(with event: NSEvent) {
    // A trackpad sends many small movements: add them up so slow scrolling still moves.
    scrollRemainder += event.scrollingDeltaY / (event.hasPreciseScrollingDeltas ? cellHeight : 1)
    let lines = Int(scrollRemainder.rounded(.towardZero))
    guard lines != 0 else { return }
    scrollRemainder -= CGFloat(lines)
    let info = terminal.info()
    if info.alternate {
      // A full-screen program (less, vim) has no scrollback: the wheel becomes arrow keys, as in Terminal.
      let key = info.applicationKeys ? (lines > 0 ? "\u{1b}OA" : "\u{1b}OB") : (lines > 0 ? "\u{1b}[A" : "\u{1b}[B")
      send(txt: String(repeating: key, count: min(abs(lines), 10)))
      return
    }
    scroll(by: lines)
  }

  /// The cell at a point in the window, or the nearest one.
  private func place(_ point: NSPoint) -> TerminalPlace {
    let p = convert(point, from: nil)
    let info = terminal.info()
    func cell(_ v: CGFloat, _ count: UInt32) -> UInt32 { UInt32(min(max(v, 0), CGFloat(count - 1))) }
    return TerminalPlace(
      line: info.above - info.back + cell((p.y - padding) / cellHeight, info.rows),
      col: cell((p.x - padding) / cellWidth, info.cols))
  }

  override func mouseDown(with event: NSEvent) {
    window?.makeFirstResponder(self)
    let here = place(event.locationInWindow)
    switch event.clickCount {
    case 1:  // Shift-click stretches the selection
      let anchor = event.modifierFlags.contains(.shift) ? selection?.anchor : nil
      selection = TerminalSelection(anchor: anchor ?? here, head: here)
    case 2: selection = terminal.selectWord(at: here)
    default: selection = terminal.selectLine(line: here.line)
    }
    needsDisplay = true
  }

  override func mouseDragged(with event: NSEvent) {
    guard selection != nil else { return }
    selection?.head = place(event.locationInWindow)
    // Dragging past the top or bottom edge keeps scrolling, so a long selection can be made in one drag.
    let y = convert(event.locationInWindow, from: nil).y
    autoScrollStep = y < 0 ? -1 : (y > bounds.height ? 1 : 0)
    if autoScrollStep != 0, autoScroller == nil {
      autoScroller = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
        MainActor.assumeIsolated {
          guard let self, self.autoScrollStep != 0, let window = self.window else { return }
          self.scroll(by: -self.autoScrollStep * 2)
          self.selection?.head = self.place(window.mouseLocationOutsideOfEventStream)
        }
      }
    }
    needsDisplay = true
  }

  override func mouseUp(with event: NSEvent) {
    autoScrollStep = 0
    autoScroller?.invalidate()
    autoScroller = nil
  }

  private var autoScrollStep = 0
  private var autoScroller: Timer?

  override func menu(for event: NSEvent) -> NSMenu? {
    let menu = NSMenu()
    let copyItem = menu.addItem(withTitle: String(localized: "Copy"), action: #selector(copy(_:)), keyEquivalent: "")
    copyItem.isEnabled = !selectedText.isEmpty
    menu.addItem(withTitle: String(localized: "Paste"), action: #selector(paste(_:)), keyEquivalent: "")
    menu.addItem(withTitle: String(localized: "Select All"), action: #selector(selectAll(_:)), keyEquivalent: "")
    menu.items.forEach { $0.target = self }
    return menu
  }

  // MARK: Edit menu actions

  private var selectedText: String { selection.map { terminal.selectedText(selection: $0) } ?? "" }

  @objc func copy(_ sender: Any?) {
    let t = selectedText
    guard !t.isEmpty else { return }
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(t, forType: .string)
  }

  @objc func paste(_ sender: Any?) {
    guard let t = NSPasteboard.general.string(forType: .string), !t.isEmpty else { return }
    terminal.paste(text: t)
  }

  override func selectAll(_ sender: Any?) {
    selection = terminal.selectAll()
    needsDisplay = true
  }

  // MARK: Dropped files

  override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation { .copy }

  override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
    let urls = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self]) as? [URL] ?? []
    guard !urls.isEmpty else { return false }
    terminal.pasteFiles(paths: urls.map(\.path))
    window?.makeFirstResponder(self)
    return true
  }
}
