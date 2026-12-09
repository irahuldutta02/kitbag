import AppKit
import Foundation
import KitbagCore
import SwiftUI

/// Manages GitHub CLI (`gh`) accounts: status, multi-account quick switch, browser/token login, and logout.
@MainActor
final class GitHubModel: ObservableObject {
  struct Account: Identifiable, Equatable, Sendable {
    let host: String
    let login: String
    let active: Bool
    let state: String
    let gitProtocol: String
    let tokenSource: String
    let scopes: String

    var id: String { "\(host)/\(login)" }
    var isHealthy: Bool { state == "success" }
    var isDefaultHost: Bool { host == "github.com" }
    var profileURL: URL? { URL(string: "https://\(host)/\(login)") }
  }

  enum GitProtocol: String, CaseIterable, Identifiable {
    case https, ssh
    var id: String { rawValue }
    var label: String { rawValue.uppercased() }
  }

  struct PendingWebLogin: Equatable {
    let code: String
    let url: String
    let host: String
  }

  @Published private(set) var installed = false
  @Published private(set) var cliVersion: String?
  @Published private(set) var accounts: [Account] = []
  @Published private(set) var busy: String?
  @Published private(set) var pendingWebLogin: PendingWebLogin?
  @Published private(set) var lastError: String?
  @Published var showAddAccount = false

  var isBusy: Bool { busy != nil }

  private let defaults: UserDefaults
  private static let previousKey = "kitbag.devtools.github.previousByHost"
  private static let envPath =
    "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
  private var loginProcess: Process?

  init(defaults: UserDefaults = .standard) {
    self.defaults = defaults
  }

  // MARK: Quick-switch helpers

  var activeAccount: Account? {
    accounts.first { $0.isDefaultHost && $0.active } ?? accounts.first { $0.active }
  }

  private var previousByHost: [String: String] {
    get { defaults.dictionary(forKey: Self.previousKey) as? [String: String] ?? [:] }
    set { defaults.set(newValue, forKey: Self.previousKey) }
  }

  /// Picks the account to quick-switch to on `host`: for 2 accounts it's always the other one;
  /// for 3+ accounts it prefers the previously active account so one click flips back and forth.
  func quickSwitchTarget(for host: String = "github.com") -> Account? {
    let sameHost = accounts.filter { $0.host == host }
    guard sameHost.count >= 2, let current = sameHost.first(where: \.active) else { return nil }
    let others = sameHost.filter { $0.login != current.login }
    if let prev = previousByHost[host], let match = others.first(where: { $0.login == prev }) {
      return match
    }
    return others.first
  }

  /// The active account and its quick-switch partner (preferring github.com, then any other host).
  var quickSwitchPair: (active: Account, other: Account)? {
    let hosts = Self.orderedHosts(accounts)
    for host in hosts {
      if let active = accounts.first(where: { $0.host == host && $0.active }),
        let other = quickSwitchTarget(for: host)
      {
        return (active, other)
      }
    }
    return nil
  }

  /// Exposed for unit testing quick-switch behavior without invoking the real `gh` binary.
  func setAccountsForTesting(_ list: [Account]) {
    accounts = Self.sortAccounts(list)
  }

  func recordPrevious(login: String, host: String) {
    var map = previousByHost
    map[host] = login
    previousByHost = map
  }

  // MARK: CLI discovery

