# Contributing to clCLEANER

Thank you for contributing to free, offline, cross-platform CLI tooling.

## Guidelines

- Keep `clcleaner.sh` zero-dependency and offline-first.
- Never add `eval`, dynamic `source`, or silent outbound requests.
- Use flicker-free frame buffering (`frame_reset` / `frame_line` / `frame_flush`) for any new TUI screen.
- Support `--dry-run` and `--` filename terminators for every file-handling action.
- Run `bash tests/smoke.sh` (and `shellcheck` if installed) before submitting changes.
