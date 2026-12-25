import AppKit

/// One standalone app open in one tab of a Kitbag window. Each tab has its own instance, so the same
/// app can be open several times side by side.
@MainActor
public protocol AppTab: AnyObject {
  /// The app's view, made once and kept while the tab is open.
  var view: NSView { get }
  /// The smallest the window may get while this tab is showing.
  var minimumSize: NSSize { get }
  /// The tab came to the front, or its window did.
  func shown()
  /// Another tab came to the front. Stop anything that only matters while it can be seen.
  func hidden()
  /// Asks before something running would be stopped. False keeps the tab open.
  func canClose() -> Bool
  /// The tab is gone: release everything.
  func closed()
  /// The window stopped taking the keyboard: a good moment to save.
  func resignedKey()
  /// A key equivalent the app wants for itself, offered before the window's own tab shortcuts.
  func handleKey(_ event: NSEvent) -> Bool
}

extension AppTab {
  public var minimumSize: NSSize { NSSize(width: 660, height: 440) }
  public func shown() {}
  public func hidden() {}
  public func canClose() -> Bool { true }
  public func closed() {}
  public func resignedKey() {}
  public func handleKey(_ event: NSEvent) -> Bool { false }
}
