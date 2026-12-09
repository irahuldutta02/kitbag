import Foundation

/// A colour in a terminal cell: the default, one of the 256 palette entries, or true colour.
enum TermColor: Equatable {
  case none
  case index(Int)
  case rgb(UInt8, UInt8, UInt8)
}

struct TermCell: Equatable {
  static let bold: UInt8 = 1, dim: UInt8 = 2, italic: UInt8 = 4, underline: UInt8 = 8
  static let inverse: UInt8 = 16, strike: UInt8 = 32, hidden: UInt8 = 64
  /// On the last cell of a row whose text goes on in the next row (a long line the terminal wrapped).
  static let wrapped: UInt8 = 128
  var scalar: Unicode.Scalar = " "
  var fg: TermColor = .none
  var bg: TermColor = .none
  var flags: UInt8 = 0
  /// The right half of a double-width character: drawn as part of the cell before it.
  var spacer = false
}

/// The lines that have scrolled off the top. Dropping the oldest is cheap (a start index that is
/// compacted now and then), so a program printing without end doesn't slow down once the limit is reached.
struct LineBuffer {
  private var storage: [[TermCell]] = []
  private var head = 0

  var count: Int { storage.count - head }
  var isEmpty: Bool { count == 0 }
  var indices: Range<Int> { 0..<count }

  subscript(_ i: Int) -> [TermCell] {
    get { storage[head + i] }
    set { storage[head + i] = newValue }
  }

  mutating func append(_ line: [TermCell], limit: Int) {
    storage.append(line)
    if count > limit { head += count - limit }
    if head > 4096, head > storage.count / 2 {
      storage.removeFirst(head)
      head = 0
    }
  }

  mutating func removeLast() -> [TermCell] { storage.removeLast() }

  mutating func removeAll() {
    storage.removeAll()
    head = 0
  }

  var all: ArraySlice<[TermCell]> { storage[head...] }
}

/// The text of a terminal: a grid of cells with scrollback, driven by the bytes a program prints.
/// It understands the usual escape sequences (colours, cursor movement, erasing, scrolling regions,
/// the alternate screen), which covers scripts, prompts, progress bars and most command-line tools.
final class TerminalScreen {
  private(set) var cols: Int
  private(set) var rows: Int
  private(set) var lines: [[TermCell]]
  private(set) var scrollback = LineBuffer()
  /// How many lines of earlier output are kept to scroll back to.
  let scrollbackLimit = 30_000
  /// Lines that moved into the scrollback since this was last read; lets a scrolled-back view stay put.
  var pushed = 0

  private(set) var cursorX = 0
  private(set) var cursorY = 0
  private(set) var cursorVisible = true
  private(set) var applicationCursorKeys = false
  private(set) var bracketedPaste = false
  private(set) var alternate = false
  /// Bytes the program asked the terminal to answer (cursor position reports and the like).
  var reply: (([UInt8]) -> Void)?

  private var wrapPending = false
  private var autoWrap = true
  private var pen = TermCell()
  private var top = 0
  private var bottom: Int
  private var saved: (x: Int, y: Int, pen: TermCell)?
  private var savedMain: (lines: [[TermCell]], x: Int, y: Int)?

  private enum State { case ground, escape, csi, osc, oscEscape, skip }
  private var state = State.ground
  private var params: [Int] = []
  private var current: Int?
  private var marker: UInt8 = 0
  private var utf8: [UInt8] = []
  private var utf8Needed = 0

  init(cols: Int, rows: Int) {
    self.cols = max(cols, 2)
    self.rows = max(rows, 1)
    lines = Array(repeating: Array(repeating: TermCell(), count: max(cols, 2)), count: max(rows, 1))
    bottom = max(rows, 1) - 1
  }

  // MARK: Reading

  /// Everything printed so far as plain text, scrollback first.
  var text: String {
    var all = Array(scrollback.all) + lines
    while let last = all.last, last.allSatisfy({ $0.scalar == " " }) { all.removeLast() }
    return Self.join(all)
  }

  /// Rows as text. A row the terminal wrapped is joined to the next one, so a long line copies as one line.
  static func join(_ rows: [[TermCell]]) -> String {
    var out = ""
    for (i, row) in rows.enumerated() {
      let wrapped = row.contains { $0.flags & TermCell.wrapped != 0 }
      if wrapped {
        var s = String.UnicodeScalarView()
        for c in row where !c.spacer { s.append(c.scalar) }
        out += String(s)
      } else {
        out += string(row)
        if i < rows.count - 1 { out += "\n" }
      }
    }
    return out
  }

