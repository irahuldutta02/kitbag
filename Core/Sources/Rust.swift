/// Every tool reaches Kitbag's Rust backend (Rust/core) through this module.
@_exported import KitbagRust
import Foundation

/// The items whose text contains the query, ignoring case and accents; all of them if it is empty.
/// `anyOrder` looks for each word on its own instead of the query as one piece.
public func listFilter<Item>(
  _ items: [Item], _ query: String, anyOrder: Bool = false, by fields: (Item) -> [String]
) -> [Item] {
  guard !query.allSatisfy(\.isWhitespace) else { return items }
  return filterItems(items: items.map(fields), query: query, anyOrder: anyOrder).map { items[Int($0)] }
}

/// What went wrong in Rust, in words that can be shown.
public struct BackendFailure: LocalizedError {
  public let message: String
  public init(message: String) { self.message = message }
  public var errorDescription: String? { message }
}

/// Runs Rust work that can fail, turning its error into a readable one.
public func backend<T>(_ work: () throws -> T) throws -> T {
  do { return try work() } catch FileError.Failed(let message) { throw BackendFailure(message: message) }
}

/// Runs Rust work that takes a while and can fail, on a background thread.
public func background<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
  try await withCheckedThrowingContinuation { done in
    DispatchQueue.global().async { done.resume(with: Result { try backend(work) }) }
  }
}

/// The same for work that can be stopped: cancelling the task raises the flag Rust looks at.
public func background<T: Sendable>(
  cancel: CancelFlag, _ work: @escaping @Sendable () throws -> T
) async throws -> T {
  do {
    return try await withTaskCancellationHandler { try await background(work) } onCancel: { cancel.cancel() }
  } catch {
    try Task.checkCancellation()  // stopped on purpose is not a failure
    throw error
  }
}

/// Passes on how far Rust has got, on the main thread and in order.
public final class ProgressRelay: ProgressListener {
  private let hear: @MainActor @Sendable (Double) -> Void
  public init(_ hear: @escaping @MainActor @Sendable (Double) -> Void) { self.hear = hear }
  public func progress(value: Double) {
    DispatchQueue.main.async { [hear] in MainActor.assumeIsolated { hear(value) } }
  }
}
