//! Kitbag's backend. Swift draws the interface and talks to macOS; the work happens here.
//! Everything marked `uniffi` is callable from Swift (module `KitbagRust`).

mod account_import;
mod accounts;
mod calculator;
mod claude;
mod clipboard;
mod codes;
mod diagnostics;
mod dictation;
mod files;
mod filter;
mod github;
mod http;
mod launcher;
mod mac_settings;
mod network;
mod ollama;
mod png_palette;
mod ports;
mod processes;
mod runtimes;
mod scripts;
mod sealed;
mod services;
mod shell;
mod shelf;
mod snippets;
mod speech;
mod speed_test;
mod system_actions;
mod terminal;
mod terminal_screen;
mod typing;
mod uninstall;
mod units;
mod update;
mod video;
mod video_server;
mod window_layout;

uniffi::setup_scaffolding!();
