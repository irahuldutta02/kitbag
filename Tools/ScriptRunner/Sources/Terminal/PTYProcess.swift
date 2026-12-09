import Darwin
import Foundation

/// A program running behind a pseudo-terminal: it believes it is talking to a real terminal, so
/// prompts, colours and line editing work. The program leads its own session, so its process id is
/// also its process group, and signals can reach everything it started.
///
/// Reading happens on `readQueue`, writing on `writeQueue`, and everything that touches the master
/// file descriptor (read, write, resize, close) happens under `lock`, so the descriptor can never be
/// used after it was closed (and possibly handed to something else).
final class PTYProcess: @unchecked Sendable {
  private let lock = NSLock()
  private var _shellPid: pid_t = 0
  private var _running = false
  private var master: Int32 = -1
  private var source: DispatchSourceRead?
  private let readQueue = DispatchQueue(label: "kitbag.pty.read")
  private let writeQueue = DispatchQueue(label: "kitbag.pty.write")

  var shellPid: pid_t { lock.lock(); defer { lock.unlock() }; return _shellPid }
  var running: Bool { lock.lock(); defer { lock.unlock() }; return _running }

  /// Output from the program, on the main queue.
  var onData: (([UInt8]) -> Void)?

  /// Starts `executable` with `args` (not counting the program name). Returns false if it can't start.
  func start(
    executable: String, args: [String], environment: [String], directory: String?, cols: Int, rows: Int
  ) -> Bool {
    var m: Int32 = -1, s: Int32 = -1
    var size = winsize(ws_row: UInt16(rows), ws_col: UInt16(cols), ws_xpixel: 0, ws_ypixel: 0)
    guard openpty(&m, &s, nil, nil, &size) == 0 else { return false }
    var slaveName = [CChar](repeating: 0, count: 128)
    guard ptsname_r(m, &slaveName, slaveName.count) == 0 else { close(m); close(s); return false }
    _ = fcntl(m, F_SETFD, FD_CLOEXEC)
    _ = fcntl(m, F_SETFL, fcntl(m, F_GETFL) | O_NONBLOCK)

    var actions: posix_spawn_file_actions_t?
    posix_spawn_file_actions_init(&actions)
    defer { posix_spawn_file_actions_destroy(&actions) }
    // Opening the terminal from a new session makes it the program's controlling terminal.
    posix_spawn_file_actions_addopen(&actions, 0, slaveName, O_RDWR, 0)
    posix_spawn_file_actions_adddup2(&actions, 0, 1)
    posix_spawn_file_actions_adddup2(&actions, 0, 2)
    if let directory { posix_spawn_file_actions_addchdir_np(&actions, directory) }

    var attr: posix_spawnattr_t?
    posix_spawnattr_init(&attr)
    defer { posix_spawnattr_destroy(&attr) }
    posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT))

    let argv = ([executable] + args).map { strdup($0) } + [nil]
    let envp = environment.map { strdup($0) } + [nil]
    defer {
      argv.forEach { free($0) }
      envp.forEach { free($0) }
    }
    var pid: pid_t = 0
    let status = posix_spawn(&pid, executable, &actions, &attr, argv, envp)
    close(s)
    guard status == 0 else { close(m); return false }

    let src = DispatchSource.makeReadSource(fileDescriptor: m, queue: readQueue)
    src.setEventHandler { [weak self] in self?.readAvailable() }
    src.setCancelHandler { [weak self] in
      if let self { self.closeMaster(m) } else { close(m) }
    }
    lock.lock()
    master = m
    _shellPid = pid
    _running = true
    source = src
    lock.unlock()
    src.resume()
    return true
  }

  /// Closes the master side once, whoever asks first, and forgets it.
  private func closeMaster(_ fd: Int32) {
    lock.lock()
    if master == fd { master = -1 }
    close(fd)
    lock.unlock()
  }

  /// Reads what is there (the descriptor is non-blocking). Returns false once the program has closed its end.
  @discardableResult
  private func readChunk() -> Bool {
    var buffer = [UInt8](repeating: 0, count: 65536)
    lock.lock()
    let fd = master
    let n = fd >= 0 ? read(fd, &buffer, buffer.count) : -1
    let err = errno
    lock.unlock()
    if n > 0 {
      let chunk = Array(buffer[0..<n])
      DispatchQueue.main.async { [weak self] in self?.onData?(chunk) }
      return true
    }
    if n < 0 && (err == EAGAIN || err == EINTR) { return true }
    return false
  }

  private func readAvailable() {
    if !readChunk() { finishReading() }  // the program closed its end
  }

  private func finishReading() {
    lock.lock()
    let src = source
    source = nil
    lock.unlock()
    src?.cancel()  // closes the master in its cancel handler
  }

  func send(_ bytes: [UInt8]) {
    guard running, !bytes.isEmpty else { return }
    // On its own queue: a long paste into a program that echoes it back needs the read queue free to
    // drain the output, or neither side could ever make progress.
    writeQueue.async { [weak self] in
      guard let self else { return }
      self.prepareForLongLine(bytes)
      var offset = 0
      var stalled = 0
      defer { self.finishLongLine(bytes) }
      while offset < bytes.count {
        self.lock.lock()
        let fd = self.master
        let n = fd >= 0 ? bytes[offset...].withUnsafeBytes { write(fd, $0.baseAddress, $0.count) } : -1
        let err = errno
        self.lock.unlock()
        if fd < 0 { return }
        if n > 0 {
          offset += n
          stalled = 0
        } else if n < 0 && (err == EAGAIN || err == EINTR) {
          // Wait for room (up to a while) instead of spinning; give up on a program that never reads.
          var p = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
          _ = Darwin.poll(&p, 1, 100)
          stalled += 1
          if stalled > 300 { return }
        } else {
          return
        }
      }
    }
  }

  // MARK: Long lines

  // The terminal driver holds at most 1024 bytes of an unfinished line while a program reads in line
  // mode (input(), fgets, readline without a terminal), and silently drops the rest. So a long line
  // is sent with line mode off: the program gets the bytes as they arrive, collects the line itself,
  // and line mode comes back once the line is ended. Programs that read key by key never need this.
  // Only touched on `writeQueue`.
  private var lineBytes = 0
  private var lineModeOff = false
  private static let lineLimit = 800

  private func setLineMode(_ on: Bool) {
    lock.lock()
    defer { lock.unlock() }
    guard master >= 0 else { return }
    var t = termios()
    guard tcgetattr(master, &t) == 0 else { return }
    let isOn = t.c_lflag & tcflag_t(ICANON) != 0
    guard isOn != on else { return }
    if on { t.c_lflag |= tcflag_t(ICANON) } else { t.c_lflag &= ~tcflag_t(ICANON) }
    _ = tcsetattr(master, TCSANOW, &t)
  }

  private func isLineMode() -> Bool {
    lock.lock()
    defer { lock.unlock() }
    var t = termios()
    return master >= 0 && tcgetattr(master, &t) == 0 && t.c_lflag & tcflag_t(ICANON) != 0
  }

  private func prepareForLongLine(_ bytes: [UInt8]) {
    var length = lineBytes
    for b in bytes {
      switch b {
      case 10, 13, 0x15, 0x03: length = 0
      case 0x7F, 0x08: length = max(0, length - 1)
      default: length += 1
      }
    }
    if !lineModeOff, length > Self.lineLimit, isLineMode() {
      setLineMode(false)
      lineModeOff = true
    }
  }

  private func finishLongLine(_ bytes: [UInt8]) {
    for b in bytes {
      switch b {
      case 10, 13, 0x15, 0x03: lineBytes = 0
      case 0x7F, 0x08: lineBytes = max(0, lineBytes - 1)
      default: lineBytes += 1
      }
    }
    // The line is over: let the program take what it has, then go back to line mode.
    if lineModeOff, bytes.contains(where: { $0 == 10 || $0 == 13 || $0 == 0x03 }) {
      usleep(100_000)
      setLineMode(true)
      lineModeOff = false
    }
  }

  func resize(cols: Int, rows: Int) {
    var size = winsize(ws_row: UInt16(rows), ws_col: UInt16(cols), ws_xpixel: 0, ws_ypixel: 0)
    lock.lock()
    if master >= 0 { _ = ioctl(master, TIOCSWINSZ, &size) }
    lock.unlock()
  }

  /// Collects the exit status if the program has ended.
  func poll() -> Int32? {
    lock.lock()
    guard _running else { lock.unlock(); return nil }
    var status: Int32 = 0
    guard waitpid(_shellPid, &status, WNOHANG) == _shellPid else { lock.unlock(); return nil }
    _running = false
    lock.unlock()
    // The program is gone, but its last output may still sit in the terminal's buffer: read all of
    // it before closing, so a short script's output is never cut off.
    readQueue.async { [weak self] in
      guard let self else { return }
      while self.readChunk() {
        var p = pollfd(fd: self.currentMaster(), events: Int16(POLLIN), revents: 0)
        if p.fd < 0 || Darwin.poll(&p, 1, 0) <= 0 { break }  // nothing more buffered
      }
      self.finishReading()
    }
    return status
  }

  private func currentMaster() -> Int32 {
    lock.lock()
    defer { lock.unlock() }
    return master
  }

  deinit {
    lock.lock()
    let pid = _shellPid
    let unreaped = _running
    let src = source
    lock.unlock()
    src?.cancel()
    // A program that was still running when its terminal went away must still be collected, or it
    // stays a zombie until Kitbag quits.
    if unreaped, pid > 0 {
      DispatchQueue.global(qos: .utility).async {
        for _ in 0..<150 {
          var status: Int32 = 0
          let r = waitpid(pid, &status, WNOHANG)
          if r == pid || r == -1 { return }
          usleep(200_000)
        }
      }
    }
  }
}
