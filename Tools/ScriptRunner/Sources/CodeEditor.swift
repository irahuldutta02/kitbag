import AppKit
import SwiftUI

/// A plain code editor: monospaced, line numbers, syntax colors, auto-indent, find and undo.
struct CodeEditor: NSViewRepresentable {
  let initialText: String
  let language: ScriptLanguage
  let editable: Bool
  let onChange: (String) -> Void

  func makeCoordinator() -> Coordinator { Coordinator(self) }

  func makeNSView(context: Context) -> EditorContainer {
    let scroll = NSTextView.scrollableTextView()
    guard let view = scroll.documentView as? NSTextView else {
      return EditorContainer(scroll: scroll, gutter: nil)
    }
    view.delegate = context.coordinator
    view.string = initialText
    view.isEditable = editable
    view.isRichText = false
    view.allowsUndo = true
    view.usesFindBar = true
    view.isIncrementalSearchingEnabled = true
    view.font = Self.font
    view.textColor = .textColor
    view.typingAttributes = [.font: Self.font, .foregroundColor: NSColor.textColor]
    view.textContainerInset = NSSize(width: 4, height: 8)
    // Code must stay exactly as typed.
    view.isAutomaticQuoteSubstitutionEnabled = false
    view.isAutomaticDashSubstitutionEnabled = false
    view.isAutomaticTextReplacementEnabled = false
    view.isAutomaticSpellingCorrectionEnabled = false
    view.isContinuousSpellCheckingEnabled = false
    view.isGrammarCheckingEnabled = false
    view.isAutomaticLinkDetectionEnabled = false
    view.isAutomaticDataDetectionEnabled = false
    view.smartInsertDeleteEnabled = false
    // Long lines scroll sideways instead of wrapping.
    scroll.hasHorizontalScroller = true
    view.isHorizontallyResizable = true
    view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
    view.textContainer?.widthTracksTextView = false
    view.textContainer?.containerSize = NSSize(
      width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)

    let gutter = LineNumberGutter(textView: view, scroll: scroll)
    context.coordinator.gutter = gutter
    context.coordinator.highlight(view)
    return EditorContainer(scroll: scroll, gutter: gutter)
  }

  func updateNSView(_ container: EditorContainer, context: Context) {
    context.coordinator.parent = self
    (container.scroll.documentView as? NSTextView)?.isEditable = editable
  }

  static let font = NSFont.monospacedSystemFont(ofSize: 12.5, weight: .regular)

  @MainActor
  final class Coordinator: NSObject, NSTextViewDelegate {
    var parent: CodeEditor
    weak var gutter: NSView?

    init(_ parent: CodeEditor) { self.parent = parent }

    func textDidChange(_ notification: Notification) {
      guard let view = notification.object as? NSTextView else { return }
      parent.onChange(view.string)
      highlight(view)
      gutter?.needsDisplay = true
    }

    func textView(_ view: NSTextView, doCommandBy selector: Selector) -> Bool {
      let unit = Indenter.unit(in: view.string, language: parent.language)
      let text = view.string as NSString
      let selection = view.selectedRange()
      switch selector {
      case #selector(NSResponder.insertNewline(_:)):
        let line = text.lineRange(for: NSRange(location: selection.location, length: 0))
        let before = text.substring(
          with: NSRange(location: line.location, length: selection.location - line.location))
        view.insertText(
          "\n" + Indenter.indentation(after: before, unit: unit), replacementRange: selection)
        return true
      case #selector(NSResponder.insertTab(_:)):
        if text.substring(with: selection).contains("\n") {
          replaceLines(view) { Indenter.indent($0, unit: unit) }
        } else {
          view.insertText(unit, replacementRange: selection)
        }
        return true
      case #selector(NSResponder.insertBacktab(_:)):
        replaceLines(view) { Indenter.outdent($0, unit: unit) }
        return true
      default:
        return false
      }
    }

