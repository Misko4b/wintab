# WinTab

Ultra-fast, zero-telemetry Windows-style `Alt+Tab` / `Cmd+Tab` window switcher for macOS, built in **Rust** + a thin native macOS Cocoa/CoreGraphics bridge.

Сверхбыстрый нативный аналог Windows Alt+Tab для macOS на **Rust** без телеметрии, без сторонних крейтов и без постоянной записи экрана в фоне.

---

## Highlights / Особенности

- **Zero dependencies & zero telemetry:** 0 third-party Rust crates, 0 networking frameworks linked (verifiable via `otool -L`), ~520 KB native Mach-O binary, ~13 MB RAM, ~0% idle CPU.
- **Instant fast-switch (< 5 ms):** rapid `⌘ + Tab` taps (< 70 ms) switch immediately between your last two windows without flashing the UI; holding `⌘` (or tapping `Tab` twice) reveals the floating glass grid.
- **No continuous background screen recording:** never starts an `SCStream`. Window previews are captured strictly single-shot on demand (`CGSHWCaptureWindowList` with `SCScreenshotManager` fallback) and downscaled to `480×300` in a bounded LRU cache.
- **Optional "Zero Screen Recording" mode:** toggleable in one click from the menu bar — makes zero screen-capture API calls, requires only Accessibility, and triggers zero macOS screen-recording alerts.
- **Rock-solid multi-monitor & Spaces tracking:** decoupled from screen capture, resilient per-PID Accessibility cache, multi-display active Space detection, automatic `CGEventTap` self-healing after sleep/wake/timeouts.
- **Balanced compact grid & native controls:** evenly balanced rows with no lonely single-window orphan rows (e.g. 11 windows → `6 + 5`), plus native macOS traffic lights + Quit App (`🔴 Close · 🟡 Minimize · 🟢 Fullscreen | ⏻ Quit ⌘Q`) on every card.
- **Layout-independent hotkeys:** works identically on English, Russian, or any other keyboard layout.

---

## Quick Install / Установка (macOS 14+)

### Requirements / Требования
- macOS 14.0 or newer (Apple Silicon or Intel)
- Xcode Command Line Tools (`xcode-select --install`)
- Rust toolchain 1.85+ (`curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh`)

### Build & Install in 2 commands / Сборка и установка

```bash
git clone https://github.com/Misko4b/wintab.git
cd wintab
./scripts/install.sh
```

What `./scripts/install.sh` does:
1. Compiles the optimized Rust + Objective-C release binary and packages `dist/WinTab.app` (with native generated icon and ad-hoc signature).
2. Copies `WinTab.app` to `/Applications/WinTab.app`.
3. Installs a LaunchAgent (`~/Library/LaunchAgents/com.wintab.app.plist`) so WinTab starts automatically at login.
4. Launches WinTab in the menu bar.

### Build only (without installing)
```bash
./scripts/bundle.sh
./dist/WinTab.app/Contents/MacOS/WinTab --diagnose
```

### Uninstall / Удаление
```bash
./scripts/uninstall.sh
```

---

## macOS Permissions / Разрешения

1. **Accessibility (Универсальный доступ)** — **required**: needed to intercept `⌘+Tab` / `⌥+Tab`, read window titles, and focus exact windows.
   - *System Settings → Privacy & Security → Accessibility → enable WinTab* (auto-activates within 1–3 seconds, no restart needed).
2. **Screen & System Audio Recording (Запись экрана)** — **optional**: needed only if you want live pixel window previews.
   - If you prefer never granting Screen Recording, switch to **«Без записи экрана»** in the WinTab menu bar.

> **Note after rebuilding locally:** because local builds use an ad-hoc signature, macOS TCC ties permissions to the binary hash. After rebuilding and reinstalling, refresh permissions cleanly with:
> ```bash
> tccutil reset Accessibility com.wintab.app && tccutil reset ScreenCapture com.wintab.app && pkill -x WinTab && open /Applications/WinTab.app
> ```

---

## Shortcuts / Горячие клавиши

| Key | Action |
|---|---|
| `⌘ + Tab` (or `⌥ + Tab` / Both) | Switch between all windows in MRU order (configurable in menu bar) |
| `⌘ + Shift + Tab` | Cycle backwards |
| `⌘ + \`` (`ё`) | Cycle windows of the currently active app only |
| `←` `→` `↑` `↓` | 2D balanced grid navigation |
| `1` – `9` | Instant jump to window 1–9 |
| `W` or `🔴` | Close window |
| `M` or `🟡` | Minimize / unminimize window |
| `F` or `🟢` | Toggle fullscreen / zoom |
| `Q` or `⏻` | Quit application completely (`⌘Q`) |
| `H` | Hide / unhide application |
| `Esc` | Cancel without switching |

---

## Privacy Verification / Проверка приватности

You can verify at any time that WinTab links **zero** networking or telemetry libraries:

```bash
otool -L /Applications/WinTab.app/Contents/MacOS/WinTab
```

Only standard Apple UI/window frameworks (`Cocoa`, `AppKit`, `Foundation`, `CoreGraphics`, `CoreFoundation`, `ApplicationServices`, `QuartzCore`, `ScreenCaptureKit`, `UniformTypeIdentifiers`) are linked, and `Cargo.toml` has **zero** external dependencies.

---

## License

[MIT](LICENSE)