  static func string(_ line: [TermCell]) -> String {
    var s = String.UnicodeScalarView()
    for c in line where !c.spacer { s.append(c.scalar) }
    var out = String(s)
    while out.hasSuffix(" ") { out.removeLast() }
    return out
  }

  var totalLines: Int { scrollback.count + rows }

  /// A line by its position in scrollback followed by the screen.
  func line(_ index: Int) -> [TermCell] {
    index < scrollback.count ? scrollback[index] : lines[index - scrollback.count]
  }

  // MARK: Size

  func resize(cols newCols: Int, rows newRows: Int) {
    let c = max(newCols, 2), r = max(newRows, 1)
    guard c != cols || r != rows else { return }
    for i in lines.indices { fit(&lines[i], to: c) }
    let blank = Array(repeating: TermCell(), count: c)
    if r < rows {
      // Lines that no longer fit move up into the scrollback (not on the alternate screen).
      while lines.count > r {
        if cursorY > r - 1 {
          let line = lines.removeFirst()
          if !alternate { push(line) }
          cursorY -= 1
        } else {
          lines.removeLast()
        }
      }
    } else if r > rows {
      var add = r - rows
      while add > 0 {
        if !scrollback.isEmpty && !alternate {
          var restored = scrollback.removeLast()
          fit(&restored, to: c)
          lines.insert(restored, at: 0)
          cursorY += 1
        } else {
          lines.append(blank)
        }
        add -= 1
      }
    }
    cols = c
    rows = r
    top = 0
    bottom = r - 1
    cursorX = min(cursorX, c - 1)
    cursorY = min(max(cursorY, 0), r - 1)
    wrapPending = false
  }

  private func fit(_ line: inout [TermCell], to width: Int) {
    // A line is never cut when the window gets narrower: what is past the edge is kept (and not
    // drawn), so making the window wide again, or full screen and back, loses no text.
    if line.count < width { line += Array(repeating: TermCell(), count: width - line.count) }
  }

  // MARK: Feeding

  func feed(_ bytes: [UInt8]) {
    for b in bytes { step(b) }
  }

  func feed(text: String) { feed(Array(text.utf8)) }

  private func step(_ b: UInt8) {
    switch state {
    case .ground: ground(b)
    case .escape: escape(b)
    case .csi: csi(b)
    case .osc:
      if b == 0x07 { state = .ground } else if b == 0x1B { state = .oscEscape }
    case .oscEscape: state = b == 0x5C ? .ground : .osc
    case .skip: state = .ground
    }
  }

  private func ground(_ b: UInt8) {
    if utf8Needed > 0 {
      if b & 0xC0 == 0x80 {
        utf8.append(b)
        utf8Needed -= 1
        if utf8Needed == 0 {
          if let s = String(bytes: utf8, encoding: .utf8)?.unicodeScalars.first { put(s) }
          utf8 = []
        }
        return
      }
      utf8 = []
      utf8Needed = 0
    }
    switch b {
    case 0x1B: state = .escape
    case 0x0D: cursorX = 0; wrapPending = false
    case 0x0A, 0x0B, 0x0C: lineFeed()
    case 0x08: if cursorX > 0 { cursorX -= 1 }; wrapPending = false
    case 0x09: cursorX = min(((cursorX / 8) + 1) * 8, cols - 1); wrapPending = false
    case 0x07, 0x00..<0x20, 0x7F: break
    case 0x20..<0x7F: put(Unicode.Scalar(b))
    case 0xC0..<0xE0: utf8 = [b]; utf8Needed = 1
    case 0xE0..<0xF0: utf8 = [b]; utf8Needed = 2
    case 0xF0..<0xF8: utf8 = [b]; utf8Needed = 3
    default: break
    }
  }

  private func escape(_ b: UInt8) {
    state = .ground
    switch b {
    case UInt8(ascii: "["):
      state = .csi
      params = []
      current = nil
      marker = 0
    case UInt8(ascii: "]"): state = .osc
    case UInt8(ascii: "("), UInt8(ascii: ")"), UInt8(ascii: "*"), UInt8(ascii: "+"), UInt8(ascii: "#"): state = .skip
    case UInt8(ascii: "7"): saved = (cursorX, cursorY, pen)
    case UInt8(ascii: "8"):
      if let s = saved { cursorX = min(s.x, cols - 1); cursorY = min(s.y, rows - 1); pen = s.pen }
      wrapPending = false
    case UInt8(ascii: "M"): reverseIndex()
    case UInt8(ascii: "D"): lineFeed()
    case UInt8(ascii: "E"): cursorX = 0; lineFeed()
    case UInt8(ascii: "c"): reset()
    default: break
    }
  }