    private func replaceLines(_ view: NSTextView, _ change: (String) -> String) {
      let text = view.string as NSString
      let range = text.lineRange(for: view.selectedRange())
      let old = text.substring(with: range)
      let new = change(old)
      guard new != old else { return }
      view.insertText(new, replacementRange: range)
      view.setSelectedRange(NSRange(location: range.location, length: (new as NSString).length))
    }

    /// Colors are display-only attributes, so they never enter undo history or the saved file.
    func highlight(_ view: NSTextView) {
      guard let layout = view.layoutManager else { return }
      let length = (view.string as NSString).length
      layout.removeTemporaryAttribute(
        .foregroundColor, forCharacterRange: NSRange(location: 0, length: length))
      for (range, kind) in Syntax.tokens(view.string, language: parent.language) {
        layout.addTemporaryAttribute(.foregroundColor, value: kind.color, forCharacterRange: range)
      }
    }
  }
}

enum Indenter {
  static func unit(in text: String, language: ScriptLanguage) -> String {
    text.hasPrefix("\t") || text.contains("\n\t") ? "\t" : language.indent
  }

  /// The indentation for a new line following `line`: the same, one deeper after a block opener.
  static func indentation(after line: String, unit: String) -> String {
    let lead = String(line.prefix { $0 == " " || $0 == "\t" })
    let last = line.trimmingCharacters(in: .whitespaces).last
    return last.map { ":{[(".contains($0) } == true ? lead + unit : lead
  }

  static func indent(_ block: String, unit: String) -> String {
    mapLines(block) { $0.isEmpty ? $0 : unit + $0 }
  }

  static func outdent(_ block: String, unit: String) -> String {
    mapLines(block) { line in
      if line.hasPrefix("\t") { return String(line.dropFirst()) }
      let spaces = line.prefix { $0 == " " }.count
      return String(line.dropFirst(min(spaces, unit == "\t" ? 4 : unit.count)))
    }
  }

  private static func mapLines(_ block: String, _ change: (String) -> String) -> String {
    block.components(separatedBy: "\n").map(change).joined(separator: "\n")
  }
}

enum Syntax {
  enum Kind: Int, CaseIterable {
    case comment = 1, string, keyword, number

    var color: NSColor {
      switch self {
      case .comment: return .secondaryLabelColor
      case .string: return .systemRed
      case .keyword: return .systemPurple
      case .number: return .systemBlue
      }
    }
  }

  /// Files longer than this stay uncolored, so typing never lags.
  static let limit = 200_000

  private static func regex(comment: String, string: String, keywords: String) -> NSRegularExpression {
    // One pass with one group per kind: a "#" inside a string is not a comment, and the reverse.
    let pattern = "(\(comment))|(\(string))|\\b(\(keywords))\\b|\\b(0[xX][0-9a-fA-F_]+|\\d[\\d_]*(?:\\.\\d+)?)\\b"
    return try! NSRegularExpression(pattern: pattern)
  }

  private static let quoted = #""(?:\\.|[^"\\\n])*"|'(?:\\.|[^'\\\n])*'"#

  private static let python = regex(
    comment: "#[^\\n]*",
    string: #""{3}[\s\S]*?(?:"{3}|\z)|'{3}[\s\S]*?(?:'{3}|\z)|"# + quoted,
    keywords:
      "False|None|True|and|as|assert|async|await|break|class|continue|def|del|elif|else|except|finally|for|from|global|if|import|in|is|lambda|match|case|nonlocal|not|or|pass|raise|return|try|while|with|yield"
  )

  private static let javascript = regex(
    comment: #"//[^\n]*|/\*[\s\S]*?(?:\*/|\z)"#,
    string: #"`(?:\\.|[^`\\])*`|"# + quoted,
    keywords:
      "async|await|break|case|catch|class|const|continue|debugger|default|delete|do|else|export|extends|false|finally|for|from|function|if|import|in|instanceof|let|new|null|of|return|static|super|switch|this|throw|true|try|typeof|undefined|var|void|while|with|yield"
  )

