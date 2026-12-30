# clCLEANER V 2.2.0
![clCleaner Banner](banner.jpg)
A **100% free, offline-first, open-source** hybrid CLI repair toolkit with a **zero-dependency Bash TUI (default)** and an **optional Python Textual TUI** for **Linux**, **Windows** (Git Bash / MSYS2 / WSL / Cygwin), and **Termux** (Android).

Licensed under the **Apache License 2.0**.

## Hybrid Architecture

- **Default — Pure Bash TUI (`clcleaner.sh`, v2.2.0)**: Zero external dependencies, 100% offline, zero subshell forks inside `draw_tui()`, DEC 2026 synchronized output, and 2-row differential redraw.
- **Optional — Python Textual TUI (`clcleaner_ui.py`, v2.2.0)**: Mouse wheel scrolling, modal dialogs, live search, theme editor, and File Manager UI. All system actions delegate safely to `clcleaner.sh` via `subprocess.run(..., shell=False)`.

When you run `bash install.sh`, it asks which TUI frontend to install:

```text
  1) Bash TUI   (default — zero dependencies, 100% offline)
  2) Python TUI (Textual — ultra-smooth scrolling & mouse; optional)
```

## Included Tools (22 Offline CLI Utilities)

1. **Built-in Error Fixer (`x` / `--fix-error`)** — Matches 16+ common Linux, Windows, and Termux errors offline (zero `eval`), links straight to safe built-in checks, and runs a quick read-only system scan when input is blank.
2. **Log Parser (`l` / `--parse-log`)** — Ingests full **Python**, **Bash**, and **Git** log files, piped `stdin`, or pasted raw logs. Derives `Detected:` directly from actual findings (`Git`, `Mixed (Python, Bash, Git)`, etc.), ranks findings (`CRITICAL` -> `ERROR` -> `WARN`), deduplicates repeated errors with occurrence counts and line lists, gives tailored fixes (`json.loads` / `json.tool`, `jq` install / `PATH`, conditional Git `--rebase` vs. `--no-rebase`), auto-redacts tokens/passwords, caps huge files at 5 MB / 2,000 lines, and rejects binary/special files.
3. **Built-in File Manager (`f`)** — Available in both Bash and Python Textual to browse folders, toggle hidden dotfiles (`.`), filter filenames (`/`), and pick files or folders safely for Log Parser, Safe Extract, Safe Trash, and CRLF checks.
4. **Cross-Platform Repair & Diagnostics** — Fix CRLF line endings (`fix-crlf`), audit `PATH` duplicates & unsafe `.` entries (`audit-path`), convert Windows/WSL/MSYS2/Cygwin paths (`convert-path`), harden `~/.ssh` permissions (`fix-ssh-perms`), apply safe Git defaults (`fix-git-defaults`), inspect TCP ports (`port-inspector`), clean package caches (`clean-pkg-cache`), analyze disk usage (`disk-usage`), find largest files (`find-large-files`), clean broken symlinks (`find-broken-links`) & empty dirs (`clean-empty-dirs`), normalize filenames (`normalize-names`), run Termux doctor (`termux-doctor`) & shebang fixer (`termux-fix-shebangs`), reversible trash (`safe-trash`), zip-slip-guarded extractor (`safe-extract`), offline network/DNS check (`net-diag`, opt-in `--online`), Git repo health (`git-health`), shell rc audit (`shell-rc-audit`), and redacted env report (`export-env-report`).

## Quick Start

```bash
git clone https://github.com/faruk-ahamedfahim/clCleaner.git
cd clcleaner
chmod +x clcleaner.sh clcleaner_ui.py install.sh
bash install.sh        # Interactive prompt: choose Bash (default) or Python Textual
clcleaner
```

### Installer & CLI Flags