  private func csi(_ b: UInt8) {
    switch b {
    case UInt8(ascii: "0")...UInt8(ascii: "9"):
      current = (current ?? 0) * 10 + Int(b - 48)
      if let c = current, c > 100_000 { current = 100_000 }
    case UInt8(ascii: ";"), UInt8(ascii: ":"):
      params.append(current ?? 0)
      current = nil
    case UInt8(ascii: "?"), UInt8(ascii: ">"), UInt8(ascii: "<"), UInt8(ascii: "="): marker = b
    case 0x20...0x2F: break  // intermediate bytes
    case 0x40...0x7E:
      if current != nil || !params.isEmpty { params.append(current ?? 0) }
      dispatch(b)
      state = .ground
    case 0x1B: state = .escape
    default: break
    }
  }

  private func p(_ i: Int, _ fallback: Int = 1) -> Int {
    guard i < params.count, params[i] != 0 else { return fallback }
    return params[i]
  }

  private func dispatch(_ final: UInt8) {
    let ch = Character(Unicode.Scalar(final))
    if marker == UInt8(ascii: "?") {
      if ch == "h" || ch == "l" { for n in params { mode(n, on: ch == "h") } }
      return
    }
    if marker != 0 {
      if ch == "c" { reply?(Array("\u{1b}[>0;0;0c".utf8)) }
      return
    }
    switch ch {
    case "A": move(dx: 0, dy: -p(0))
    case "B", "e": move(dx: 0, dy: p(0))
    case "C", "a": move(dx: p(0), dy: 0)
    case "D": move(dx: -p(0), dy: 0)
    case "E": cursorX = 0; move(dx: 0, dy: p(0))
    case "F": cursorX = 0; move(dx: 0, dy: -p(0))
    case "G", "`": cursorX = min(p(0) - 1, cols - 1); wrapPending = false
    case "H", "f": place(row: p(0) - 1, col: p(1) - 1)
    case "d": cursorY = min(max(p(0) - 1, 0), rows - 1); wrapPending = false
    case "J": eraseDisplay(params.first ?? 0)
    case "K": eraseLine(params.first ?? 0)
    case "L": insertLines(p(0))
    case "M": deleteLines(p(0))
    case "@": insertChars(p(0))
    case "P": deleteChars(p(0))
    case "X": eraseChars(p(0))
    case "S": for _ in 0..<p(0) { scrollUp() }
    case "T": for _ in 0..<p(0) { scrollDown() }
    case "m": sgr()
    case "r":
      let t = p(0) - 1, b = (params.count > 1 && params[1] != 0 ? params[1] : rows) - 1
      if t >= 0, b < rows, t < b { top = t; bottom = b } else { top = 0; bottom = rows - 1 }
      place(row: 0, col: 0)
    case "s": saved = (cursorX, cursorY, pen)
    case "u":
      if let s = saved { cursorX = min(s.x, cols - 1); cursorY = min(s.y, rows - 1) }
    case "n":
      if params.first == 6 { reply?(Array("\u{1b}[\(cursorY + 1);\(cursorX + 1)R".utf8)) }
      else if params.first == 5 { reply?(Array("\u{1b}[0n".utf8)) }
    case "c": reply?(Array("\u{1b}[?1;2c".utf8))
    default: break
    }
  }

  private func mode(_ n: Int, on: Bool) {
    switch n {
    case 1: applicationCursorKeys = on
    case 7: autoWrap = on
    case 25: cursorVisible = on
    case 2004: bracketedPaste = on
    case 47, 1047, 1049: setAlternate(on)
    default: break
    }
  }

  private func setAlternate(_ on: Bool) {
    guard on != alternate else { return }
    if on {
      savedMain = (lines, cursorX, cursorY)
      lines = Array(repeating: Array(repeating: TermCell(), count: cols), count: rows)
      alternate = true
    } else if let s = savedMain {
      lines = s.lines
      for i in lines.indices { fit(&lines[i], to: cols) }
      while lines.count < rows { lines.append(Array(repeating: TermCell(), count: cols)) }
      while lines.count > rows { lines.removeLast() }
      cursorX = min(s.x, cols - 1)
      cursorY = min(s.y, rows - 1)
      savedMain = nil
      alternate = false
    }
    top = 0
    bottom = rows - 1
    wrapPending = false
  }

