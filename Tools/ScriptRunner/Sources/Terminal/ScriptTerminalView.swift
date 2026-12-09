import AppKit

/// A terminal for one script run: draws a `TerminalScreen`, sends keys to the program behind a
/// `PTYProcess`, and supports scrollback, selecting and copying text, pasting, and dropped files.
final class ScriptTerminalView: NSView {
  var onExit: (@MainActor (Int32?) -> Void)?
  private(set) var hasExited = false
  let process = PTYProcess()
  private(set) var screen = TerminalScreen(cols: 80, rows: 24)

  private let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
  private lazy var boldFont = NSFont.monospacedSystemFont(ofSize: 12, weight: .semibold)
  private let cellWidth: CGFloat
  private let cellHeight: CGFloat
  private let padding: CGFloat = 2
  private let background = NSColor(white: 0.09, alpha: 1)
  private let foreground = NSColor(white: 0.92, alpha: 1)

  private var scrollOffset = 0  // lines scrolled back from the bottom
  private var lastOutput = Date.distantPast
  private var drawPending = false
  private var selection: (anchor: Pos, head: Pos)?
  private struct Pos: Comparable {
    var line: Int, col: Int
    static func < (a: Pos, b: Pos) -> Bool { (a.line, a.col) < (b.line, b.col) }
  }