```bash
bash install.sh --bash            # Install default zero-dependency Bash TUI (offline)
bash install.sh --python          # Install optional Python Textual TUI (isolated venv)
bash install.sh --uninstall       # Remove installed binaries & venv (keeps saved themes)

clcleaner --tui bash              # Force default Bash TUI
clcleaner --tui python            # Force optional Python Textual TUI (auto-fallback)
clcleaner --fix-error "..."       # Diagnose an error message (omit text for quick scan)
clcleaner --parse-log app.log     # Parse Python, Bash & Git logs from a file
cat app.log | clcleaner --parse-log # Parse piped raw logs from stdin
clcleaner --dry-run --run <id>    # Preview any single action safely (default)
clcleaner --apply --run <id>      # Allow changes (still prompts [y/N] on TTY)
clcleaner --online --run net-diag # Opt-in DNS lookup test (offline by default)
clcleaner --list-themes           # List all 8 built-in themes
clcleaner --edit-theme [name]     # Open interactive Theme Editor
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
| `/` | Live filter tools (or filenames in File Manager) |
| `Space` | Toggle tool in batch queue (`*`) |
| `b` | Run all queued batch actions |
| `Enter` | Run highlighted tool (or open folder / pick file) |
| `d` | Toggle `DRY-RUN` / `APPLY` mode |
| `t` | Cycle through 8 built-in themes |
| `e` | Open interactive **Theme Editor** |
| `x` | Open **Built-in Error Fixer** (offline) |
| `l` | Open **Log Parser** (Python, Bash & Git logs) |
| `f` | Open built-in **File Manager** (file/folder picker) |
| `h` / `?` | Open **Quick Help** |
| `Ctrl+H` | Open **Detailed Help** (scrollable reference) |
| `Ctrl+Alt+E` | **Emergency Exit** (restore TTY / cancel workers & quit immediately) |
| `q` / `Esc` | Close view, clear filter, or quit cleanly |

## Platform Notes

- **Linux**: Supports `apt-get`, `dnf`, `pacman`, `apk`, `ss`/`lsof`, GNU `find`/`sort` (with portable fallbacks).
- **Windows (Git Bash / MSYS2 / WSL / Cygwin)**: Converts paths with spaces (`C:\...` <-> `/c/...` <-> `/mnt/c/...`), suggests `core.longpaths=true`, handles Windows venv paths (`Scripts/python.exe`), and notes NTFS POSIX-mode limits on `chmod`.
- **Termux (Android)**: Reads `$PREFIX/etc/resolv.conf`, `$PREFIX/etc/hosts`, and `getprop net.dns*` in `net-diag`, protects `$PREFIX` and `/sdcard` in `safe-trash`, checks `~/storage` and UTF-8 locale, detects CRLF/env shebangs, and notes Android 10+ `/proc/net/tcp` restrictions.

## Security & Free Guarantee

- **Free & Open Source**: Apache 2.0 licensed, zero paid APIs, zero telemetry, zero ads, zero tracking.
- **Offline by default**: Zero `curl`/`wget` calls; network tests never leave your device unless `--online` is passed.
- **Safe by design**: `set -euo pipefail`, zero `eval`, zero dynamic `source`, `shell=False` in Python, secret redaction in `export-env-report` and `log-parser`, zip-slip/link blocking in `safe-extract`, and dry-run default.
- See [SECURITY.md](SECURITY.md) for the full security policy.

## Testing & Verification

All test scripts are **100% free, offline, and sandboxed** inside temporary directories—they never modify your real `~/.ssh`, `~/.gitconfig`, `$PREFIX`, `/sdcard`, package caches, or registry, and never install packages from the internet.

```bash
# Core smoke suite (82 checks)
bash tests/smoke.sh

# Linux (runs smoke.sh + sandboxed ~/.ssh, dry-run cache, port & installer checks)
bash tests/test_linux.sh

# Termux / Android (safe on real Termux or in simulated mode on Linux/CI)
bash tests/test_termux.sh

# Windows (Git Bash / MSYS2 / WSL / Cygwin)
bash tests/test_windows.sh

# Windows PowerShell launcher (zero admin rights, zero downloads)
powershell -ExecutionPolicy Bypass -File tests\test_windows.ps1

# Optional Python UI syntax check
python3 -m py_compile clcleaner_ui.py
```

The core suite passes **82/82** checks covering syntax, static security, zero-fork rendering, cross-platform regressions, Python UI helper guards, installer flows, Error Fixer, Log Parser (including mixed payloads, `Detected:` accuracy, and tailored fixes), and File Manager presence. Free GitHub Actions CI (`.github/workflows/ci.yml`) runs Linux, simulated Termux, and Windows suites plus `shellcheck -S warning` on every push.

> Note: Automated tests in CI cover `ubuntu-latest` and `windows-latest`, plus simulated Termux mode. Real Android Termux hardware and live Python Textual widget rendering (requires optional `textual` from `requirements.txt`) should still be checked on your device before running `--apply`.

## License

Apache License 2.0 — see [LICENSE](LICENSE).
