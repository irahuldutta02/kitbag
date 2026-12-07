import KitbagCore
import SwiftUI

struct TypingView: View {
  @ObservedObject var model: TypingModel
  @FocusState private var focused: Bool

  var body: some View {
    VStack(spacing: 12) {
      header
      Group {
        if let result = model.result { summary(result) } else { words }
      }
      .frame(maxWidth: .infinity)
      .frame(height: 132)
      .card(padding: 18)
      footer
    }
    .focusable()
    .focused($focused)
    .focusEffectDisabled()
    .onAppear { focused = true }
    .onDisappear { model.restart() }  // a closed window must not keep a test running
    .onKeyPress(phases: [.down, .repeat]) { handle($0) }
  }

  private var header: some View {
    HStack(spacing: 10) {
      Picker(
        "Length", selection: Binding(get: { model.duration }, set: { model.setDuration($0) })
      ) {
        ForEach(TypingModel.durations, id: \.self) { Text("\($0)s").tag($0) }
      }
      .pickerStyle(.segmented)
      .labelsHidden()
      .fixedSize()
      .focusable(false)
      Spacer()
      stat("Time", "\(model.secondsLeft)")
      stat("WPM", model.started ? "\(model.test.wpm(seconds: model.elapsed))" : "–")
      stat("Accuracy", model.started ? "\(model.test.accuracy)%" : "–")
    }
  }

  private func stat(_ title: LocalizedStringKey, _ value: String) -> some View {
    VStack(alignment: .trailing, spacing: 0) {
      Text(value).font(.system(size: 17, weight: .semibold, design: .rounded).monospacedDigit())
      SectionEyebrow(title)
    }
    .frame(minWidth: 52, alignment: .trailing)
  }

  /// Three lines of text: the one before the current line, the current one and the next.
  private var words: some View {
    let current = model.lines.firstIndex { $0.contains(model.test.index) } ?? 0
    let first = max(0, current - 1)
    let shown = Array(model.lines.dropFirst(first).prefix(3))
    return VStack(alignment: .leading, spacing: 18) {
      ForEach(shown, id: \.lowerBound) { line in
        Text(attributed(line))
          .font(.system(size: 24, design: .monospaced))
          .lineLimit(1)
          .fixedSize()
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    .accessibilityElement(children: .combine)
  }

  /// Right letters are solid, wrong ones red, untyped ones grey, and the next one is highlighted.
  private func attributed(_ line: Range<Int>) -> AttributedString {
    var out = AttributedString()
    let test = model.test
    for i in line {
      let word = Array(test.words[i])
      let entry = Array(i < test.index ? test.typed[i] : i == test.index ? test.current : "")
      for p in 0..<max(word.count, entry.count) {
        var c = AttributedString(String(p < word.count ? word[p] : entry[p]))
        if p < entry.count {
          c.foregroundColor = p < word.count && entry[p] == word[p] ? .primary : KitbagUI.danger
        } else {
          c.foregroundColor = .secondary.opacity(0.6)
          if i < test.index { c.underlineStyle = .single }  // skipped letters of a finished word
        }
        if i == test.index && p == entry.count { c.backgroundColor = .accentColor.opacity(0.35) }
        out += c
      }
      var space = AttributedString(" ")
      if i == test.index && entry.count >= word.count {
        space.backgroundColor = .accentColor.opacity(0.35)
      }
      out += space
    }
    return out
  }

  private func summary(_ result: TypingResult) -> some View {
    VStack(spacing: 8) {
      HStack(alignment: .firstTextBaseline, spacing: 28) {
        big("\(result.wpm)", "WPM")
        big("\(result.accuracy)%", "Accuracy")
        big("\(result.raw)", "Raw")
      }
      Text(
        result.isBest
          ? "New best for \(result.seconds) seconds" : "Best for \(result.seconds) seconds: \(model.best) WPM"
      )
      .font(.callout)
      .foregroundStyle(result.isBest ? KitbagUI.success : .secondary)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
  }

  private func big(_ value: String, _ title: LocalizedStringKey) -> some View {
    VStack(spacing: 2) {
      Text(value).font(.system(size: 34, weight: .semibold, design: .rounded).monospacedDigit())
      SectionEyebrow(title)
    }
  }

  private var footer: some View {
    HStack {
      Text(model.result == nil ? "The clock starts when you type." : "Press Return for a new test.")
        .font(.caption)
        .foregroundStyle(.secondary)
      Spacer()
      Button {
        model.restart()
        focused = true
      } label: {
        HStack(spacing: 5) {
          Text("Restart")
          KeycapBadge("⇥")
        }
      }
      .controlSize(.small)
      .focusable(false)
    }
  }

  private func handle(_ press: KeyPress) -> KeyPress.Result {
    // The Backspace key sends DEL, which SwiftUI's `.delete` (a different character) doesn't match.
    if press.key == .delete || press.characters == "\u{7F}" {
      if press.modifiers.intersection([.option, .command]).isEmpty {
        model.deleteBackward()
      } else {
        model.deleteWord()
      }
      return .handled
    }
    if !press.modifiers.intersection([.command, .control]).isEmpty { return .ignored }
    switch press.key {
    case .tab, .escape:
      model.restart()
    case .return:
      if model.result != nil { model.restart() }
    default:
      // Arrow and function keys arrive as private-use characters; they aren't typing.
      let typed = press.characters.filter { c in
        c == " " || c.isLetter || c.isNumber || c.isPunctuation || c.isSymbol
      }
      guard !typed.isEmpty else { return .ignored }
      typed.forEach { model.type($0) }
    }
    return .handled
  }
}
