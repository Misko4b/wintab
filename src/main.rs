mod config;
mod ffi;
mod switcher;
mod window;

use std::env;

const VERSION: &str = env!("CARGO_PKG_VERSION");

fn print_help() {
    println!(
        "WinTab v{VERSION} — ultra-fast Windows-style window switcher for macOS (Rust + native Cocoa)

USAGE:
  wintab                Start WinTab menu-bar daemon
  wintab --diagnose     Benchmark enumeration/capture & verify macOS permissions
  wintab --version      Show version info
  wintab --help         Show this help

HOTKEYS (work on both EN and RU layouts):
  Cmd+Tab / Opt+Tab     Switch between all windows (configurable in menu bar)
  Cmd+Shift+Tab         Cycle backwards
  Cmd+` / Opt+`         Switch windows of the active app only
  Arrows / Scroll       Navigate grid
  W / M / F / Q / H     Close / Minimize / Fullscreen / Quit / Hide while open
  1..9                  Instant jump to card 1..9
  Esc                   Cancel without switching

PRIVACY:
  - 0 network frameworks linked, 0 telemetry, 0 third-party crates
  - Zero continuous screen recording stream (single-shot on-demand capture)
  - Optional Zero Screen Recording mode in menu bar (Accessibility-only)"
    );
}

fn main() {
    let args: Vec<String> = env::args().skip(1).collect();
    for arg in &args {
        match arg.as_str() {
            "--version" | "-v" => {
                println!(
                    "WinTab {VERSION} ({}-apple-darwin, Rust + native Cocoa)",
                    std::env::consts::ARCH
                );
                return;
            }
            "--help" | "-h" => {
                print_help();
                return;
            }
            "--diagnose" | "-d" => {
                ffi::run_diagnostics();
                return;
            }
            _ => {}
        }
    }

    ffi::run_app();
}
