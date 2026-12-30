# Contributing to clCLEANER

Thank you for contributing to free, offline, cross-platform CLI tooling.

By submitting a contribution, you agree that it will be licensed under the **Apache License 2.0** (see [LICENSE](LICENSE)).

## Guidelines

- Keep `clcleaner.sh` zero-dependency and offline-first.
- Keep `clcleaner_ui.py` strictly optional using `subprocess.run(..., shell=False)` (never `shell=True`, `eval`, or `exec`).
- Never add `eval`, dynamic `source`, or silent outbound network requests.
- Use flicker-free frame buffering (`frame_reset` / `frame_line` / `frame_flush`) for any new Bash TUI screen.
- Support `--dry-run` and `--` filename terminators (plus `./` guards for leading-dash names) for file-handling actions.
- Redact sensitive values (`TOKEN`, `SECRET`, `PASSWORD`, `API_KEY`, `Bearer`) in any report or log output.
- Keep action lists in sync across `clcleaner.sh` (`MENU_IDS`) and `clcleaner_ui.py` (`ACTION_CATALOG`).
- Run `bash tests/smoke.sh` and `python3 -m py_compile clcleaner_ui.py` (plus `shellcheck -S warning` if installed) before submitting changes.
