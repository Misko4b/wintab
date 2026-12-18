# WinTab

Fast, zero-telemetry Windows-style `Alt+Tab` / `Cmd+Tab` window switcher for macOS, written in Rust + native Cocoa.

[English](#english) · [Русский](#русский)

![WinTab Live Previews — balanced 6+5 grid with native window controls](assets/preview-live.png)

![WinTab Zero Screen Recording Mode — Accessibility only, 0 privacy alerts](assets/preview-compact.png)

---

## English

### What it does
- **Instant switching (< 5 ms):** quick `⌘+Tab` taps switch between your last two windows immediately with no UI flash; holding `⌘` shows a compact balanced window grid.
- **No background screen recording:** captures previews single-shot on demand (never runs a continuous `SCStream`). Includes a 1-click **"Zero Screen Recording"** mode (icons + titles only, zero macOS alerts).
- **Reliable multi-monitor & Spaces:** tracks all windows (including minimized, hidden, and other Spaces) independently of screen capture; auto-recovers after sleep/wake.
- **Native window controls on every card:** `🔴 Close` · `🟡 Minimize` · `🟢 Fullscreen` · `⏻ Quit App (⌘Q)`.
- **Private & lightweight:** 0 external Rust crates, 0 network frameworks (`otool -L`), ~520 KB binary, ~13 MB RAM, built-in **English / Russian** UI switcher in menu bar.

### Install (macOS 14+, Apple Silicon & Intel)
Requires [Xcode Command Line Tools](https://developer.apple.com/xcode/) (`xcode-select --install`) and [Rust 1.85+](https://rustup.rs/).

```bash
git clone https://github.com/Misko4b/wintab.git
cd wintab
./scripts/install.sh
```

This builds `WinTab.app`, copies it to `/Applications`, enables LaunchAgent autostart, and launches WinTab in the menu bar.

**First-run permissions:**
1. **System Settings → Privacy & Security → Accessibility** → enable **WinTab** *(required)*.
2. **Screen & System Audio Recording** → enable **WinTab** *(optional, only for live thumbnails)*.

### How to use
- `⌘+Tab` / `⌥+Tab` *(configurable in menu bar)* — switch all windows (works on any keyboard layout)
- `⌘+Shift+Tab` — cycle backwards · `⌘+\`` — current app windows only
- `← → ↑ ↓` — grid navigation · `1–9` — jump to window · `Esc` — cancel
- While open: `W` close · `M` minimize · `F` fullscreen · `Q` quit app · `H` hide app (or click the card buttons)

**Uninstall:** `./scripts/uninstall.sh`

---

## Русский

### Что умеет
- **Мгновенное переключение (< 5 мс):** короткое нажатие `⌘+Tab` сразу перекидывает на прошлое окно без мигания интерфейса; удержание `⌘` открывает компактную ровную сетку окон.
- **Без постоянной записи экрана в фоне:** превью снимаются одиночным кадром по запросу (без `SCStream`). В меню-баре есть режим **«Без записи экрана»** — только иконки и заголовки, ноль системных предупреждений.
- **Стабильная работа на нескольких мониторах и Spaces:** показывает обычные, свернутые, скрытые окна и другие рабочие столы, сам восстанавливает перехват после сна.
- **Кнопки управления на каждой карточке:** `🔴 Закрыть` · `🟡 Свернуть` · `🟢 Полный экран` · `⏻ Выйти из приложения (⌘Q)`.
- **Без телеметрии и лишней нагрузки:** 0 сторонних крейтов, 0 сетевых фреймворков (`otool -L`), бинарник ~520 КБ, ~13 МБ RAM, переключение языка **English / Русский** в меню-баре.

### Установка (macOS 14+, Apple Silicon и Intel)
Нужны Xcode Command Line Tools (`xcode-select --install`) и [Rust 1.85+](https://rustup.rs/).

```bash
git clone https://github.com/Misko4b/wintab.git
cd wintab
./scripts/install.sh
```

Скрипт соберёт `WinTab.app`, положит его в `/Applications`, настроит автозапуск с macOS и сразу запустит программу в меню-баре.

**Разрешения при первом запуске:**
1. **Системные настройки → Конфиденциальность и безопасность → Универсальный доступ (Accessibility)** → включить **WinTab** *(обязательно)*.
2. **Запись экрана и системного аудио** → включить **WinTab** *(опционально, только для живых превью)*.

### Как пользоваться
- `⌘+Tab` / `⌥+Tab` *(выбирается в меню-баре)* — переключение по всем окнам (работает и на RU, и на EN раскладке)
- `⌘+Shift+Tab` — назад · `⌘+\`` (`ё`) — только окна текущего приложения
- `← → ↑ ↓` — навигация по сетке · `1–9` — быстрый переход · `Esc` — отмена
- Пока открыто окно: `W` закрыть · `M` свернуть · `F` полный экран · `Q` завершить приложение · `H` скрыть (или клик по кнопкам на карточке)

**Удаление:** `./scripts/uninstall.sh`

---

MIT License — see [LICENSE](LICENSE).