  static func tokens(_ text: String, language: ScriptLanguage) -> [(NSRange, Kind)] {
    let length = (text as NSString).length
    guard length <= limit else { return [] }
    let expression = language == .python ? python : javascript
    return expression.matches(in: text, range: NSRange(location: 0, length: length)).compactMap { m in
      Kind.allCases.first { m.range(at: $0.rawValue).location != NSNotFound }.map { (m.range, $0) }
    }
  }
}

/// The editor with its line numbers beside it.
final class EditorContainer: NSView {
  let scroll: NSScrollView
  private let gutter: NSView?

  init(scroll: NSScrollView, gutter: NSView?) {
    self.scroll = scroll
    self.gutter = gutter
    super.init(frame: .zero)
    addSubview(scroll)
    if let gutter { addSubview(gutter) }
  }

  required init?(coder: NSCoder) { fatalError() }

  override func layout() {
    super.layout()
    let width: CGFloat = gutter == nil ? 0 : LineNumberGutter.width
    gutter?.frame = NSRect(x: 0, y: 0, width: width, height: bounds.height)
    scroll.frame = NSRect(x: width, y: 0, width: max(0, bounds.width - width), height: bounds.height)
    gutter?.needsDisplay = true
  }
}

final class LineNumberGutter: NSView {
  static let width: CGFloat = 42
  private weak var textView: NSTextView?
  private var observers: [NSObjectProtocol] = []

  init(textView: NSTextView, scroll: NSScrollView) {
    self.textView = textView
    super.init(frame: .zero)
    clipsToBounds = true  // newer macOS lets views draw outside themselves by default
    textView.postsFrameChangedNotifications = true
    scroll.contentView.postsBoundsChangedNotifications = true
    let redraw: @Sendable (Notification) -> Void = { [weak self] _ in
      MainActor.assumeIsolated { self?.needsDisplay = true }
    }
    for (name, object) in [
      (NSView.frameDidChangeNotification, textView as NSView),
      (NSView.boundsDidChangeNotification, scroll.contentView as NSView),
    ] {
      observers.append(
        NotificationCenter.default.addObserver(forName: name, object: object, queue: .main, using: redraw))
    }
  }

  required init?(coder: NSCoder) { fatalError() }

  deinit { observers.forEach(NotificationCenter.default.removeObserver) }

  override var isFlipped: Bool { true }

  override func draw(_ dirtyRect: NSRect) {
    NSColor.textBackgroundColor.setFill()
    bounds.fill()
    NSColor.separatorColor.setFill()
    NSRect(x: bounds.maxX - 1, y: 0, width: 1, height: bounds.height).fill()
    guard let textView, let layout = textView.layoutManager, let container = textView.textContainer
    else { return }
    let text = textView.string as NSString
    let attributes: [NSAttributedString.Key: Any] = [
      .font: NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .regular),
      .foregroundColor: NSColor.tertiaryLabelColor,
    ]
    let offset = convert(NSPoint.zero, from: textView).y + textView.textContainerInset.height
    func draw(_ number: Int, at y: CGFloat) {
      let label = "\(number)" as NSString
      let size = label.size(withAttributes: attributes)
      label.draw(
        at: NSPoint(x: bounds.width - size.width - 7, y: y + offset + 1.5),
        withAttributes: attributes)
    }

    let visible = layout.characterRange(
      forGlyphRange: layout.glyphRange(forBoundingRect: textView.visibleRect, in: container),
      actualGlyphRange: nil)
    var index = text.lineRange(for: NSRange(location: visible.location, length: 0)).location
    var number = 1
    var scan = 0
    while scan < index {
      scan = NSMaxRange(text.lineRange(for: NSRange(location: scan, length: 0)))
      number += 1
    }
    while index < text.length, index <= NSMaxRange(visible) {
      let line = text.lineRange(for: NSRange(location: index, length: 0))
      let glyph = layout.glyphIndexForCharacter(at: line.location)
      draw(number, at: layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil).minY)
      index = NSMaxRange(line)
      number += 1
    }
    // The empty line after a final newline (or in an empty file).
    if index >= text.length, layout.extraLineFragmentTextContainer != nil {
      draw(number, at: layout.extraLineFragmentRect.minY)
    }
  }
}
