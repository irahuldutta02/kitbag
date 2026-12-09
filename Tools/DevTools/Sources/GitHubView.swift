import AppKit
import KitbagCore
import SwiftUI

/// Quick GitHub CLI account switcher and manager inside the Dev Tools tab.
struct GitHubCard: View {
  @ObservedObject var model: GitHubModel
  let copy: (String) -> Void
  @StateObject private var showAdvanced = UIBox(false)
  @StateObject private var hostDraft = UIBox("github.com")
  @StateObject private var tokenDraft = UIBox("")
  @StateObject private var proto = UIBox(GitHubModel.GitProtocol.https)
  @StateObject private var copiedCode = UIBox(false)

  var body: some View {
    VStack(spacing: 0) {
      header
      if !model.installed {
        notInstalledRow
      } else {
        if let pending = model.pendingWebLogin {
          pendingLoginBanner(pending)
          if !model.accounts.isEmpty { Divider().opacity(0.45).padding(.vertical, 6) }
        } else if model.showAddAccount {
          inlineAddForm
          if !model.accounts.isEmpty { Divider().opacity(0.45).padding(.vertical, 6) }
        }

        if model.accounts.isEmpty && model.pendingWebLogin == nil && !model.showAddAccount {
          emptyRow
        } else {
          ForEach(Array(model.accounts.enumerated()), id: \.element.id) { i, account in
            if i > 0 { Divider().opacity(0.45).padding(.vertical, 6) }
            accountRow(account)
          }
        }
      }

      if let err = model.lastError {
        HStack(alignment: .top, spacing: 6) {
          Text(err)
            .font(.caption)
            .foregroundStyle(KitbagUI.danger)
            .frame(maxWidth: .infinity, alignment: .leading)
          Button { model.dismissError() } label: {
            Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary)
          }
          .buttonStyle(.plain)
          .help("Dismiss")
          .accessibilityLabel("Dismiss error")
        }
        .padding(.top, 8)
      }
    }
    .card(padding: 11)
  }

  // MARK: Header

  private var header: some View {
    HStack(spacing: 5) {
      SectionEyebrow("GitHub")
      Spacer(minLength: 4)
      if model.installed, let pair = model.quickSwitchPair {
        Button {
          model.quickSwitch()
        } label: {
          HStack(spacing: 4) {
            Image(systemName: "arrow.left.arrow.right")
              .font(.system(size: 9.5, weight: .semibold))
              .foregroundStyle(.secondary)
            Text("@\(pair.other.login)")
              .font(.caption2.weight(.semibold))
              .lineLimit(1)
          }
          .foregroundStyle(.primary)
          .padding(.horizontal, 8)
          .padding(.vertical, 3.5)
          .background(Color.primary.opacity(0.07), in: Capsule())
          .overlay(Capsule().strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5))
        }
        .buttonStyle(.plain)
        .capsuleHoverHighlight()
        .disabled(model.isBusy)
        .help("Quick switch to @\(pair.other.login)")
      }
      if model.installed {
        Button {
          model.showAddAccount.toggle()
        } label: {
          Image(systemName: model.showAddAccount ? "xmark" : "plus")
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.secondary)
            .frame(width: 22, height: 22)
            .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
        .hoverHighlight(cornerRadius: 6)
        .disabled(model.pendingWebLogin != nil)
        .help(model.showAddAccount ? "Close sign-in" : "Add GitHub account")

        Button {
          Task { await model.refresh() }
        } label: {
          Image(systemName: "arrow.clockwise")
            .font(.system(size: 10.5, weight: .medium))
            .foregroundStyle(.secondary)
            .frame(width: 22, height: 22)
            .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
        .hoverHighlight(cornerRadius: 6)
        .disabled(model.isBusy)
        .help("Refresh GitHub accounts")
      }
    }
    .padding(.horizontal, 4)
    .padding(.bottom, 7)
  }

  // MARK: States

  private var notInstalledRow: some View {
    HStack(spacing: 10) {
      ServiceIcon(id: "github", symbol: "person.crop.circle.fill", tint: .secondary, size: 29)
      VStack(alignment: .leading, spacing: 1.5) {
        Text("GitHub CLI").font(.callout.weight(.medium))
        Text("Install `gh` to manage accounts")
          .font(.caption)
          .foregroundStyle(.secondary)
          .lineLimit(1)
      }
      Spacer(minLength: 6)
      if model.busy == "install" {
        ProgressView().controlSize(.small)
      } else {
        Button("Install") { model.installCLI() }
          .controlSize(.small)
          .disabled(model.isBusy)
      }
    }
    .padding(.horizontal, 4)
    .padding(.vertical, 2)
  }

  private var emptyRow: some View {
    HStack(spacing: 10) {
      ServiceIcon(id: "github", symbol: "person.crop.circle.fill", tint: .secondary, size: 29)
        .opacity(0.7)
      VStack(alignment: .leading, spacing: 1.5) {
        Text("No accounts signed in").font(.callout.weight(.medium))
        Text("Sign in with GitHub CLI")
          .font(.caption)
          .foregroundStyle(.secondary)
          .lineLimit(1)
      }
      Spacer(minLength: 6)
      Button("Sign in") {
        model.loginWithWeb()
      }
      .controlSize(.small)
      .disabled(model.isBusy)
    }
    .padding(.horizontal, 4)
    .padding(.vertical, 2)
  }

  private func pendingLoginBanner(_ pending: GitHubModel.PendingWebLogin) -> some View {
    VStack(alignment: .leading, spacing: 7) {
      HStack(spacing: 6) {
        ProgressView().controlSize(.small)
        Text("Enter code in browser")
          .font(.caption.weight(.semibold))
        Spacer()
        Button {
          model.cancelLogin()
        } label: {
          Image(systemName: "xmark")
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(.secondary)
            .frame(width: 20, height: 20)
        }
        .buttonStyle(.plain)
        .hoverHighlight(cornerRadius: 5)
        .help("Cancel sign-in")
      }
      HStack(spacing: 6) {
        Text(pending.code)
          .font(.system(.callout, design: .monospaced).weight(.bold))
          .textSelection(.enabled)
        Spacer()
        Button {
          copy(pending.code)
          copiedCode.value = true
          Task {
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            copiedCode.value = false
          }
        } label: {
          Label(
            copiedCode.value ? "Copied" : "Copy",
            systemImage: copiedCode.value ? "checkmark" : "doc.on.doc"
          )
          .font(.caption2.weight(.medium))
        }
        .controlSize(.small)

        if let url = URL(string: pending.url) {
          Button {
            NSWorkspace.shared.open(url)
          } label: {
            Image(systemName: "safari")
              .font(.system(size: 11.5))
          }
          .controlSize(.small)
          .help("Open \(pending.url)")
        }
      }
    }
    .padding(9)
    .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
    .overlay(
      RoundedRectangle(cornerRadius: 9, style: .continuous)
        .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
    )
    .padding(.horizontal, 2)
  }

  private var inlineAddForm: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack(spacing: 8) {
        Button {
          model.showAddAccount = false
          model.loginWithWeb(host: hostDraft.value, gitProtocol: proto.value)
        } label: {
          Label("Sign in with Browser", systemImage: "globe")
            .font(.caption.weight(.semibold))
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.regular)
        .disabled(model.isBusy)

        GitProtocolMenu(selection: $proto.value)
      }
      if hostDraft.value != "github.com" {
        Text("Signing in to \(hostDraft.value)")
          .font(.caption2).foregroundStyle(.secondary)
      }

      Button {
        showAdvanced.value.toggle()
      } label: {
        HStack(spacing: 4) {
          Image(systemName: showAdvanced.value ? "chevron.down" : "chevron.right")
            .font(.system(size: 8.5, weight: .semibold))
          Text("Token or Enterprise host")
            .font(.caption2.weight(.medium))
        }
        .foregroundStyle(.secondary)
      }
      .buttonStyle(.plain)

      if showAdvanced.value {
        GitHubInputField(
          symbol: "network", placeholder: "github.com", text: $hostDraft.value, compact: true)

        HStack(spacing: 6) {
          GitHubSecureField(
            symbol: "key", placeholder: "Personal access token", text: $tokenDraft.value,
            compact: true, onSubmit: submitToken)
          Button("Sign in", action: submitToken)
            .controlSize(.small)
            .disabled(
              model.isBusy
                || tokenDraft.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
      }
    }
    .padding(10)
    .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    .overlay(
      RoundedRectangle(cornerRadius: 10, style: .continuous)
        .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
    )
    .padding(.horizontal, 2)
  }

  private func submitToken() {
    let token = tokenDraft.value
    guard !model.isBusy, !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
    tokenDraft.value = ""
    model.showAddAccount = false
    model.loginWithToken(token, host: hostDraft.value, gitProtocol: proto.value)
  }

  // MARK: Account row

  private func accountRow(_ account: GitHubModel.Account) -> some View {
    let working = model.busy == "switch:\(account.id)" || model.busy == "logout:\(account.id)"
    let statusColor: Color =
      !account.isHealthy ? KitbagUI.danger : (account.active ? KitbagUI.success : .secondary)
    let protoSuffix = account.gitProtocol.isEmpty ? "" : " · \(account.gitProtocol)"
    let statusText: String =
      !account.isHealthy
      ? String(localized: "Needs re-auth")
      : (account.active ? String(localized: "Active") : String(localized: "Signed in")) + protoSuffix

    return HStack(spacing: 10) {
      ServiceIcon(id: "github", symbol: "person.crop.circle.fill", tint: .primary, size: 29)
        .opacity(account.active ? 1 : 0.55)

      VStack(alignment: .leading, spacing: 1.5) {
        HStack(spacing: 5) {
          Text("@\(account.login)")
            .font(.callout.weight(account.active ? .semibold : .medium))
            .lineLimit(1)
          if !account.isDefaultHost {
            Text(account.host)
              .font(.caption2)
              .foregroundStyle(.secondary)
              .padding(.horizontal, 5)
              .padding(.vertical, 1)
              .background(Color.primary.opacity(0.07), in: Capsule())
              .lineLimit(1)
          }
        }
        HStack(spacing: 4) {
          StatusDot(color: statusColor, active: account.active && account.isHealthy, size: 5.5)
          Text(statusText)
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
        }
      }

      Spacer(minLength: 6)

      if working {
        ProgressView().controlSize(.small)
      } else if account.active {
        Text("Active")
          .font(.caption2.weight(.semibold))
          .foregroundStyle(KitbagUI.success)
          .padding(.horizontal, 7)
          .padding(.vertical, 2.5)
          .background(KitbagUI.success.opacity(0.15), in: Capsule())
      } else {
        Button {
          model.switchAccount(account)
        } label: {
          Text("Switch")
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Color.primary.opacity(0.08), in: Capsule())
        }
        .buttonStyle(.plain)
        .capsuleHoverHighlight()
        .disabled(model.isBusy)
        .help("Switch active account to @\(account.login)")
      }

      Menu {
        if !account.active {
          Button("Switch to @\(account.login)") { model.switchAccount(account) }
        }
        Button("Copy username") { copy(account.login) }
        if let url = account.profileURL {
          Button("Open on GitHub") { NSWorkspace.shared.open(url) }
        }
        Button("Configure git credentials") { model.setupGit(host: account.host) }
        Divider()
        Button("Log out", role: .destructive) { model.logout(account) }
      } label: {
        Image(systemName: "ellipsis")
          .font(.system(size: 12))
          .foregroundStyle(.secondary)
          .frame(width: 22, height: 22)
          .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
      }
      .menuStyle(.borderlessButton)
      .menuIndicator(.hidden)
      .fixedSize()
      .disabled(model.isBusy)
    }
    .padding(.horizontal, 4)
    .padding(.vertical, 2)
    .hoverHighlight(cornerRadius: 8)
  }
}

