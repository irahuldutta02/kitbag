import AppKit
import Foundation
import KitbagCore
import Testing

@testable import DevTools

@MainActor @Suite struct DevToolsTests {
  @Test func colorFormats() {
    let c = ColorValue(r: 255, g: 128, b: 0)
    #expect(c.hex == "#FF8000")
    #expect(c.rgb == "rgb(255, 128, 0)")
    #expect(c.hsl == "hsl(30, 100%, 50%)")
    #expect(ColorValue(r: 0, g: 0, b: 0).hsl == "hsl(0, 0%, 0%)")
    #expect(ColorValue(r: 300, g: -5, b: 10).hex == "#FF000A")  // clamped
  }

  @Test func colorFromNSColor() {
    let c = ColorValue(NSColor(srgbRed: 0, green: 0, blue: 1, alpha: 1))
    #expect(c?.hex == "#0000FF")
  }

  @Test func measurementText() {
    let m = Measurement(points: CGSize(width: 100.4, height: 50), scale: 2)
    #expect(m.pointsText == "100 × 50 pt")
    #expect(m.pixelsText == "201 × 100 px")
  }

  @Test func doesNotAcceptFileDrops() {
    #expect(!DevToolsTool().acceptsFileDrops)
  }

  @Test func everyServiceHasALogoAndItsDataVolume() {
    #expect(ServicesModel.services.map(\.id) == ["mongo", "postgres", "valkey"])
    for s in ServicesModel.services {
      #expect(ServiceLogo.image(for: s.id, size: 20) != nil)
    }
  }

  @Test func valkeyRunsItsWebUIAlongside() {
    let valkey = ServicesModel.services.first { $0.id == "valkey" }!
    #expect(valkey.recipe.companions == ["valkey-admin"])
    #expect(valkey.recipe.compose.contains("\"127.0.0.1:8085:8080\""))
    #expect(valkey.web == "http://localhost:8085")
  }
}

@MainActor @Suite struct VersionErrorTests {
  @Test func failureReasons() {
    #expect(VersionsModel.failureReason("pyenv: definition not found: 3.99.9", k: .python, version: "3.99.9").contains("doesn't exist"))
    #expect(VersionsModel.failureReason("Version '99.1.1' not found - try `nvm ls-remote`", k: .node, version: "99.1.1").contains("doesn't exist"))
  }
}

@MainActor @Suite struct PortManagerTests {
  @Test func parsesLsofOutput() {
    let out = "p100\ncnode\nn*:3000\nn[::1]:3000\np200\ncpostgres\nn127.0.0.1:5432\n"
    let ports = parsePorts(text: out)
    #expect(ports.map(\.port) == [3000, 5432])  // IPv4 and IPv6 are one row
    #expect(ports.first?.command == "node")
    #expect(ports.last?.pid == 200)
  }

  @Test func groupsHoldOnePortOnce() {
    let m = PortManagerModel(defaults: UserDefaults(suiteName: "kitbag.test.ports")!)
    let a = m.addGroup("Web")!
    let b = m.addGroup("DB")!
    m.assign(port: 3000, to: a)
    m.assign(port: 3000, to: b)
    #expect(m.groups.first { $0.id == a.id }?.ports == [])
    #expect(m.groups.first { $0.id == b.id }?.ports == [3000])
    m.deleteGroup(a)
    m.deleteGroup(b)
  }
}

@MainActor @Suite struct PortDropTests {
  @Test func droppingMovesPortBetweenGroups() {
    let m = PortManagerModel(defaults: UserDefaults(suiteName: "kitbag.test.ports.drop")!)
    let a = m.addGroup("Web")!
    let b = m.addGroup("DB")!
    #expect(m.drop([PortManagerModel.dragPayload(3000)], on: a))
    #expect(m.drop([PortManagerModel.dragPayload(3000)], on: b))
    #expect(m.group(of: 3000)?.id == b.id)
    #expect(m.drop([PortManagerModel.dragPayload(3000)], on: nil))
    #expect(m.group(of: 3000) == nil)
    #expect(!m.drop(["hello"], on: a))
  }
}

@MainActor @Suite struct ProcessLabelTests {
  @Test func nodeServerUsesProjectFolder() {
    let l = describeProcess(
      args: "node /Users/me/code/shop-api/node_modules/.bin/vite dev --port 3000",
      cwd: "/Users/me/code/shop-api", fallback: "node")
    #expect(l.title == "shop-api")
    #expect(l.detail.hasPrefix("node vite dev"))
  }

  @Test func appsUseBundleName() {
    let l = describeProcess(
      args: "/Applications/Docker Desktop.app/Contents/MacOS/com.docker.backend serve",
      cwd: "/", fallback: "com.docke")
    #expect(l.title == "Docker Desktop")
  }

  @Test func plainProgramUsesItsName() {
    let l = describeProcess(args: "/usr/sbin/rapportd", cwd: "/", fallback: "rapportd")
    #expect(l.title == "rapportd")
  }
}

@MainActor @Suite struct PortRenameTests {
  @Test func portNamesPersistAndReset() {
    let d = UserDefaults(suiteName: "kitbag.test.ports.names")!
    d.removePersistentDomain(forName: "kitbag.test.ports.names")
    let m = PortManagerModel(defaults: d)
    m.setName("  Shop API ", for: 3000)
    #expect(PortManagerModel(defaults: d).portNames[3000] == "Shop API")
    m.setName("", for: 3000)
    #expect(PortManagerModel(defaults: d).portNames[3000] == nil)
  }

  @Test func groupRename() {
    let m = PortManagerModel(defaults: UserDefaults(suiteName: "kitbag.test.ports.rename")!)
    let g = m.addGroup("Old")!
    m.renameGroup(g, to: " New ")
    #expect(m.groups.first { $0.id == g.id }?.name == "New")
    m.deleteGroup(g)
  }
}

@MainActor @Suite struct GitHubModelTests {
  @Test func quickSwitchTogglesBetweenTwoAndPrefersPreviousForThree() {
    let suite = "kitbag.test.github.quickswitch"
    let d = UserDefaults(suiteName: suite)!
    d.removePersistentDomain(forName: suite)
    let m = GitHubModel(defaults: d)

    let a = GitHubModel.Account(
      host: "github.com", login: "alice", active: true, state: "success",
      gitProtocol: "https", tokenSource: "keyring", scopes: "")
    let b = GitHubModel.Account(
      host: "github.com", login: "bob", active: false, state: "success",
      gitProtocol: "https", tokenSource: "keyring", scopes: "")
    let c = GitHubModel.Account(
      host: "github.com", login: "carol", active: false, state: "success",
      gitProtocol: "https", tokenSource: "keyring", scopes: "")

    m.setAccountsForTesting([a])
    #expect(m.quickSwitchPair == nil)

    m.setAccountsForTesting([a, b])
    #expect(m.quickSwitchPair?.active.login == "alice")
    #expect(m.quickSwitchPair?.other.login == "bob")

    // With 3 accounts, remembers the previous active account for fast A <-> C toggling.
    m.setAccountsForTesting([a, b, c])
    m.recordPrevious(login: "carol", host: "github.com")
    #expect(m.quickSwitchPair?.other.login == "carol")
  }

  @Test func githubLogoRenders() {
    #expect(ServiceLogo.image(for: "github", size: 20) != nil)
  }
}
