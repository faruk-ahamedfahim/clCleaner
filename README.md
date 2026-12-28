# clCLEANER
![clCleaner Banner](banner.jpg)
A **free, offline, safe** hybrid CLI repair toolkit with a **zero-dependency Bash TUI (default)** and an **optional Python Textual TUI** for ultra-smooth scrolling and mouse support on **Linux**, **Windows** (Git Bash / MSYS2 / WSL), and **Termux** (Android).

## Hybrid Architecture

- **Default — Pure Bash TUI (`clcleaner.sh`)**: Zero external dependencies, 100% offline, zero subshell forks inside `draw_tui()`, DEC 2026 synchronized output, and 2-row differential redraw.
- **Optional — Python Textual TUI (`clcleaner_ui.py`)**: Smooth native terminal compositor, mouse wheel scrolling, modal dialogs, live search, and theme editor. All system actions delegate safely to `clcleaner.sh` via `subprocess.run(..., shell=False)`.

When you run `bash install.sh`, it asks which TUI frontend you want to install:

```text
  1) Bash TUI   (default — zero dependencies, 100% offline)
  2) Python TUI (Textual — ultra-smooth scrolling & mouse; optional)
```

## Highlights

- **20 Real Offline CLI Tools**: Fixes CRLF endings, audits `PATH` (including leading/middle/trailing empty entries), converts Windows/POSIX paths, hardens `~/.ssh` permissions, sets safe Git defaults, inspects TCP ports, cleans package caches, analyzes disk usage, finds largest files, finds/cleans broken symlinks & empty directories, normalizes filenames, diagnoses Termux, moves safely to reversible trash, blocks zip-slip & symlink escapes on archive extraction, audits shell rc files, and exports secret-redacted environment reports.
- **Built-in Help & Detailed Help**: Press `h` / `?` for Quick Help or `Ctrl+H` for the scrollable offline reference.
- **Interactive Theme Editor (`e`)**: Edit all 9 palette colors and box styles right inside either TUI with validation and safe `key=value` saving (no `eval`, no `source`, refuses symlinks).
- **Free, Offline & Secure**: Apache licensed, zero external APIs, zero telemetry, zero outbound `curl`/`wget` calls, `set -euo pipefail`, and `--dry-run` default.

## Quick Start

```bash
git clone https://github.com/faruk-ahamedfahim/clCleaner.git
cd clcleaner
chmod +x clcleaner.sh clcleaner_ui.py install.sh
bash install.sh        # Interactive prompt: choose Bash (default) or Python Textual
clcleaner
```

### Installer & Switching Flags

```bash
bash install.sh --bash      # Install default zero-dependency Bash TUI (offline)
bash install.sh --python    # Install optional Python Textual TUI (offers isolated venv)
bash install.sh --uninstall # Remove installed binaries and optional venv (keeps themes)

clcleaner --tui bash        # Force zero-dependency Bash TUI
clcleaner --tui python      # Force optional Python Textual TUI (auto-falls back to Bash)
```

### Offline Textual Install (Optional)

If you want the Python Textual UI on an air-gapped machine, download wheels once and install offline inside the isolated venv:

```bash
python3 -m venv ~/.local/share/clcleaner/venv
~/.local/share/clcleaner/venv/bin/pip install --no-index --find-links=/path/to/wheels -r requirements.txt
```

## Keybindings (Both TUIs)

| Key | Action |
| --- | --- |
| `↑`/`↓` or `j`/`k` | Move selection (mouse wheel supported in Textual) |
| `g` / `G` / `PgUp` / `PgDn` | Jump to top, bottom, or page |
| `/` | Live filter tools by keyword |
| `Space` | Toggle tool in batch queue (`*`) |
| `b` | Run all queued batch actions |
| `Enter` | Run highlighted tool |
| `d` | Toggle `DRY-RUN` / `APPLY` mode |
| `t` | Cycle built-in theme live |
| `e` | Open interactive **Theme Editor** |
| `h` / `?` | Open **Quick Help** |
| `Ctrl+H` | Open **Detailed Help** (scrollable) |
| `q` / `Esc` | Close view, clear filter, or quit cleanly |

## Running Tests

```bash
bash tests/smoke.sh
python3 -m py_compile clcleaner_ui.py
```

## License

Apache License — see [LICENSE](LICENSE).