  private func sgr() {
    if params.isEmpty { pen.fg = .none; pen.bg = .none; pen.flags = 0; return }
    var i = 0
    while i < params.count {
      let n = params[i]
      switch n {
      case 0: pen.fg = .none; pen.bg = .none; pen.flags = 0
      case 1: pen.flags |= TermCell.bold
      case 2: pen.flags |= TermCell.dim
      case 3: pen.flags |= TermCell.italic
      case 4: pen.flags |= TermCell.underline
      case 7: pen.flags |= TermCell.inverse
      case 8: pen.flags |= TermCell.hidden
      case 9: pen.flags |= TermCell.strike
      case 22: pen.flags &= ~(TermCell.bold | TermCell.dim)
      case 23: pen.flags &= ~TermCell.italic
      case 24: pen.flags &= ~TermCell.underline
      case 27: pen.flags &= ~TermCell.inverse
      case 28: pen.flags &= ~TermCell.hidden
      case 29: pen.flags &= ~TermCell.strike
      case 30...37: pen.fg = .index(n - 30)
      case 39: pen.fg = .none
      case 40...47: pen.bg = .index(n - 40)
      case 49: pen.bg = .none
      case 90...97: pen.fg = .index(n - 90 + 8)
      case 100...107: pen.bg = .index(n - 100 + 8)
      case 38, 48:
        var color: TermColor?
        if i + 2 < params.count, params[i + 1] == 5 {
          color = .index(min(max(params[i + 2], 0), 255)); i += 2
        } else if i + 4 < params.count, params[i + 1] == 2 {
          func byte(_ v: Int) -> UInt8 { UInt8(min(max(v, 0), 255)) }
          color = .rgb(byte(params[i + 2]), byte(params[i + 3]), byte(params[i + 4])); i += 4
        }
        if let color { if n == 38 { pen.fg = color } else { pen.bg = color } }
      default: break
      }
      i += 1
    }
  }

  // MARK: Editing

  private func blank() -> TermCell {
    var c = TermCell()
    c.bg = pen.bg
    return c
  }

  private func blankLine() -> [TermCell] { Array(repeating: blank(), count: cols) }

  private func push(_ line: [TermCell]) {
    // Blank space at the end of a line costs memory for nothing: keep only what was written.
    var kept = line
    while let last = kept.last, last.scalar == " ", last.bg == .none, last.flags == 0, !last.spacer { kept.removeLast() }
    scrollback.append(kept, limit: scrollbackLimit)
    pushed += 1
  }

  /// Before a cell is overwritten: if it is one half of a wide character, blank the other half.
  private func unpair(at x: Int) {
    guard x >= 0, x < lines[cursorY].count else { return }
    if lines[cursorY][x].spacer {
      if x > 0 { lines[cursorY][x - 1].scalar = " " }
      lines[cursorY][x].spacer = false
    } else if x + 1 < lines[cursorY].count, lines[cursorY][x + 1].spacer {
      lines[cursorY][x + 1].spacer = false
    }
  }

  private func put(_ s: Unicode.Scalar) {
    let width = Self.width(of: s)
    if width == 0 {  // combining marks: ignored (the base character is already drawn)
      return
    }
    if wrapPending && autoWrap {
      lines[cursorY][cols - 1].flags |= TermCell.wrapped
      cursorX = 0
      lineFeed()
    }
    wrapPending = false
    if width == 2 && cursorX == cols - 1 {
      if autoWrap {
        lines[cursorY][cols - 1].flags |= TermCell.wrapped
        cursorX = 0
        lineFeed()
      } else { return }
    }
    // Overwriting half of a double-width character blanks the other half.
    unpair(at: cursorX)
    if width == 2, cursorX + 1 < cols { unpair(at: cursorX + 1) }
    var cell = pen
    cell.scalar = s
    cell.spacer = false
    lines[cursorY][cursorX] = cell
    if width == 2, cursorX + 1 < cols {
      var right = pen
      right.scalar = " "
      right.spacer = true
      lines[cursorY][cursorX + 1] = right
    }
    cursorX += width
    if cursorX >= cols {
      cursorX = cols - 1
      wrapPending = true
    }
  }

