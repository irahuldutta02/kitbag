<div align="center">

<img src="assets/readme/icon.png" width="160" height="160" alt="Kitbag app icon">

<h1>Kitbag</h1>

<p>The everyday toolkit that lives in your Mac's menu bar.</p>

[![Latest release](https://img.shields.io/github/v/release/irahuldutta02/kitbag?style=flat-square&label=release)](https://github.com/irahuldutta02/kitbag/releases/latest)
![macOS 14 or later](https://img.shields.io/badge/macOS-14%2B-blue?style=flat-square&logo=apple&logoColor=white)
![Built with Swift](https://img.shields.io/badge/Swift-6-orange?style=flat-square&logo=swift&logoColor=white)

**[Download for Mac](https://github.com/irahuldutta02/kitbag/releases/latest)**

</div>

Kitbag is one native app in place of a dozen single-purpose utilities. Move files, keep a clipboard history, read two-factor codes, dictate text and watch your Mac, all from one popup. Switch on only the tools you want.

## Install

1. Download the `.dmg` from the [latest release](https://github.com/irahuldutta02/kitbag/releases/latest).
2. Open it and drag **Kitbag** to **Applications**.
3. Open Kitbag. It appears in your menu bar.

> [!NOTE]
> Kitbag isn't notarized by Apple, so macOS blocks it the first time. Go to **System Settings ▸ Privacy & Security** and click **Open Anyway**.

Kitbag runs on macOS 14 Sonoma or later, on Apple silicon and Intel, and updates itself when you ask it to.

## Features

### In the menu

| Tool | What it does |
|:--|:--|
| **File Shelf** | Hold files while you move them. Convert, compress, combine, and strip hidden data such as GPS location. |
| **Clipboard** | Searchable history with pinned items, pasted from anywhere. |
| **Authenticator** | Two-factor codes (TOTP and Steam Guard), with QR scanning and imports from Google, Proton and 2FAS. |
| **System Monitor** | Live CPU, memory, storage, network and battery. |
| **Dev Tools** | Color picker, screen ruler, port manager, Docker and database switches, Node.js and Python versions. |
| **Audio** | Switch sound output and input, or combine several outputs. |
| **Quick Toggle** | Start or quit Google Drive, Proton Drive, Wispr Flow, OpenWhispr and FineTune. |

### Apps

Small apps in one searchable list.

| App | What it does |
|:--|:--|
| **Dictation & Help Me Write** | Speak in any app and get clean text pasted. Apple speech, local Whisper or TinyASR, with optional clean-up by Claude, Ollama or Apple's on-device model. Help Me Write drafts, rewrites and replies from a spoken or typed request, with your own prompts on `/`. |
| **Snippets** | Type a keyword such as `:name` and get your text. Imports and exports JSON. |
| **Script Runner** | Edit and run your Python and JavaScript files in a built-in terminal. |
| **Video Player** | Play local MKV, MP4 and HEVC files in your browser, with audio tracks and subtitles. |
| **Speed Test** | Download, upload and latency. |
| **Calculator** | A small floating calculator. |
| **Mirror** | See yourself through the camera. |
| **Caffeinate** | Keep your Mac awake for a set time, or until you turn it off. |
| **Typing Practice** | Timed tests with speed, accuracy and best score. |
| **Clean Keyboard** | Lock the keys while you wipe them. |

### Tabs and windows

Script Runner, Typing Practice and Settings open in tabs of a Kitbag window, which works like a browser. Mirror opens as a small pop-up, with **Open in app** to move it into a tab. The window opens full screen, and later apps join it as tabs; choosing an app that is already open takes you to it. Press **+** to pick an app for a new tab, open the same app more than once, or right-click a tab to move it to its own window.

| Keys | Action |
|:--|:--|
| `⌘ T` / `⌘ N` | New tab / new window |
| `⌘ W` | Close the tab |
| `⌘ 1`–`⌘ 9` | Go to a tab |
| `⇧ ⌘ T` / `⇧ ⌘ N` | In Script Runner: run in a new terminal tab / new script |

### Everywhere

- **Encrypted backup** of your settings and data, by hand or daily. Protect it with a password to restore on any Mac, or leave it Mac-only.
- **Popups follow you** across desktops and full-screen apps.
- **Adjustable transparency** for the menu and windows.

## Shortcuts

| Keys | Action |
|:--|:--|
| `⌥ ⌘ K` | Open the menu |
| `⌥ ⌘ ← →` | Move between menu tabs |
| `⌥ ⌘ V` | Clipboard history |
| `⌥ ⌘ A` | Two-factor codes |
| Hold right `⌘` + right `⌥` | Help Me Write: speak what you want, then let go |
| Hold right `⌥` | Help Me Write: type what you want |

Help Me Write reads your selected text, the text around the cursor and, if you allow Screen Recording, the window you are in. You see the answer before it is inserted, unless you turn on inserting spoken requests directly. The keys, the model and the screen reading can be changed or switched off in Dictation settings.

## Permissions

Kitbag asks only for what the tools you use need.

| Permission | Used for |
|:--|:--|
| Accessibility | Pasting, snippets, the keyboard lock and hiding companion app windows |
| Input Monitoring | Hearing the Globe key for Dictation |
| Microphone and Speech Recognition | Dictation |
| Camera | Mirror, and scanning QR codes |
| Screen Recording | Help Me Write reading your window, and scanning a QR code on your screen |

## Privacy

Your data stays on your Mac. QR codes are read locally, and nothing from the camera is saved.

Authenticator accounts and backup keys are kept in an encrypted file in `Application Support/Kitbag`, sealed with AES-256-GCM under a key tied to this Mac's hardware. That means:

- Updating Kitbag never asks for your Mac password. Older versions stored these in the Keychain; the first time you open the Authenticator after updating, macOS asks once to move them out (choose **Always Allow**).
- The file only opens on this Mac and is left out of Time Machine. To switch Macs, make a password-protected backup (or export your accounts) first, then restore it on the new one.

Kitbag goes online for things such as update checks, speed tests and downloads you start. If you choose Claude to tidy dictation, the text is sent to Claude. Help Me Write sends your request and the context it read, including the picture of the window, to the model you chose for it.

## Build from source

You need the Xcode Command Line Tools with Swift 6, and Rust for the [TinyASR](https://github.com/dkaraush/tinyasr) speech engine:

```sh
brew install rustup
/opt/homebrew/opt/rustup/bin/rustup default stable
```

To build without that engine, run `TINYASR=0 ./scripts/build.sh`. Releases are universal, so `scripts/release.sh` also needs `rustup target add x86_64-apple-darwin`.

```sh
git clone https://github.com/irahuldutta02/kitbag.git
cd kitbag
./scripts/build.sh
```

The disk image is written to `release/`. Run `./scripts/setup-signing.sh` once first, so macOS keeps your permissions between builds.

## Author

Built by **Rahul Dutta** · [rahultech.in](https://rahultech.in) · [LinkedIn](https://www.linkedin.com/in/irahuldutta02)
