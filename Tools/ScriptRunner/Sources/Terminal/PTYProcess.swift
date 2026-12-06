import Darwin
import Foundation

/// A program running behind a pseudo-terminal: it believes it is talking to a real terminal, so
/// prompts, colours and line editing work. The program leads its own session, so its process id is
/// also its process group, and signals can reach everything it started.
final class PTYProcess: @unchecked Sendable {
  private(set) var shellPid: pid_t = 0
  private(set) var running = false
  private var master: Int32 = -1
  private var source: DispatchSourceRead?
  private let queue = DispatchQueue(label: "kitbag.pty")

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

    master = m
    shellPid = pid
    running = true
    let src = DispatchSource.makeReadSource(fileDescriptor: m, queue: queue)
    src.setEventHandler { [weak self] in self?.readAvailable() }
    src.setCancelHandler { close(m) }
    source = src
    src.resume()
    return true
  }

  private func readAvailable() {
    var buffer = [UInt8](repeating: 0, count: 65536)
    let n = read(master, &buffer, buffer.count)
    if n > 0 {
      let chunk = Array(buffer[0..<n])
      DispatchQueue.main.async { [weak self] in self?.onData?(chunk) }
    } else if n == 0 || (errno != EAGAIN && errno != EINTR) {
      master = -1
      source?.cancel()  // the program closed its end
    }
  }

  func send(_ bytes: [UInt8]) {
    guard running, master >= 0, !bytes.isEmpty else { return }
    queue.async { [weak self] in
      guard let self, self.master >= 0 else { return }
      let fd = self.master
      var offset = 0
      while offset < bytes.count {
        let n = bytes[offset...].withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        if n > 0 { offset += n } else if n < 0 && (errno == EAGAIN || errno == EINTR) { usleep(1000) } else { break }
      }
    }
  }

  func resize(cols: Int, rows: Int) {
    guard master >= 0 else { return }
    var size = winsize(ws_row: UInt16(rows), ws_col: UInt16(cols), ws_xpixel: 0, ws_ypixel: 0)
    _ = ioctl(master, TIOCSWINSZ, &size)
  }

  /// Collects the exit status if the program has ended.
  func poll() -> Int32? {
    guard running else { return nil }
    var status: Int32 = 0
    guard waitpid(shellPid, &status, WNOHANG) == shellPid else { return nil }
    running = false
    source?.cancel()
    source = nil
    return status
  }

  deinit {
    source?.cancel()
  }
}