  override init(frame: NSRect) {
    let size = ("M" as NSString).size(withAttributes: [.font: NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)])
    cellWidth = max(size.width.rounded(.up), 6)
    cellHeight = (size.height).rounded(.up)
    super.init(frame: frame)
    registerForDraggedTypes([.fileURL])
    wantsLayer = true
    screen.reply = { [weak self] in self?.process.send($0) }
    process.onData = { [weak self] bytes in self?.output(bytes) }
    resizeScreen()
  }

  required init?(coder: NSCoder) { fatalError() }

  override var acceptsFirstResponder: Bool { true }
  override var isFlipped: Bool { true }
  override var isOpaque: Bool { true }

  // MARK: Output and the program

  func feed(text: String) {
    screen.feed(text: text)
    changed()
  }

  /// What the terminal shows (scrollback and screen) as plain text.
  var text: String { screen.text }
  var cols: Int { screen.cols }

  func startProcess(executable: String, args: [String], environment: [String], currentDirectory: String?) {
    let ok = process.start(
      executable: executable, args: args, environment: environment, directory: currentDirectory,
      cols: screen.cols, rows: screen.rows)
    if ok { watchForExit() }
  }

  private func output(_ bytes: [UInt8]) {
    lastOutput = Date()
    screen.feed(bytes)
    if scrollOffset > 0 { scrollOffset = min(scrollOffset + screen.pushed, screen.scrollback.count) }
    screen.pushed = 0
    changed()
  }

  private func changed() {
    screen.pushed = 0
    guard !drawPending else { return }
    drawPending = true
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.016) { [weak self] in
      self?.drawPending = false
      self?.needsDisplay = true
    }
  }

  /// Watches for the program to end (and lets the last of its output arrive first).
  private func watchForExit() {
    Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] timer in
      MainActor.assumeIsolated {
        guard let self, !self.hasExited else { return timer.invalidate() }
        if let status = self.process.poll() {
          timer.invalidate()
          self.hasExited = true
          self.reportExit(status, since: Date())
        }
      }
    }
  }

  private func reportExit(_ status: Int32?, since: Date) {
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
      guard let self else { return }
      if Date().timeIntervalSince(self.lastOutput) < 0.1, Date().timeIntervalSince(since) < 1 {
        return self.reportExit(status, since: since)
      }
      MainActor.assumeIsolated { self.onExit?(status) }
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
    guard c != screen.cols || r != screen.rows else { return }
    screen.resize(cols: c, rows: r)
    screen.pushed = 0  // resize shuffles scrollback itself; those lines are not new output
    scrollOffset = min(scrollOffset, screen.scrollback.count)
    selection = nil
    process.resize(cols: c, rows: r)
    needsDisplay = true
  }

  // MARK: Drawing

  private static let ansi: [NSColor] = [
    (0, 0, 0), (205, 49, 49), (13, 188, 121), (229, 229, 16), (36, 114, 200), (188, 63, 188),
    (17, 168, 205), (204, 204, 204), (102, 102, 102), (241, 76, 76), (35, 209, 139), (245, 245, 67),
    (59, 142, 234), (214, 112, 214), (41, 184, 219), (255, 255, 255),
  ].map { NSColor(srgbRed: CGFloat($0.0) / 255, green: CGFloat($0.1) / 255, blue: CGFloat($0.2) / 255, alpha: 1) }

  private func color(_ c: TermColor, default fallback: NSColor) -> NSColor {
    switch c {
    case .none: return fallback
    case .rgb(let r, let g, let b): return NSColor(srgbRed: CGFloat(r) / 255, green: CGFloat(g) / 255, blue: CGFloat(b) / 255, alpha: 1)
    case .index(let i):
      if i < 16 { return Self.ansi[i] }
      if i >= 232 { let v = CGFloat(8 + (i - 232) * 10) / 255; return NSColor(srgbRed: v, green: v, blue: v, alpha: 1) }
      let n = i - 16
      func level(_ v: Int) -> CGFloat { v == 0 ? 0 : CGFloat(55 + v * 40) / 255 }
      return NSColor(srgbRed: level(n / 36), green: level((n / 6) % 6), blue: level(n % 6), alpha: 1)
    }
  }

  override func draw(_ dirty: NSRect) {
    background.setFill()
    bounds.fill()
    let firstLine = screen.scrollback.count - scrollOffset
    let sel = selection.map { ($0.anchor <= $0.head) ? ($0.anchor, $0.head) : ($0.head, $0.anchor) }
    for row in 0..<screen.rows {
      let index = firstLine + row
      guard index >= 0, index < screen.totalLines else { continue }
      let line = screen.line(index)
      let y = padding + CGFloat(row) * cellHeight
      for (col, cell) in line.enumerated() where col < screen.cols {
        let x = padding + CGFloat(col) * cellWidth
        var fg = color(cell.fg, default: foreground)
        var bg = color(cell.bg, default: background)
        if cell.flags & TermCell.inverse != 0 { swap(&fg, &bg) }
        let selected = sel.map { Pos(line: index, col: col) >= $0.0 && Pos(line: index, col: col) <= $0.1 } ?? false
        if selected { bg = NSColor.selectedTextBackgroundColor; fg = .white }
        if selected || cell.bg != .none || cell.flags & TermCell.inverse != 0 {
          bg.setFill()
          NSRect(x: x, y: y, width: cellWidth, height: cellHeight).fill()
        }
        guard !cell.spacer, cell.scalar != " ", cell.flags & TermCell.hidden == 0 else { continue }
        if cell.flags & TermCell.dim != 0 { fg = fg.withAlphaComponent(0.6) }
        let f = cell.flags & TermCell.bold != 0 ? boldFont : font
        String(Character(cell.scalar)).draw(at: NSPoint(x: x, y: y), withAttributes: [.font: f, .foregroundColor: fg])
        if cell.flags & (TermCell.underline | TermCell.strike) != 0 {
          fg.setFill()
          if cell.flags & TermCell.underline != 0 { NSRect(x: x, y: y + cellHeight - 1.5, width: cellWidth, height: 1).fill() }
          if cell.flags & TermCell.strike != 0 { NSRect(x: x, y: y + cellHeight / 2, width: cellWidth, height: 1).fill() }
        }
      }
    }
    drawCursor()
    drawScroller()
  }

  /// A thin marker on the right edge showing where in the output you are, while scrolled back.
  private func drawScroller() {
    guard scrollOffset > 0, screen.scrollback.count > 0 else { return }
    let total = CGFloat(screen.totalLines)
    let height = max(bounds.height * CGFloat(screen.rows) / total, 24)
    let top = (bounds.height - height) * CGFloat(screen.scrollback.count - scrollOffset) / CGFloat(screen.scrollback.count)
    NSColor.white.withAlphaComponent(0.3).setFill()
    NSBezierPath(roundedRect: NSRect(x: bounds.width - 6, y: top, width: 4, height: height), xRadius: 2, yRadius: 2).fill()
  }

  private func drawCursor() {
    guard screen.cursorVisible, scrollOffset == 0, !hasExited else { return }
    let rect = NSRect(
      x: padding + CGFloat(screen.cursorX) * cellWidth, y: padding + CGFloat(screen.cursorY) * cellHeight,
      width: cellWidth, height: cellHeight)
    NSColor.controlAccentColor.setFill()
    NSColor.controlAccentColor.setStroke()
    if window?.firstResponder === self && window?.isKeyWindow == true {
      NSBezierPath(rect: rect).fill()
      let cell = screen.lines[screen.cursorY][screen.cursorX]
      if cell.scalar != " " && !cell.spacer {
        String(Character(cell.scalar)).draw(at: rect.origin, withAttributes: [.font: font, .foregroundColor: background])
      }
    } else {
      NSBezierPath(rect: rect.insetBy(dx: 0.5, dy: 0.5)).stroke()
    }
  }

  override func becomeFirstResponder() -> Bool { needsDisplay = true; return true }
  override func resignFirstResponder() -> Bool { needsDisplay = true; return true }

  // MARK: Keys

  func send(txt: String) { send(Array(txt.utf8)) }

  func send(_ bytes: [UInt8]) {
    process.send(bytes)
  }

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

    // Page keys and Shift-Home/End move through the output instead of going to the program (which
    // gets them on the full-screen display of less, vim and the like).
    switch code {
    case 116 where flags.contains(.shift) || !screen.alternate:
      return scroll(by: max(screen.rows - 1, 1))
    case 121 where flags.contains(.shift) || !screen.alternate:
      return scroll(by: -max(screen.rows - 1, 1))
    case 115 where flags.contains(.shift): return scroll(toLine: 0)
    case 119 where flags.contains(.shift): return scroll(toLine: nil)
    default: break
    }

    if scrollOffset > 0 { scrollOffset = 0; needsDisplay = true }
    let app = screen.applicationCursorKeys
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
    scrollOffset = min(max(scrollOffset + lines, 0), screen.scrollback.count)
    needsDisplay = true
  }

  /// Shows the output from `line` at the top, or the bottom when nil.
  private func scroll(toLine line: Int?) {
    scrollOffset = line.map { max(screen.scrollback.count - $0, 0) } ?? 0
    scrollOffset = min(scrollOffset, screen.scrollback.count)
    needsDisplay = true
  }

  private var scrollRemainder: CGFloat = 0

  override func scrollWheel(with event: NSEvent) {
    // A trackpad sends many small movements: add them up so slow scrolling still moves.
    scrollRemainder += event.scrollingDeltaY / (event.hasPreciseScrollingDeltas ? cellHeight : 1)
    let lines = Int(scrollRemainder.rounded(.towardZero))
    guard lines != 0 else { return }
    scrollRemainder -= CGFloat(lines)
    if screen.alternate {
      // A full-screen program (less, vim) has no scrollback: the wheel becomes arrow keys, as in Terminal.
      let key = screen.applicationCursorKeys ? (lines > 0 ? "\u{1b}OA" : "\u{1b}OB") : (lines > 0 ? "\u{1b}[A" : "\u{1b}[B")
      send(txt: String(repeating: key, count: min(abs(lines), 10)))
      return
    }
    scroll(by: lines)
  }

  private func position(_ event: NSEvent) -> Pos {
    let p = convert(event.locationInWindow, from: nil)
    let row = min(max(Int((p.y - padding) / cellHeight), 0), screen.rows - 1)
    let col = min(max(Int((p.x - padding) / cellWidth), 0), screen.cols - 1)
    return Pos(line: screen.scrollback.count - scrollOffset + row, col: col)
  }

  override func mouseDown(with event: NSEvent) {
    window?.makeFirstResponder(self)
    let pos = position(event)
    switch event.clickCount {
    case 1:
      if event.modifierFlags.contains(.shift), let s = selection {
        selection = (s.anchor, pos)  // Shift-click stretches the selection
      } else {
        selection = (pos, pos)
      }
    case 2: selection = wordAround(pos)
    default:  // triple click: the whole line (all the rows of a wrapped one)
      var first = pos.line, last = pos.line
      while first > 0, screen.line(first - 1).contains(where: { $0.flags & TermCell.wrapped != 0 }) { first -= 1 }
      while last < screen.totalLines - 1, screen.line(last).contains(where: { $0.flags & TermCell.wrapped != 0 }) { last += 1 }
      selection = (Pos(line: first, col: 0), Pos(line: last, col: screen.cols - 1))
    }
    needsDisplay = true
  }

  override func mouseDragged(with event: NSEvent) {
    guard let s = selection else { return }
    selection = (s.anchor, position(event))
    // Dragging past the top or bottom edge keeps scrolling, so a long selection can be made in one drag.
    let y = convert(event.locationInWindow, from: nil).y
    autoScrollStep = y < 0 ? -1 : (y > bounds.height ? 1 : 0)
    if autoScrollStep != 0, autoScroller == nil {
      autoScroller = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
        MainActor.assumeIsolated {
          guard let self, self.autoScrollStep != 0, let sel = self.selection, let window = self.window else { return }
          self.scroll(by: -self.autoScrollStep * 2)
          let p = self.convert(window.mouseLocationOutsideOfEventStream, from: nil)
          let row = min(max(Int((p.y - self.padding) / self.cellHeight), 0), self.screen.rows - 1)
          let col = min(max(Int((p.x - self.padding) / self.cellWidth), 0), self.screen.cols - 1)
          self.selection = (sel.anchor, Pos(line: self.screen.scrollback.count - self.scrollOffset + row, col: col))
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

  private func wordAround(_ pos: Pos) -> (Pos, Pos) {
    let line = screen.line(pos.line)
    func isWord(_ c: TermCell) -> Bool { c.scalar != " " }
    guard pos.col < line.count, isWord(line[pos.col]) else { return (pos, pos) }
    var a = pos.col, b = pos.col
    while a > 0, isWord(line[a - 1]) { a -= 1 }
    while b < line.count - 1, isWord(line[b + 1]) { b += 1 }
    return (Pos(line: pos.line, col: a), Pos(line: pos.line, col: b))
  }

  // MARK: Edit menu actions

  private var selectedText: String {
    guard let s = selection else { return "" }
    let (a, b) = s.anchor <= s.head ? (s.anchor, s.head) : (s.head, s.anchor)
    guard a != b else { return "" }
    let first = max(a.line, 0), last = min(b.line, screen.totalLines - 1)
    guard first <= last else { return "" }  // the scrollback it pointed into may have been erased
    var rows: [[TermCell]] = []
    for i in first...last {
      let line = Array(screen.line(i).prefix(screen.cols))
      let from = i == a.line ? a.col : 0
      let to = i == b.line ? b.col : line.count - 1
      guard from <= to, from < line.count else { rows.append([]); continue }
      rows.append(Array(line[from...min(to, line.count - 1)]))
    }
    return TerminalScreen.join(rows)
  }

  @objc func copy(_ sender: Any?) {
    let t = selectedText
    guard !t.isEmpty else { return }
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(t, forType: .string)
  }

  @objc func paste(_ sender: Any?) {
    guard var t = NSPasteboard.general.string(forType: .string), !t.isEmpty else { return }
    t = t.replacingOccurrences(of: "\r\n", with: "\r").replacingOccurrences(of: "\n", with: "\r")
    if screen.bracketedPaste { t = "\u{1b}[200~" + t + "\u{1b}[201~" }
    send(txt: t)
  }

  override func selectAll(_ sender: Any?) {
    selection = (Pos(line: 0, col: 0), Pos(line: screen.totalLines - 1, col: screen.cols - 1))
    needsDisplay = true
  }

  // MARK: Dropped files

  override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation { .copy }

  override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
    let urls = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self]) as? [URL] ?? []
    guard !urls.isEmpty else { return false }
    var typed = urls.map { ScriptLaunch.escapedForTyping($0.path) }.joined(separator: " ")
    if screen.bracketedPaste { typed = "\u{1b}[200~" + typed + "\u{1b}[201~" }
    send(txt: typed)
    window?.makeFirstResponder(self)
    return true
  }
}
