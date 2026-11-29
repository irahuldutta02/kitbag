<div align="center">

<img src="assets/logo/kitbagLogo.svg" width="120" alt="Kitbag logo">

# Kitbag

**The everyday toolkit that lives in your Mac's menu bar.**

One fast, native app instead of a dozen single-purpose utilities.<br>
Move files, keep a clipboard history, read two-factor codes, dictate text and monitor your Mac, all from one popup.

![macOS](https://img.shields.io/badge/macOS-14%2B-6366F1?style=for-the-badge&logo=apple&logoColor=white)
![Swift](https://img.shields.io/badge/Swift-SwiftUI%20%2B%20AppKit-6366F1?style=for-the-badge&logo=swift&logoColor=white)
![Privacy](https://img.shields.io/badge/Runs-on%20your%20Mac-6366F1?style=for-the-badge)

[**Download**](https://github.com/irahuldutta02/kitbag/releases) &nbsp;·&nbsp; [Features](#features) &nbsp;·&nbsp; [Privacy](#privacy)

</div>

## Features

Switch on only the tools you want.

| | Tool | What it does |
|:--:|:--|:--|
| ![](assets/icons/fileshelf.svg) | **File Shelf** | Drop anything, convert, compress and clean it, then drag it out |
| ![](assets/icons/clipboard.svg) | **Clipboard** | Searchable history you can paste from anywhere with ⌥⌘V |
| ![](assets/icons/authenticator.svg) | **Authenticator** | Two-factor codes in the menu bar, with QR scanning and imports |
| ![](assets/icons/dictation.svg) | **Dictation** | Speak in any app and get clean text pasted for you |
| ![](assets/icons/monitor.svg) | **System Monitor** | Live CPU, memory, storage, network and battery |
| ![](assets/icons/speedtest.svg) | **Speed Test** | Download, upload and latency in one tap |
| ![](assets/icons/audio.svg) | **Audio** | Switch sound output and input devices instantly |
| ![](assets/icons/devtools.svg) | **Dev Tools** | Color picker, screen ruler, Docker and database switches, Node and Python versions |
| ![](assets/icons/devtools.svg) | **Script Runner** | Edit and run your Python and JavaScript files in a built-in terminal |
| ![](assets/icons/apps.svg) | **Apps** | Start or quit Google Drive, Proton Drive, Wispr Flow and FineTune |

## In depth

### ![](assets/icons/fileshelf.svg) File Shelf

A temporary shelf for anything you are moving around. Drop files, folders, text, links or images onto it, then drag them out wherever they need to go, as a copy or a move.

- **Convert anything.** Images (PNG, JPG, HEIC, TIFF, SVG), PDFs, documents (TXT, RTF, HTML, DOCX), audio (M4A, WAV, AIFF) and video (MP4, MOV). Any file or folder can also be zipped.
- **Compress** images and PDFs, with a live before-and-after size estimate.
- **Remove hidden data** such as camera details, GPS location and AI-generation metadata before you share a file.
- **Combine** images and PDFs into a single PDF, or split a PDF into pages.
- **Send with Blip** in one click when Blip is installed.

### ![](assets/icons/clipboard.svg) Clipboard

A clipboard history that stays out of your way.

- Press **⌥⌘V** to open your history at the pointer, pick with the arrow keys and press Return to paste.
- Type to search, pin the items you reuse, pause or clear the history at any time.

### ![](assets/icons/authenticator.svg) Authenticator

Two-factor codes in the menu bar, no phone required.

- Supports time-based codes (TOTP) and Steam Guard.
- Add an account by scanning a QR code with your **camera**, from a **screen snip**, an **image file** or the **clipboard**, or enter it by hand.
- **Import from Google Authenticator, Proton Authenticator and 2FAS**, including password-protected exports.
- Click a code to copy it. Copied codes are hidden from clipboard history and cleared after 30 seconds.
- Show any account as a QR code to set it up on another device.
- Search and pin accounts. Secrets are stored in the macOS Keychain, with JSON backup and restore.

### ![](assets/icons/dictation.svg) Dictation

Speak in any app and get clean, ready-to-send text pasted where you are typing.

- Start with a global shortcut or the Globe key.
- Choose Apple speech recognition (classic, or the newer on-device model on macOS 26 and later) or a local Whisper model.
- Tidy the result with Claude Code, a local model through Ollama (Gemma, Qwen, Llama, Phi, Ministral, Granite or any other) or Apple's on-device model (macOS 26 and later), or turn clean-up off.
- Track your usage in a built-in dashboard.

### ![](assets/icons/devtools.svg) Dev Tools

- **Color picker** and an on-screen **ruler** for measuring anything on your display.
- One-click switches for **Docker**, **MongoDB**, **PostgreSQL** and **Valkey** (with its web UI).
- Switch **Node.js** (nvm) and **Python** (pyenv) versions.

### ![](assets/icons/devtools.svg) Script Runner

Open it from the Apps tab to keep your own scripts one click away. Switch it on or off and choose the scripts folder on its Settings page.

- Lists the Python and JavaScript files in your scripts folder (`~/Scripts` unless you choose another).
- Edit them in place, with line numbers and syntax colours. Changes are saved as you type.
- Run them in a real terminal: answer prompts, watch progress bars, press ⌃C or Stop, and drop files in to paste their paths.
- Run the same script several times at once, each in its own terminal tab (⌘T), with its own arguments and answers.
- Uses your login shell, so the Node.js and Python you use in Terminal are the ones that run. Install them yourself, for example from Dev Tools.

## ![](assets/icons/privacy.svg) Privacy

Kitbag runs on your Mac. QR codes are read locally, nothing from the camera is recorded or saved, Authenticator secrets stay in your Keychain, and local speech models never send audio anywhere. Dictation can clean up text with Claude, with a local model that stays on your Mac, or not at all; you choose in Settings.

## ![](assets/icons/download.svg) Download

Get the latest version from the [Releases](https://github.com/irahuldutta02/kitbag/releases) page, open the disk image and drag Kitbag to Applications.

## ![](assets/icons/author.svg) Author

Built by **Rahul Dutta**.

- ![](assets/icons/website.svg) [rahultech.in](https://rahultech.in)
- ![](assets/icons/linkedin.svg) [linkedin.com/in/irahuldutta02](https://www.linkedin.com/in/irahuldutta02)