  static func width(of s: Unicode.Scalar) -> Int {
    let v = s.value
    if v >= 0x300 && v <= 0x36F || v == 0x200B || v == 0x200D || (v >= 0xFE00 && v <= 0xFE0F) { return 0 }
    if (v >= 0x1100 && v <= 0x115F) || (v >= 0x2E80 && v <= 0xA4CF) || (v >= 0xAC00 && v <= 0xD7A3)
      || (v >= 0xF900 && v <= 0xFAFF) || (v >= 0xFE30 && v <= 0xFE6F) || (v >= 0xFF00 && v <= 0xFF60)
      || (v >= 0xFFE0 && v <= 0xFFE6) || (v >= 0x1F300 && v <= 0x1F64F) || (v >= 0x1F900 && v <= 0x1F9FF)
      || (v >= 0x20000 && v <= 0x3FFFD)
    {
      return 2
    }
    return 1
  }

  private func lineFeed() {
    if cursorY == bottom { scrollUp() } else if cursorY < rows - 1 { cursorY += 1 }
    wrapPending = false
  }

  private func reverseIndex() {
    if cursorY == top { scrollDown() } else if cursorY > 0 { cursorY -= 1 }
  }

  private func scrollUp() {
    let line = lines.remove(at: top)
    if top == 0 && !alternate && bottom == rows - 1 { push(line) }
    lines.insert(blankLine(), at: bottom)
  }

  private func scrollDown() {
    lines.remove(at: bottom)
    lines.insert(blankLine(), at: top)
  }

  private func move(dx: Int, dy: Int) {
    cursorX = min(max(cursorX + dx, 0), cols - 1)
    cursorY = min(max(cursorY + dy, 0), rows - 1)
    wrapPending = false
  }

  private func place(row: Int, col: Int) {
    cursorY = min(max(row, 0), rows - 1)
    cursorX = min(max(col, 0), cols - 1)
    wrapPending = false
  }

  private func eraseDisplay(_ mode: Int) {
    switch mode {
    case 0:
      eraseLine(0)
      for y in (cursorY + 1)..<max(rows, cursorY + 1) { lines[y] = blankLine() }
    case 1:
      for y in 0..<cursorY { lines[y] = blankLine() }
      eraseLine(1)
    case 2: for y in 0..<rows { lines[y] = blankLine() }
    case 3: scrollback.removeAll()
    default: break
    }
  }

  private func eraseLine(_ mode: Int) {
    let b = blank()
    switch mode {
    case 0: for x in cursorX..<cols { lines[cursorY][x] = b }
    case 1: for x in 0...cursorX { lines[cursorY][x] = b }
    case 2: lines[cursorY] = blankLine()
    default: break
    }
  }

  private func insertLines(_ n: Int) {
    guard cursorY >= top, cursorY <= bottom else { return }
    for _ in 0..<min(n, bottom - cursorY + 1) {
      lines.remove(at: bottom)
      lines.insert(blankLine(), at: cursorY)
    }
  }

  private func deleteLines(_ n: Int) {
    guard cursorY >= top, cursorY <= bottom else { return }
    for _ in 0..<min(n, bottom - cursorY + 1) {
      lines.remove(at: cursorY)
      lines.insert(blankLine(), at: bottom)
    }
  }

  private func insertChars(_ n: Int) {
    let n = min(n, cols - cursorX)
    lines[cursorY].removeLast(n)
    lines[cursorY].insert(contentsOf: Array(repeating: blank(), count: n), at: cursorX)
  }

  private func deleteChars(_ n: Int) {
    let n = min(n, cols - cursorX)
    lines[cursorY].removeSubrange(cursorX..<(cursorX + n))
    lines[cursorY] += Array(repeating: blank(), count: n)
  }

  private func eraseChars(_ n: Int) {
    let b = blank()
    for x in cursorX..<min(cursorX + n, cols) { lines[cursorY][x] = b }
  }

  private func reset() {
    pen = TermCell()
    top = 0
    bottom = rows - 1
    autoWrap = true
    cursorVisible = true
    applicationCursorKeys = false
    bracketedPaste = false
    if alternate { setAlternate(false) }
    lines = Array(repeating: blankLine(), count: rows)
    cursorX = 0
    cursorY = 0
    wrapPending = false
  }
}
