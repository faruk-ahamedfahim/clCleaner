# Security Policy

## Safety, Free & Offline Guarantees

`clCLEANER` is free, open-source software licensed under the **Apache License 2.0**. It is engineered for offline reliability and defensive execution across both its default Bash engine (`clcleaner.sh`) and its optional Python Textual frontend (`clcleaner_ui.py`):

1. **Strict Bash mode**: `set -euo pipefail` and safe `IFS=$'\n\t'` stop immediately on unexpected failures or unset variables.
2. **Offline by default**: Zero telemetry, zero external APIs, zero `curl`/`wget` calls. `net-diag` inspects local resolver files only unless `--online` is explicitly passed.
3. **Zero code evaluation**: No `eval` calls, no `source` / `.` of untrusted config or theme files, and no `exec()`/`eval()` in Python.
4. **Safe hybrid delegation**: `clcleaner_ui.py` executes every action exclusively via `subprocess.run([...], shell=False, timeout=60)` with argv lists — never concatenating shell command strings.
5. **Optional isolated venv**: Textual is 100% optional and never installed globally by `install.sh`; when chosen, it installs inside `~/.local/share/clcleaner/venv` and falls back to the zero-dependency Bash TUI if offline or missing.
6. **Hardened Built-in Error Fixer (`action_error_fixer`)**: Matches pasted error text strictly against static patterns with zero execution. Extracted TCP ports pass `is_port()` (`1..65535`) before invoking `port-inspector`.
7. **Hardened Log Parser (`action_log_parser`)**: Caps reads at 5 MB / 2,000 lines, rejects directories, unreadable/special device files, and binary files (portable NUL-byte check via `tr -d '\000'`), strips terminal escape bytes, and auto-redacts tokens, secrets, passwords, and bearer headers from matched excerpts.
8. **Safe File Manager (`run_file_picker` / `FileManagerScreen`)**: Sanitizes control characters in filenames, handles `PermissionError` / unreadable folders cleanly without crashing, tags symlinks as `[link]`, and never executes filenames.
9. **Hardened theme parser & editor**: Rejects symlinks, enforces a 128-line cap, strips CR characters, validates `#RRGGBB` hex strictly, validates theme slugs (`^[a-z0-9][a-z0-9_-]{0,31}$`), and writes files atomically (`mkstemp` + `os.replace`).
10. **Option & path injection defense**: Uses `--` terminators on `rm`, `mv`, `chmod`, `grep`, `du`, `stat`, and `find`, and prefixes leading-dash filenames with `./` before calling `tar`/`unzip`.
11. **Archive & Trash safety**: Inspects `.tar*` and `.zip` archives before extraction (fails closed on corrupted archives, blocks leading `/`, `\`, Windows drive letters, `..` traversals, and symlink/hardlink entries). `safe-trash` normalizes repeated trailing slashes (`///etc///`) and blocks system roots, `$HOME`, `/sdcard`, `/storage`, and Termux `$PREFIX`.
12. **Non-destructive defaults**: Runs in `--dry-run` unless `--apply` is specified, and mutating actions guarded by `confirm_action` require an explicit `[y/N]` confirmation on an interactive TTY.
13. **Clean terminal restoration**: Saves/restores `stty`, cursor visibility, DEC 2026 sync mode, alternate screen, and removes private `mktemp -d` temp directories via `trap cleanup EXIT INT TERM HUP`.

## Known Limitations & Honest Scope

- No software can be guaranteed mathematically bug-free across every OS variant and terminal emulator. Sandboxed offline test scripts are provided for **Linux** (`tests/test_linux.sh`), **Termux** (`tests/test_termux.sh`), and **Windows** (`tests/test_windows.sh` / `tests/test_windows.ps1`), alongside the **82/82** core suite (`tests/smoke.sh`) and free GitHub Actions CI (`ubuntu-latest` + `windows-latest`). Live Android Termux hardware and optional `textual` widget rendering should be verified on your target device before running `--apply`.
- Report bugs or security issues responsibly via GitHub Issues (never paste real passwords, tokens, or private keys into public reports).