/// Settings block for GitHub CLI (`gh`) inside Dev Tools Settings.
struct GitHubSettingsBlock: View {
  @ObservedObject var model: GitHubModel
  @StateObject private var hostDraft = UIBox("github.com")
  @StateObject private var tokenDraft = UIBox("")
  @StateObject private var proto = UIBox(GitHubModel.GitProtocol.https)
  @StateObject private var showToken = UIBox(false)

  private var subtitle: String {
    guard model.installed else { return String(localized: "gh isn't installed") }
    let ver = model.cliVersion.map { "gh \($0)" } ?? "gh"
    if let active = model.activeAccount {
      return "\(ver) · " + String(localized: "Active: @\(active.login)")
    }
    return "\(ver) · " + String(localized: "Not signed in")
  }

  var body: some View {
    SettingsBlock(
      title: "GitHub CLI",
      subtitle: subtitle,
      icon: { ServiceIcon(id: "github", symbol: "person.crop.circle.fill", tint: .primary, size: 36) },
      trailing: {
        if model.isBusy { ProgressView().controlSize(.small) }
        if model.installed {
          Button("Uninstall gh", role: .destructive) { model.uninstallCLI() }
            .controlSize(.small)
            .disabled(model.isBusy)
        } else {
          Button("Install gh") { model.installCLI() }
            .controlSize(.small)
            .disabled(model.isBusy)
        }
      },
      content: {
        if model.installed {
          BlockSection(title: "Accounts") {
            if model.accounts.isEmpty {
              Text("No GitHub accounts signed in yet.")
                .font(.callout)
                .foregroundStyle(.secondary)
            } else {
              ForEach(model.accounts) { account in
                settingsAccountRow(account)
              }
            }
          }

          BlockSection(title: "Add Account") {
            if let pending = model.pendingWebLogin {
              HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Code copied:")
                  .font(.callout)
                Text(pending.code)
                  .font(.system(.callout, design: .monospaced).weight(.bold))
                  .textSelection(.enabled)
                Spacer()
                if let url = URL(string: pending.url) {
                  Button("Open Browser") { NSWorkspace.shared.open(url) }
                    .controlSize(.small)
                }
                Button("Cancel", role: .destructive) { model.cancelLogin() }
                  .controlSize(.small)
              }
            } else {
              HStack(spacing: 8) {
                GitHubInputField(
                  symbol: "network", placeholder: "Host, e.g. github.com", text: $hostDraft.value)
                GitProtocolMenu(selection: $proto.value)
                Button {
                  model.loginWithWeb(host: hostDraft.value, gitProtocol: proto.value)
                } label: {
                  Label("Sign in with Browser", systemImage: "globe")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)
                .disabled(model.isBusy)
              }

              Button {
                showToken.value.toggle()
              } label: {
                HStack(spacing: 4) {
                  Image(systemName: showToken.value ? "chevron.down" : "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
                  Text("Or sign in with a Personal Access Token")
                    .font(.caption)
                }
                .foregroundStyle(.secondary)
              }
              .buttonStyle(.plain)

              if showToken.value {
                HStack(spacing: 8) {
                  GitHubSecureField(
                    symbol: "key", placeholder: "Personal access token (classic)",
                    text: $tokenDraft.value, onSubmit: submitToken)
                  Button("Sign in with Token", action: submitToken)
                    .controlSize(.regular)
                    .disabled(
                      model.isBusy
                        || tokenDraft.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
              }
            }
          }

          BlockSection(title: "Git Integration") {
            HStack(spacing: 8) {
              Text("Use GitHub CLI as git's credential helper")
                .font(.callout)
              Spacer()
              Button("Configure git") { model.setupGit() }
                .controlSize(.small)
                .disabled(model.isBusy || model.accounts.isEmpty)
            }
          }
        }
      })
  }

  private func settingsAccountRow(_ account: GitHubModel.Account) -> some View {
    HStack(spacing: 8) {
      StatusDot(
        color: !account.isHealthy ? KitbagUI.danger : (account.active ? KitbagUI.success : .secondary),
        active: account.active && account.isHealthy,
        size: 6)
      Text("@\(account.login)")
        .font(.callout.weight(account.active ? .semibold : .regular))
      if !account.isDefaultHost {
        Text(account.host)
          .font(.caption)
          .foregroundStyle(.secondary)
      }
      if !account.gitProtocol.isEmpty {
        Text(account.gitProtocol)
          .font(.caption2)
          .foregroundStyle(.secondary)
          .padding(.horizontal, 5)
          .padding(.vertical, 1)
          .background(Color.primary.opacity(0.06), in: Capsule())
      }
      if account.active {
        Text("Active")
          .font(.caption2.weight(.semibold))
          .foregroundStyle(KitbagUI.success)
          .padding(.horizontal, 6)
          .padding(.vertical, 2)
          .background(KitbagUI.success.opacity(0.15), in: Capsule())
      }
      Spacer()
      if !account.active {
        Button("Switch") { model.switchAccount(account) }
          .controlSize(.small)
          .disabled(model.isBusy)
      }
      Button {
        model.logout(account)
      } label: {
        Image(systemName: "trash")
      }
      .buttonStyle(.borderless)
      .foregroundStyle(KitbagUI.danger)
      .help("Log out @\(account.login)")
      .disabled(model.isBusy)
      .accessibilityLabel("Log out @\(account.login)")
    }
  }

  private func submitToken() {
    let token = tokenDraft.value
    guard !model.isBusy, !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
    tokenDraft.value = ""
    model.loginWithToken(token, host: hostDraft.value, gitProtocol: proto.value)
  }
}

// MARK: Shared styled inputs (matches InstallField in DevToolsView)

private struct GitProtocolMenu: View {
  @Binding var selection: GitHubModel.GitProtocol

  var body: some View {
    Menu {
      ForEach(GitHubModel.GitProtocol.allCases) { p in
        Button {
          selection = p
        } label: {
          if selection == p {
            Label(p.label, systemImage: "checkmark")
          } else {
            Text(p.label)
          }
        }
      }
    } label: {
      HStack(spacing: 4) {
        Text(selection.label)
          .font(.caption.weight(.semibold))
        Image(systemName: "chevron.up.chevron.down")
          .font(.system(size: 8.5, weight: .semibold))
          .foregroundStyle(.secondary)
      }
      .padding(.horizontal, 9)
      .padding(.vertical, 5.5)
      .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
      .overlay(
        RoundedRectangle(cornerRadius: 8, style: .continuous)
          .strokeBorder(Color.primary.opacity(0.1), lineWidth: 0.5)
      )
    }
    .menuStyle(.borderlessButton)
    .fixedSize()
    .help("Git operations protocol")
  }
}

private struct GitHubInputField: View {
  let symbol: String
  let placeholder: String
  @Binding var text: String
  var compact = false

  var body: some View {
    HStack(spacing: 6) {
      Image(systemName: symbol)
        .font(.caption)
        .foregroundStyle(.tertiary)
      TextField("", text: $text, prompt: Text(placeholder))
        .textFieldStyle(.plain)
        .labelsHidden()
        .font(compact ? .caption : .callout)
      if !text.isEmpty && text != "github.com" {
        Button {
          text = "github.com"
        } label: {
          Image(systemName: "xmark.circle.fill")
        }
        .buttonStyle(.plain)
        .foregroundStyle(.tertiary)
        .help("Reset to github.com")
      }
    }
    .padding(.horizontal, compact ? 8 : 10)
    .padding(.vertical, compact ? 5.5 : 7)
    .background(
      Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: compact ? 7 : 9, style: .continuous)
    )
    .overlay(
      RoundedRectangle(cornerRadius: compact ? 7 : 9, style: .continuous)
        .strokeBorder(Color.primary.opacity(0.1), lineWidth: 0.5)
    )
  }
}

private struct GitHubSecureField: View {
  let symbol: String
  let placeholder: String
  @Binding var text: String
  var compact = false
  let onSubmit: () -> Void

  var body: some View {
    HStack(spacing: 6) {
      Image(systemName: symbol)
        .font(.caption)
        .foregroundStyle(.tertiary)
      SecureField("", text: $text, prompt: Text(placeholder))
        .textFieldStyle(.plain)
        .labelsHidden()
        .font(compact ? .caption : .callout)
        .onSubmit(onSubmit)
      if !text.isEmpty {
        Button {
          text = ""
        } label: {
          Image(systemName: "xmark.circle.fill")
        }
        .buttonStyle(.plain)
        .foregroundStyle(.tertiary)
        .help("Clear")
      }
    }
    .padding(.horizontal, compact ? 8 : 10)
    .padding(.vertical, compact ? 5.5 : 7)
    .background(
      Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: compact ? 7 : 9, style: .continuous)
    )
    .overlay(
      RoundedRectangle(cornerRadius: compact ? 7 : 9, style: .continuous)
        .strokeBorder(Color.primary.opacity(0.1), lineWidth: 0.5)
    )
  }
}
