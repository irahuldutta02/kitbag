// swift-tools-version: 6.0
import Foundation
import PackageDescription

// The TinyASR speech library is compiled from Rust by scripts/build-tinyasr.sh. Without it the app
// builds as usual, just without that speech engine. (SwiftPM caches this file's result: after running
// the script by hand, add `--manifest-cache none` once.)
let tinyASR = FileManager.default.fileExists(atPath: Context.packageDirectory + "/vendor/tinyasr/lib/libtinyasr.a")

// Kitbag's backend is written in Rust (Rust/core) and compiled by scripts/build-core.sh.
let rustCore = Context.packageDirectory + "/vendor/kitbag-core"
guard FileManager.default.fileExists(atPath: rustCore + "/lib/libkitbag_core.a") else {
  fatalError("Build the Rust core first: ./scripts/build-core.sh")
}

// Layout: Core (shared protocol/registry) <- Tools/* (independent, never import each other) <- App.
let package = Package(
  name: "Kitbag",
  platforms: [.macOS(.v14)],
  products: [.executable(name: "Kitbag", targets: ["Kitbag"])],
  targets: [
    .systemLibrary(name: "kitbag_coreFFI", path: "vendor/kitbag-core/include"),
    .target(
      name: "KitbagRust", dependencies: ["kitbag_coreFFI"], path: "vendor/kitbag-core/swift",
      linkerSettings: [.unsafeFlags(["-L\(rustCore)/lib"]), .linkedLibrary("kitbag_core"), .linkedLibrary("compression")]),

    .target(name: "KitbagCore", dependencies: ["KitbagRust"], path: "Core/Sources"),
    .testTarget(name: "KitbagCoreTests", dependencies: ["KitbagCore"], path: "Core/Tests"),

    .target(name: "FileShelf", dependencies: ["KitbagCore"], path: "Tools/FileShelf/Sources"),
    .testTarget(name: "FileShelfTests", dependencies: ["FileShelf"], path: "Tools/FileShelf/Tests"),

    .target(
      name: "SystemMonitor", dependencies: ["KitbagCore"], path: "Tools/SystemMonitor/Sources"),
    .testTarget(
      name: "SystemMonitorTests", dependencies: ["SystemMonitor"], path: "Tools/SystemMonitor/Tests"
    ),

    .target(name: "SpeedTest", dependencies: ["KitbagCore"], path: "Tools/SpeedTest/Sources"),

    .target(name: "DevTools", dependencies: ["KitbagCore"], path: "Tools/DevTools/Sources"),
    .testTarget(name: "DevToolsTests", dependencies: ["DevTools"], path: "Tools/DevTools/Tests"),

    .target(
      name: "Audio", dependencies: ["KitbagCore"], path: "Tools/Audio/Sources"),

    .target(name: "Blip", dependencies: ["KitbagCore"], path: "Tools/Blip/Sources"),

    .target(name: "Calculator", dependencies: ["KitbagCore"], path: "Tools/Calculator/Sources"),

    .target(name: "Mirror", dependencies: ["KitbagCore"], path: "Tools/Mirror/Sources"),

    .target(name: "Caffeinate", dependencies: ["KitbagCore"], path: "Tools/Caffeinate/Sources"),
    .testTarget(name: "CaffeinateTests", dependencies: ["Caffeinate"], path: "Tools/Caffeinate/Tests"),

    .target(
      name: "TypingPractice", dependencies: ["KitbagCore"], path: "Tools/TypingPractice/Sources"),
    .testTarget(
      name: "TypingPracticeTests", dependencies: ["TypingPractice"], path: "Tools/TypingPractice/Tests"),

    .target(
      name: "KeyboardCleaner", dependencies: ["KitbagCore"], path: "Tools/KeyboardCleaner/Sources"),
    .testTarget(
      name: "KeyboardCleanerTests", dependencies: ["KeyboardCleaner"], path: "Tools/KeyboardCleaner/Tests"),

    .target(name: "Snippets", dependencies: ["KitbagCore"], path: "Tools/Snippets/Sources"),
    .testTarget(name: "SnippetsTests", dependencies: ["Snippets"], path: "Tools/Snippets/Tests"),

    .target(name: "Uninstaller", dependencies: ["KitbagCore"], path: "Tools/Uninstaller/Sources"),
    .testTarget(name: "UninstallerTests", dependencies: ["Uninstaller"], path: "Tools/Uninstaller/Tests"),

    .target(name: "QuickSearch", dependencies: ["KitbagCore"], path: "Tools/QuickSearch/Sources"),
    .testTarget(name: "QuickSearchTests", dependencies: ["QuickSearch"], path: "Tools/QuickSearch/Tests"),

    .target(name: "Apps", dependencies: ["KitbagCore"], path: "Tools/Apps/Sources"),
    .testTarget(name: "AppsTests", dependencies: ["Apps"], path: "Tools/Apps/Tests"),

    .target(
      name: "Dictation", dependencies: ["KitbagCore"] + (tinyASR ? ["CTinyASR"] : []), path: "Tools/Dictation/Sources",
      linkerSettings: tinyASR
        ? [.unsafeFlags(["-L\(Context.packageDirectory)/vendor/tinyasr/lib"]), .linkedLibrary("tinyasr")] : []),
    .testTarget(name: "DictationTests", dependencies: ["Dictation"], path: "Tools/Dictation/Tests"),

    .target(name: "Clipboard", dependencies: ["KitbagCore"], path: "Tools/Clipboard/Sources"),
    .testTarget(name: "ClipboardTests", dependencies: ["Clipboard"], path: "Tools/Clipboard/Tests"),

    .target(name: "Authenticator", dependencies: ["KitbagCore"], path: "Tools/Authenticator/Sources"),
    .testTarget(
      name: "AuthenticatorTests", dependencies: ["Authenticator"], path: "Tools/Authenticator/Tests"),

    .target(name: "VideoPlayer", dependencies: ["KitbagCore"], path: "Tools/VideoPlayer/Sources"),
    .testTarget(
      name: "VideoPlayerTests", dependencies: ["VideoPlayer"], path: "Tools/VideoPlayer/Tests"),

    .target(
      name: "ScriptRunner",
      dependencies: ["KitbagCore"],
      path: "Tools/ScriptRunner/Sources"),
    .testTarget(
      name: "ScriptRunnerTests", dependencies: ["ScriptRunner"], path: "Tools/ScriptRunner/Tests"),

    .executableTarget(
      name: "Kitbag",
      dependencies: [
        "KitbagCore", "FileShelf", "SystemMonitor", "SpeedTest", "DevTools",
        "Audio",
        "Blip", "Apps", "Calculator", "Mirror", "Dictation", "Clipboard", "Authenticator", "VideoPlayer", "ScriptRunner",
        "Caffeinate", "TypingPractice", "KeyboardCleaner", "Snippets", "QuickSearch", "Uninstaller",
      ],
      path: "App/Sources"),
  ],
  swiftLanguageModes: [.v5]
)

if tinyASR {
  package.targets.append(.systemLibrary(name: "CTinyASR", path: "vendor/tinyasr/include"))
}
