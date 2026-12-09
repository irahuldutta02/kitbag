import Foundation

/// Measures one transfer (download or upload) for at most `timeout` seconds.
final class SpeedProbe: NSObject, URLSessionDataDelegate, @unchecked Sendable {
  private let lock = NSLock()
  private var bytes: Int64 = 0
  private var firstChunk: Int64 = 0
  private var firstDataAt: Date?
  private var started = Date()
  private var endedAt: Date?
  private var continuation: CheckedContinuation<Void, Never>?
  /// Set once the transfer is over (so a continuation stored afterwards resumes at once), when the
  /// caller's task was cancelled, when our own time limit ended it, and when it went wrong.
  private var finished = false
  private var cancelled = false
  private var timedOut = false
  private var failed = false
  private var isUpload = false
  private let onLive: @Sendable (Double) -> Void

  init(onLive: @escaping @Sendable (Double) -> Void) { self.onLive = onLive }

  static func mbps(bytes: Int64, seconds: Double) -> Double {
    seconds > 0 ? Double(bytes) * 8 / seconds / 1_000_000 : 0
  }

  /// Returns megabits per second, or nil if nothing was transferred.
  func run(request: URLRequest, body: Data?, timeout: TimeInterval) async -> Double? {
    let session = URLSession(configuration: .ephemeral, delegate: self, delegateQueue: nil)
    defer { session.invalidateAndCancel() }
    let task =
      body.map { session.uploadTask(with: request, from: $0) } ?? session.dataTask(with: request)
    isUpload = body != nil
    await withTaskCancellationHandler {
      await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
        lock.lock()
        if finished || cancelled {
          lock.unlock()
          task.cancel()
          c.resume()
          return
        }
        continuation = c
        started = Date()
        lock.unlock()
        task.resume()
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [weak self] in
          self?.lock.lock()
          self?.timedOut = true
          self?.lock.unlock()
          task.cancel()
        }
      }
    } onCancel: {
      lock.lock()
      cancelled = true
      let c = continuation
      continuation = nil
      lock.unlock()
      task.cancel()
      c?.resume()
    }
    return result()
  }

  private func result() -> Double? {
    lock.lock()
    defer { lock.unlock() }
    guard bytes > 0, !failed, !cancelled else { return nil }
    let end = endedAt ?? Date()
    // Downloads are timed from the first byte so connection setup doesn't skew the result.
    if let t0 = firstDataAt, bytes > firstChunk {
      return Self.mbps(bytes: bytes - firstChunk, seconds: end.timeIntervalSince(t0))
    }
    return Self.mbps(bytes: bytes, seconds: end.timeIntervalSince(started))
  }

  func urlSession(
    _ s: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
  ) {
    // A rate-limit page, a captive portal or an error is not a measurement.
    if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
      lock.lock()
      failed = true
      lock.unlock()
      completionHandler(.cancel)
    } else {
      completionHandler(.allow)
    }
  }

  func urlSession(_ s: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
    lock.lock()
    // An upload's own bytes are counted as they are sent; the reply's few bytes say nothing.
    if isUpload || failed {
      lock.unlock()
      return
    }
    if firstDataAt == nil {
      firstDataAt = Date()
      firstChunk = Int64(data.count)
    }
    bytes += Int64(data.count)
    let live = Self.mbps(
      bytes: bytes - firstChunk, seconds: Date().timeIntervalSince(firstDataAt ?? started))
    lock.unlock()
    onLive(live)
  }

  func urlSession(
    _ s: URLSession, task: URLSessionTask, didSendBodyData n: Int64, totalBytesSent t: Int64,
    totalBytesExpectedToSend e: Int64
  ) {
    lock.lock()
    guard !failed else {
      lock.unlock()
      return
    }
    bytes = t
    let live = Self.mbps(bytes: t, seconds: Date().timeIntervalSince(started))
    lock.unlock()
    onLive(live)
  }

  func urlSession(_ s: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
    lock.lock()
    finished = true
    endedAt = Date()
    // Our own time limit ends a transfer on purpose; anything else that went wrong is a failure.
    if error != nil, !timedOut, !cancelled { failed = true }
    let c = continuation
    continuation = nil
    lock.unlock()
    c?.resume()
  }
}