  private var ghBinary: String? {
    let candidates = ["/opt/homebrew/bin/gh", "/usr/local/bin/gh", "/usr/bin/gh"]
    if let found = candidates.first(where: FileManager.default.isExecutableFile) {
      return found
    }
    let pathDirs = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":")
    for dir in pathDirs {
      let full = "\(dir)/gh"
      if FileManager.default.isExecutableFile(atPath: full) { return full }
    }
    return nil
  }

  func dismissError() { lastError = nil }

  private func echo(_ text: String) { TerminalModel.shared.echo(text) }
  private func succeed(_ message: String) { Toast.shared.show(message) }
  private func fail(_ message: String) {
    lastError = message
    Toast.shared.show(message, error: true)
  }

  private struct CmdResult: Sendable {
    let status: Int32
    let output: String
    var ok: Bool { status == 0 }
  }

  private func gh(
    _ args: [String], stdin: String? = nil, show: Bool = false, timeout: TimeInterval? = 20
  ) async -> CmdResult? {
    guard let bin = ghBinary else { return nil }
    if show { echo("$ gh \(args.joined(separator: " "))\n") }
    if let stdin {
      return await Self.runWithInput(bin, args, input: stdin, env: ["PATH": Self.envPath], timeout: timeout)
    }
    guard show else {
      guard let r = await Shell.run(bin, args, env: ["PATH": Self.envPath], timeout: timeout) else { return nil }
      return CmdResult(status: r.status, output: r.output)
    }
    let handler: @MainActor @Sendable (String) -> Void = { text in
      TerminalModel.shared.echo(text)
    }
    guard let r = await Shell.run(bin, args, env: ["PATH": Self.envPath], timeout: timeout, onOutput: handler) else {
      return nil
    }
    return CmdResult(status: r.status, output: r.output)
  }

  // MARK: State refresh

  func refresh() async {
    guard let bin = ghBinary else {
      installed = false
      cliVersion = nil
      accounts = []
      return
    }
    installed = true

    if cliVersion == nil, let vr = await Shell.run(bin, ["--version"], env: ["PATH": Self.envPath], timeout: 5), vr.ok {
      cliVersion = Self.parseVersion(vr.output)
    }

    // Prefer structured JSON output (gh >= 2.67); fall back to text parsing for older versions.
    if let r = await gh(["auth", "status", "--json", "hosts", "--no-refresh"], timeout: 10),
      r.ok, let parsed = Self.parseStatusJSON(r.output)
    {
      accounts = Self.sortAccounts(parsed)
      lastError = nil
      return
    }

    if let r = await gh(["auth", "status"], timeout: 10) {
      accounts = Self.sortAccounts(Self.parseStatusText(r.output))
      lastError = nil
    }
  }

  // MARK: Account switching

  func quickSwitch() {
    guard let pair = quickSwitchPair else { return }
    switchAccount(pair.other)
  }

  func switchAccount(_ target: Account) {
    guard !target.active else { return }
    let previousActive = accounts.first { $0.host == target.host && $0.active }?.login
    run("switch:\(target.id)") {
      let r = await self.gh(
        ["auth", "switch", "--hostname", target.host, "--user", target.login], show: true)
      guard r?.ok == true else {
        self.fail(
          Self.firstErrorLine(r?.output)
            ?? String(localized: "Couldn't switch to @\(target.login)."))
        return
      }
      if let previousActive, previousActive != target.login {
        self.recordPrevious(login: previousActive, host: target.host)
      }
      // Keep git's credential helper in sync with the active gh account.
      _ = await self.gh(["auth", "setup-git", "--hostname", target.host], show: false, timeout: 10)
      self.lastError = nil
      self.succeed(String(localized: "Switched GitHub to @\(target.login)"))
    }
  }

  // MARK: Login & Logout

  /// Starts `gh auth login --web`, copies the one-time device code, opens the browser, and waits for completion.
  func loginWithWeb(host rawHost: String = "github.com", gitProtocol: GitProtocol = .https) {
    let host = Self.normalizedHost(rawHost)
    guard Self.isValidHost(host) else {
      fail(String(localized: "Enter a valid GitHub hostname, e.g. github.com."))
      return
    }
    guard let bin = ghBinary else {
      fail(String(localized: "GitHub CLI (gh) isn't installed."))
      return
    }
    guard busy == nil else { return }
    busy = "login"
    lastError = nil
    pendingWebLogin = nil

    Task {
      let args = [
        "auth", "login",
        "--hostname", host,
        "--git-protocol", gitProtocol.rawValue,
        "--web",
        "--skip-ssh-key",
      ]
      self.echo("$ gh \(args.joined(separator: " "))\n")
      let result = await self.runWebLoginProcess(bin: bin, args: args, host: host)
      self.pendingWebLogin = nil
      self.loginProcess = nil
      if result?.ok == true {
        _ = await self.gh(["auth", "setup-git", "--hostname", host], show: false, timeout: 10)
        self.lastError = nil
        await self.refresh()
        if let active = self.accounts.first(where: { $0.host == host && $0.active }) {
          self.succeed(String(localized: "Signed in to GitHub as @\(active.login)"))
        } else {
          self.succeed(String(localized: "Signed in to GitHub"))
        }
      } else if let result, !result.output.isEmpty {
        // Don't show an error toast if the user cancelled the login.
        if self.busy != nil {
          self.fail(Self.firstErrorLine(result.output) ?? String(localized: "GitHub login failed."))
        }
      }
      self.busy = nil
    }
  }

  func cancelLogin() {
    busy = nil
    pendingWebLogin = nil
    if let p = loginProcess, p.isRunning { p.terminate() }
    loginProcess = nil
  }

  /// Signs in using a Personal Access Token piped over stdin (never placed in command arguments or logs).
  func loginWithToken(
    _ rawToken: String, host rawHost: String = "github.com", gitProtocol: GitProtocol = .https
  ) {
    let token = rawToken.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !token.isEmpty else {
      fail(String(localized: "Paste a GitHub personal access token first."))
      return
    }
    let host = Self.normalizedHost(rawHost)
    guard Self.isValidHost(host) else {
      fail(String(localized: "Enter a valid GitHub hostname, e.g. github.com."))
      return
    }
    run("login") {
      self.echo("$ gh auth login --hostname \(host) --git-protocol \(gitProtocol.rawValue) --with-token\n")
      let r = await self.gh(
        ["auth", "login", "--hostname", host, "--git-protocol", gitProtocol.rawValue, "--with-token"],
        stdin: token + "\n", show: false, timeout: 20)
      guard r?.ok == true else {
        self.fail(Self.firstErrorLine(r?.output) ?? String(localized: "Token sign-in failed."))
        return
      }
      _ = await self.gh(["auth", "setup-git", "--hostname", host], show: false, timeout: 10)
      self.lastError = nil
      await self.refresh()
      if let active = self.accounts.first(where: { $0.host == host && $0.active }) {
        self.succeed(String(localized: "Signed in to GitHub as @\(active.login)"))
      } else {
        self.succeed(String(localized: "Signed in to GitHub"))
      }
    }
  }

  func logout(_ account: Account) {
    guard
      Shell.confirm(
        String(localized: "Log out @\(account.login)?"),
        String(localized: "This removes @\(account.login) on \(account.host) from GitHub CLI."),
        action: String(localized: "Log out"))
    else { return }
    run("logout:\(account.id)") {
      self.echo("$ gh auth logout --hostname \(account.host) --user \(account.login)\n")
      let r = await self.gh(
        ["auth", "logout", "--hostname", account.host, "--user", account.login],
        stdin: "Y\n", show: false, timeout: 20)
      if r?.ok == true {
        self.lastError = nil
        self.succeed(String(localized: "Logged out @\(account.login)"))
      } else {
        self.fail(
          Self.firstErrorLine(r?.output)
            ?? String(localized: "Couldn't log out @\(account.login)."))
      }
    }
  }

  func setupGit(host: String? = nil) {
    run("setup-git") {
      var args = ["auth", "setup-git"]
      if let host { args += ["--hostname", host] }
      let r = await self.gh(args, show: true, timeout: 15)
      if r?.ok == true {
        self.lastError = nil
        self.succeed(String(localized: "Configured git to use GitHub CLI"))
      } else {
        self.fail(
          Self.firstErrorLine(r?.output) ?? String(localized: "Couldn't configure git credentials."))
      }
    }
  }

  // MARK: CLI Install / Uninstall

  func installCLI() {
    guard let brew = Shell.brewPath else {
      if let url = URL(string: "https://cli.github.com") { NSWorkspace.shared.open(url) }
      fail(String(localized: "Homebrew isn't installed. Opened cli.github.com instead."))
      return
    }
    run("install") {
      self.echo("$ brew install gh\n")
      let handler: @MainActor @Sendable (String) -> Void = { text in TerminalModel.shared.echo(text) }
      let r = await Shell.run(brew, ["install", "gh"], env: ["NONINTERACTIVE": "1"], onOutput: handler)
      if r?.ok == true {
        self.lastError = nil
        self.succeed(String(localized: "GitHub CLI installed"))
      } else {
        self.fail(String(localized: "Couldn't install GitHub CLI. See the terminal for details."))
      }
    }
  }

  func uninstallCLI() {
    guard
      Shell.confirm(
        String(localized: "Uninstall GitHub CLI?"),
        String(localized: "Removes the `gh` binary via Homebrew."),
        action: String(localized: "Uninstall"))
    else { return }
    guard let brew = Shell.brewPath else {
      fail(String(localized: "Homebrew isn't installed."))
      return
    }
    run("uninstall") {
      self.echo("$ brew uninstall gh\n")
      let handler: @MainActor @Sendable (String) -> Void = { text in TerminalModel.shared.echo(text) }
      let r = await Shell.run(brew, ["uninstall", "gh"], env: ["NONINTERACTIVE": "1"], onOutput: handler)
      if r?.ok == true {
        self.cliVersion = nil
        self.lastError = nil
        self.succeed(String(localized: "GitHub CLI uninstalled"))
      } else {
        self.fail(String(localized: "Couldn't uninstall GitHub CLI. See the terminal for details."))
      }
    }
  }

  // MARK: Helpers

  private func run(_ key: String, _ work: @escaping () async -> Void) {
    guard busy == nil else { return }
    busy = key
    Task {
      await work()
      await refresh()
      busy = nil
    }
  }

  private final class OutputAccumulator: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    var sentEnter = false
    var openedBrowser = false

    func append(_ chunk: Data) -> String {
      lock.lock()
      defer { lock.unlock() }
      data.append(chunk)
      return String(decoding: data, as: UTF8.self)
    }

    var text: String {
      lock.lock()
      defer { lock.unlock() }
      return String(decoding: data, as: UTF8.self)
    }
  }

  private func runWebLoginProcess(bin: String, args: [String], host: String) async -> CmdResult? {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: bin)
    process.arguments = args
    // Set BROWSER=/usr/bin/true so gh doesn't open a duplicate browser tab when we open it ourselves.
    process.environment = ProcessInfo.processInfo.environment.merging(
      ["PATH": Self.envPath, "BROWSER": "/usr/bin/true"]
    ) { $1 }

    let stdinPipe = Pipe()
    let outPipe = Pipe()
    process.standardInput = stdinPipe
    process.standardOutput = outPipe
    process.standardError = outPipe
    loginProcess = process

    let acc = OutputAccumulator()
    return await withCheckedContinuation { cont in
      DispatchQueue.global().async { [weak self] in
        outPipe.fileHandleForReading.readabilityHandler = { h in
          let d = h.availableData
          if d.isEmpty {
            h.readabilityHandler = nil
            return
          }
          let chunk = String(decoding: d, as: UTF8.self)
          let full = acc.append(d)
          if !acc.sentEnter && full.localizedCaseInsensitiveContains("press enter") {
            acc.sentEnter = true
            stdinPipe.fileHandleForWriting.write(Data("\n".utf8))
            try? stdinPipe.fileHandleForWriting.close()
          }
          Task { @MainActor in
            guard let self else { return }
            self.echo(chunk)
            if let parsed = Self.parseDeviceCode(full) {
              let url = parsed.url ?? "https://\(host)/login/device"
              if self.pendingWebLogin?.code != parsed.code {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(parsed.code, forType: .string)
                self.pendingWebLogin = PendingWebLogin(code: parsed.code, url: url, host: host)
              }
              if !acc.openedBrowser, let target = URL(string: url) {
                acc.openedBrowser = true
                NSWorkspace.shared.open(target)
              }
            }
          }
        }
        do {
          try process.run()
        } catch {
          outPipe.fileHandleForReading.readabilityHandler = nil
          return cont.resume(returning: nil)
        }
        process.waitUntilExit()
        outPipe.fileHandleForReading.readabilityHandler = nil
        let rest = outPipe.fileHandleForReading.readDataToEndOfFile()
        if !rest.isEmpty { _ = acc.append(rest) }
        cont.resume(returning: CmdResult(status: process.terminationStatus, output: acc.text))
      }
    }
  }

  private static func runWithInput(
    _ path: String, _ args: [String], input: String, env: [String: String], timeout: TimeInterval?
  ) async -> CmdResult? {
    await withCheckedContinuation { cont in
      DispatchQueue.global().async {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        p.environment = ProcessInfo.processInfo.environment.merging(env) { $1 }
        let inPipe = Pipe()
        let outPipe = Pipe()
        p.standardInput = inPipe
        p.standardOutput = outPipe
        p.standardError = outPipe
        let acc = OutputAccumulator()
        outPipe.fileHandleForReading.readabilityHandler = { h in
          let d = h.availableData
          if d.isEmpty { h.readabilityHandler = nil; return }
          _ = acc.append(d)
        }
        do {
          try p.run()
        } catch {
          outPipe.fileHandleForReading.readabilityHandler = nil
          return cont.resume(returning: nil)
        }
        inPipe.fileHandleForWriting.write(Data(input.utf8))
        try? inPipe.fileHandleForWriting.close()
        let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
        if let timeout { DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer) }
        p.waitUntilExit()
        killer.cancel()
        outPipe.fileHandleForReading.readabilityHandler = nil
        let rest = outPipe.fileHandleForReading.readDataToEndOfFile()
        if !rest.isEmpty { _ = acc.append(rest) }
        cont.resume(returning: CmdResult(status: p.terminationStatus, output: acc.text))
      }
    }
  }

  // MARK: Pure parsing (unit tested)

  private struct StatusPayload: Decodable {
    let hosts: [String: [StatusEntry]]?
  }

  private struct StatusEntry: Decodable {
    let state: String?
    let active: Bool?
    let host: String?
    let login: String?
    let tokenSource: String?
    let scopes: String?
    let gitProtocol: String?
  }

  /// Parses `gh auth status --json hosts` output. Returns nil if the output isn't valid JSON.
  static func parseStatusJSON(_ output: String) -> [Account]? {
    guard let data = output.data(using: .utf8),
      let payload = try? JSONDecoder().decode(StatusPayload.self, from: data)
    else { return nil }
    var result: [Account] = []
    for (hostKey, entries) in payload.hosts ?? [:] {
      for e in entries {
        guard let login = e.login, !login.isEmpty else { continue }
        result.append(
          Account(
            host: e.host ?? hostKey,
            login: login,
            active: e.active ?? false,
            state: e.state ?? "unknown",
            gitProtocol: e.gitProtocol ?? "",
            tokenSource: e.tokenSource ?? "",
            scopes: e.scopes ?? ""))
      }
    }
    return result
  }

  /// Fallback parser for plain-text `gh auth status` output (for older `gh` versions without `--json`).
  static func parseStatusText(_ output: String) -> [Account] {
    var result: [Account] = []
    var currentHost: String?
    var currentLogin: String?
    var currentState = "success"
    var currentActive = false
    var currentProtocol = ""
    var currentSource = ""
    var currentScopes = ""

    func flush() {
      guard let host = currentHost, let login = currentLogin else { return }
      result.append(
        Account(
          host: host, login: login, active: currentActive, state: currentState,
          gitProtocol: currentProtocol, tokenSource: currentSource, scopes: currentScopes))
      currentLogin = nil
      currentState = "success"
      currentActive = false
      currentProtocol = ""
      currentSource = ""
      currentScopes = ""
    }

    for raw in output.split(separator: "\n", omittingEmptySubsequences: false) {
      let line = String(raw)
      let trimmed = line.trimmingCharacters(in: .whitespaces)
      if trimmed.isEmpty { continue }

      // Host header has no leading whitespace and looks like a hostname (e.g. "github.com").
      if !line.hasPrefix(" ") && !line.hasPrefix("\t") && isValidHost(trimmed) {
        flush()
        currentHost = trimmed
        continue
      }

      if trimmed.contains("Logged in to ") && trimmed.contains(" account ") {
        flush()
        let parts = trimmed.components(separatedBy: " account ")
        if let right = parts.last {
          let tokens = right.split(separator: " ")
          if let user = tokens.first { currentLogin = String(user) }
          if let open = right.firstIndex(of: "("), let close = right.lastIndex(of: ")"), open < close {
            currentSource = String(right[right.index(after: open)..<close])
          }
        }
        currentState = trimmed.contains("✓") ? "success" : "error"
        continue
      }

      if trimmed.hasPrefix("- Active account:") {
        let val = trimmed.replacingOccurrences(of: "- Active account:", with: "")
          .trimmingCharacters(in: .whitespaces).lowercased()
        currentActive = val == "true"
      } else if trimmed.hasPrefix("- Git operations protocol:") {
        currentProtocol = trimmed.replacingOccurrences(of: "- Git operations protocol:", with: "")
          .trimmingCharacters(in: .whitespaces)
      } else if trimmed.hasPrefix("- Token scopes:") {
        currentScopes = trimmed.replacingOccurrences(of: "- Token scopes:", with: "")
          .trimmingCharacters(in: .whitespaces)
          .replacingOccurrences(of: "'", with: "")
      }
    }
    flush()
    return result
  }

  /// Extracts the one-time OAuth device code (e.g. `ABCD-1234`) and verification URL from `gh auth login --web`.
  static func parseDeviceCode(_ output: String) -> (code: String, url: String?)? {
    guard let codeRange = output.range(of: #"\b[A-Z0-9]{4}-[A-Z0-9]{4}\b"#, options: .regularExpression) else {
      return nil
    }
    let code = String(output[codeRange])
    var url: String?
    if let urlRange = output.range(of: #"https://[^\s]+"#, options: .regularExpression) {
      url = String(output[urlRange]).trimmingCharacters(in: CharacterSet(charactersIn: ".,)"))
    }
    return (code, url)
  }

  static func parseVersion(_ output: String) -> String? {
    guard let range = output.range(of: #"\d+\.\d+\.\d+"#, options: .regularExpression) else {
      return nil
    }
    return String(output[range])
  }

  static func normalizedHost(_ raw: String) -> String {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    return trimmed.isEmpty ? "github.com" : trimmed
  }

  static func isValidHost(_ host: String) -> Bool {
    host.range(of: #"^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$"#, options: .regularExpression) != nil
      && host.contains(".")
  }

  static func orderedHosts(_ accounts: [Account]) -> [String] {
    var seen = Set<String>()
    var hosts: [String] = []
    for a in accounts where seen.insert(a.host).inserted {
      hosts.append(a.host)
    }
    return hosts.sorted { a, b in
      if a == "github.com" { return true }
      if b == "github.com" { return false }
      return a.localizedCaseInsensitiveCompare(b) == .orderedAscending
    }
  }

  static func sortAccounts(_ accounts: [Account]) -> [Account] {
    accounts.sorted { a, b in
      if a.host != b.host {
        if a.host == "github.com" { return true }
        if b.host == "github.com" { return false }
        return a.host.localizedCaseInsensitiveCompare(b.host) == .orderedAscending
      }
      if a.active != b.active { return a.active }
      return a.login.localizedCaseInsensitiveCompare(b.login) == .orderedAscending
    }
  }

  static func firstErrorLine(_ output: String?) -> String? {
    guard let output else { return nil }
    let lines = output.split(separator: "\n")
      .map { $0.trimmingCharacters(in: .whitespaces) }
      .filter { !$0.isEmpty }
    return lines.first { $0.lowercased().contains("error") || $0.lowercased().contains("failed") }
      ?? lines.last
  }
}
