import AppKit
import Foundation
import KitbagCore
import SwiftUI

/// Manages GitHub CLI (`gh`) accounts: status, multi-account quick switch, browser/token login, and logout.
@MainActor
final class GitHubModel: ObservableObject {
  typealias Account = GitHubAccount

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
  private var loginProcess: ProgramRun?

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
    for host in accounts.map(\.host) {  // sorted, github.com first
      if let active = accounts.first(where: { $0.host == host && $0.active }),
        let other = quickSwitchTarget(for: host)
      {
        return (active, other)
      }
    }
    return nil
  }

  /// Exposed for unit testing quick-switch behavior without invoking the real `gh` binary.
  func setAccountsForTesting(_ list: [Account]) { accounts = list }

  func recordPrevious(login: String, host: String) {
    var map = previousByHost
    map[host] = login
    previousByHost = map
  }

  // MARK: CLI discovery

  func dismissError() { lastError = nil }

  private func echo(_ text: String) { TerminalModel.shared.echo(text) }
  private func succeed(_ message: String) { Toast.shared.show(message) }
  private func fail(_ message: String) {
    lastError = message
    Toast.shared.show(message, error: true)
  }

  private func gh(
    _ args: [String], stdin: String? = nil, show: Bool = false, timeout: TimeInterval? = 20
  ) async -> Shell.Result? {
    guard let bin = githubProgram() else { return nil }
    if show { echo("$ gh \(args.joined(separator: " "))\n") }
    let input = stdin.map { CommandInput.text(text: $0) } ?? .nothing
    let hear: Shell.OutputHandler = { TerminalModel.shared.echo($0) }
    return await Shell.run(
      bin, args, env: githubEnvironment(), input: input, timeout: timeout, onOutput: show ? hear : nil)
  }

  // MARK: State refresh

  func refresh() async {
    guard let bin = githubProgram() else {
      installed = false
      cliVersion = nil
      accounts = []
      return
    }
    installed = true
    if cliVersion == nil { cliVersion = await Shell.work("gh --version") { _ in githubVersion(program: bin) } }
    if let found = await Shell.work("gh auth status", { _ in githubAccounts(program: bin) }) {
      accounts = found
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
          (r?.output).flatMap(errorLine)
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
    guard isGithubHost(host: host) else {
      fail(String(localized: "Enter a valid GitHub hostname, e.g. github.com."))
      return
    }
    guard let bin = githubProgram() else {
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
          self.fail(errorLine(output: result.output) ?? String(localized: "GitHub login failed."))
        }
      }
      self.busy = nil
    }
  }

  func cancelLogin() {
    busy = nil
    pendingWebLogin = nil
    loginProcess?.stop()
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
    guard isGithubHost(host: host) else {
      fail(String(localized: "Enter a valid GitHub hostname, e.g. github.com."))
      return
    }
    run("login") {
      self.echo("$ gh auth login --hostname \(host) --git-protocol \(gitProtocol.rawValue) --with-token\n")
      let r = await self.gh(
        ["auth", "login", "--hostname", host, "--git-protocol", gitProtocol.rawValue, "--with-token"],
        stdin: token + "\n", show: false, timeout: 20)
      guard r?.ok == true else {
        self.fail((r?.output).flatMap(errorLine) ?? String(localized: "Token sign-in failed."))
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
          (r?.output).flatMap(errorLine)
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
          (r?.output).flatMap(errorLine) ?? String(localized: "Couldn't configure git credentials."))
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

  /// Runs `gh auth login --web`, and shows its one-time code and page as soon as it prints them.
  private func runWebLoginProcess(bin: String, args: [String], host: String) async -> Shell.Result? {
    let process = ProgramRun()
    loginProcess = process
    // BROWSER: gh would open a second tab next to the one opened here.
    let env = githubEnvironment().merging(["BROWSER": "/usr/bin/true"]) { $1 }
    var printed = ""
    return await Shell.run(
      bin, args, env: env, input: .onPrompt(prompt: "press enter", reply: "\n"), handle: process
    ) { [weak self] chunk in
      guard let self else { return }
      self.echo(chunk)
      printed += chunk
      guard self.pendingWebLogin == nil, self.loginProcess === process,
        let found = githubDeviceCode(output: printed)
      else { return }
      let url = found.url ?? "https://\(host)/login/device"
      NSPasteboard.general.clearContents()
      NSPasteboard.general.setString(found.code, forType: .string)
      self.pendingWebLogin = PendingWebLogin(code: found.code, url: url, host: host)
      if let page = URL(string: url) { NSWorkspace.shared.open(page) }
    }
  }

  static func normalizedHost(_ raw: String) -> String {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    return trimmed.isEmpty ? "github.com" : trimmed
  }
}

extension GitHubAccount: Identifiable {
  public var id: String { "\(host)/\(login)" }
  var isHealthy: Bool { state == "success" }
  var isDefaultHost: Bool { host == "github.com" }
  var profileURL: URL? { URL(string: "https://\(host)/\(login)") }
}
