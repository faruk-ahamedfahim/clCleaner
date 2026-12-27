# Security Policy

## Safety & Offline Guarantees

`clCLEANER` is built for offline reliability and defensive execution across both its default Bash engine (`clcleaner.sh`) and its optional Python Textual frontend (`clcleaner_ui.py`):

1. **Strict Bash mode**: `set -euo pipefail` and safe `IFS=$'\n\t'`.
2. **Offline by default**: Zero telemetry, zero external APIs, zero `curl`/`wget` calls. Network checks stay local unless `--online` is explicitly passed.
3. **Zero code evaluation**: No `eval` calls, no `source` / `.` of untrusted config or theme files, and no `exec()`/`eval()` in Python.
4. **Safe hybrid delegation**: `clcleaner_ui.py` executes every action exclusively via `subprocess.run([...], shell=False, timeout=60)` with argv lists — never concatenating shell command strings.
5. **Optional isolated venv**: Textual is 100% optional and never installed globally by `install.sh`; when chosen, it installs inside `~/.local/share/clcleaner/venv` and falls back to the zero-dependency Bash TUI if offline or missing.
6. **Hardened theme parser & editor**: Rejects symlinks, enforces a 128-line cap, strips CR characters, validates `#RRGGBB` hex strictly, validates theme slugs (`^[a-z0-9][a-z0-9_-]{0,31}$`), and writes files atomically (`mkstemp` + `os.replace`).
7. **Option & path injection defense**: Uses `--` terminators on `rm`, `mv`, `chmod`, `grep`, `du`, `stat`, and `find`.
8. **Archive safety**: Inspects `.tar*` and `.zip` archives before extraction and blocks leading `/`, `\`, Windows drive letters (`C:`), `..` traversals, and symlink/hardlink entries.
9. **Non-destructive defaults**: Runs in `--dry-run` unless `--apply` is specified, and actions guarded by `confirm_action` refuse to mutate without an explicit `[y/N]` confirmation on an interactive TTY.
10. **Clean terminal restoration**: Saves/restores `stty`, cursor visibility, DEC 2026 sync mode, alternate screen, and removes private `mktemp -d` temp directories via `trap cleanup EXIT INT TERM HUP`.
