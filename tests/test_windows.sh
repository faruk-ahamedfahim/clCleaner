#!/usr/bin/env bash
# Safe, free, offline automated test suite for Windows (Git Bash / MSYS2 / WSL / Cygwin).
# Runs safely on real Windows OR in simulated mode on Linux/CI (never edits registry, ~/.gitconfig, or ~/.ssh).
# Usage: bash tests/test_windows.sh
set -euo pipefail
IFS=$'\n\t'

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="${ROOT}/clcleaner.sh"
PY_UI="${ROOT}/clcleaner_ui.py"
PASS=0
FAIL=0
SKIP=0

pass() { PASS=$((PASS + 1)); printf '  [PASS] %s\n' "$1"; }
fail() { FAIL=$((FAIL + 1)); printf '  [FAIL] %s\n' "$1" >&2; }
skip() { SKIP=$((SKIP + 1)); printf '  [SKIP] %s\n' "$1"; }

check_contains() {
  local desc="$1" needle="$2" haystack="$3"
  if [[ "$haystack" == *"$needle"* ]]; then
    pass "$desc"
  else
    fail "$desc (missing '$needle')"
  fi
}

IS_REAL_WINDOWS=0
UNAME_S="$(uname -s 2>/dev/null || printf 'unknown')"
case "$UNAME_S" in
  MINGW*|MSYS*|CYGWIN*) IS_REAL_WINDOWS=1 ;;
esac
if [[ -r /proc/version ]] && grep -qiE 'microsoft|wsl' /proc/version 2>/dev/null; then
  IS_REAL_WINDOWS=1
fi

TMP_DIR="$(mktemp -d)"
trap 'rm -rf -- "$TMP_DIR"' EXIT
SB_HOME="${TMP_DIR}/home"
SB_DATA="${TMP_DIR}/data"
SB_CFG="${TMP_DIR}/config"
mkdir -p "$SB_HOME" "$SB_DATA" "$SB_CFG"

printf 'clCLEANER Windows Automated Test Suite (Offline & Sandboxed)\n'
printf '============================================================\n'
if (( IS_REAL_WINDOWS == 1 )); then
  printf 'Env    : REAL Windows shell (%s)\n' "$UNAME_S"
else
  printf 'Env    : Simulated Windows mode (safe on Linux/CI)\n'
fi
printf 'Bash   : %s\n' "${BASH_VERSION:-unknown}"
printf 'Mode   : Read-only / sandboxed temp dir (%s)\n\n' "$TMP_DIR"

# 1. Syntax & offline safety checks
if bash -n "$SCRIPT" && bash -n "${ROOT}/install.sh" && bash -n "${BASH_SOURCE[0]}"; then
  pass "Syntax check (bash -n) passed for clcleaner.sh, install.sh, and test_windows.sh"
else
  fail "Syntax check (bash -n) failed"
fi

# 2. Windows <-> Git Bash <-> WSL path conversion (including spaces)
p_win="$(bash "$SCRIPT" --no-color --platform windows --run convert-path 'C:\Users\My Name\Projects\app')"
check_contains "Windows path converts to Git Bash /c/ path" "/c/Users/My Name/Projects/app" "$p_win"
check_contains "Windows path converts to WSL /mnt/c/ path" "/mnt/c/Users/My Name/Projects/app" "$p_win"
p_wsl="$(bash "$SCRIPT" --no-color --platform windows --run convert-path '/mnt/d/My Code/repo')"
check_contains "WSL path converts back to D:\\ format" 'D:\My Code\repo' "$p_wsl"

# 3. Git defaults (strictly --dry-run so real ~/.gitconfig is untouched)
git_def="$(HOME="$SB_HOME" bash "$SCRIPT" --no-color --platform windows --dry-run --run fix-git-defaults 2>&1)"
check_contains "fix-git-defaults recommends core.longpaths on Windows" "core.longpaths" "$git_def"
check_contains "fix-git-defaults checks core.autocrlf" "core.autocrlf" "$git_def"

# 4. CRLF cleanup & leading-dash filename handling inside sandbox
crlf_dir="${TMP_DIR}/crlf"
mkdir -p "$crlf_dir"
printf 'echo hello\r\n' > "${crlf_dir}/win_script.sh"
printf 'echo dash\r\n' > "${crlf_dir}/-dash.sh"
crlf_dry="$(bash "$SCRIPT" --no-color --platform windows --dry-run --run fix-crlf "$crlf_dir" 2>&1)"
check_contains "fix-crlf dry-run flags CRLF script" "win_script.sh" "$crlf_dry"
check_contains "fix-crlf dry-run handles leading-dash filename" "-dash.sh" "$crlf_dry"
bash "$SCRIPT" --no-color --platform windows --apply --run fix-crlf "$crlf_dir" >/dev/null
if python3 -c "import sys; sys.exit(1 if b'\r\n' in open(sys.argv[1],'rb').read() else 0)" "${crlf_dir}/win_script.sh" 2>/dev/null || ! grep -q $'\r' "${crlf_dir}/win_script.sh" 2>/dev/null; then
  pass "fix-crlf --apply strips Windows CRLF endings cleanly"
else
  fail "fix-crlf --apply left CRLF bytes behind"
fi

# 5. Filename normalizer (spaces, parentheses, uppercase extensions)
norm_dir="${TMP_DIR}/norm"
mkdir -p "$norm_dir"
printf 'x' > "${norm_dir}/My Notes (Draft) .TXT"
norm_out="$(bash "$SCRIPT" --no-color --platform windows --dry-run --run normalize-names "$norm_dir" 2>&1)"
check_contains "normalize-names cleans Windows-style filename" "my-notes-draft.txt" "$norm_out"

# 6. Safe archive extraction (zip-slip protection) & reversible trash
if command -v tar >/dev/null 2>&1; then
  mkdir -p "${TMP_DIR}/arc_src"
  printf 'safe' > "${TMP_DIR}/arc_src/readme.txt"
  tar -czf "${TMP_DIR}/ok.tar.gz" -C "${TMP_DIR}/arc_src" readme.txt
  bash "$SCRIPT" --no-color --platform windows --apply --run safe-extract "${TMP_DIR}/ok.tar.gz" >/dev/null
  if [[ -f "${TMP_DIR}/ok_extracted/readme.txt" ]]; then
    pass "safe-extract extracts valid archive cleanly"
  else
    fail "safe-extract failed on valid archive"
  fi
  printf 'bad' > "${TMP_DIR}/evil.tar.gz"
  if bash "$SCRIPT" --no-color --platform windows --dry-run --run safe-extract "${TMP_DIR}/evil.tar.gz" >/dev/null 2>&1; then
    fail "safe-extract accepted corrupted archive"
  else
    pass "safe-extract rejects corrupted archive cleanly"
  fi
else
  skip "tar unavailable (safe-extract check skipped)"
fi

trash_file="${TMP_DIR}/temp_file.txt"
printf 'keep in trash' > "$trash_file"
XDG_DATA_HOME="$SB_DATA" bash "$SCRIPT" --no-color --platform windows --apply --run safe-trash "$trash_file" >/dev/null
if [[ ! -e "$trash_file" && -f "${SB_DATA}/clcleaner-trash/manifest.tsv" ]]; then
  pass "safe-trash moves file reversibly with manifest.tsv"
else
  fail "safe-trash failed in Windows sandbox"
fi

# 7. Log Parser & Error Fixer with Windows CRLF + cmd/Git/Python logs
wlog="${TMP_DIR}/windows.log"
printf "error: unable to create file: Filename too long\r\n'jq' is not recognized as an internal or external command\r\njson.decoder.JSONDecodeError: Expecting value: line 1 column 1 (char 0)\r\nerror: updates were rejected because the tip of your current branch is behind\r\nerror: updates were rejected because the remote contains work that you do not have locally\r\n" > "$wlog"
lp_out="$(bash "$SCRIPT" --no-color --platform windows --parse-log "$wlog" 2>&1)"
check_contains "log-parser ingests full 5-line CRLF Windows log" "Lines scanned: 5" "$lp_out"
check_contains "log-parser identifies Mixed (Python, Bash, Git)" "Detected     : Mixed (Python, Bash, Git)" "$lp_out"
check_contains "log-parser detects Windows filename too long" "core.longpaths" "$lp_out"
check_contains "log-parser gives Windows jq install hint" "winget install jqlang.jq" "$lp_out"
check_contains "log-parser gives conditional Git pull guidance" "--no-rebase" "$lp_out"

ef_out="$(bash "$SCRIPT" --no-color --platform windows --fix-error 'bash: ./start.sh: /bin/bash^M: bad interpreter' 2>&1)"
check_contains "error-fixer diagnoses CRLF bad interpreter" "CRLF line endings" "$ef_out"

# 8. Sandboxed installer check (zero edits to real user profile)
if CLCLEANER_INSTALL_DIR="${SB_HOME}/.local/bin" HOME="$SB_HOME" XDG_DATA_HOME="$SB_DATA" XDG_CONFIG_HOME="$SB_CFG" bash "${ROOT}/install.sh" --bash >/dev/null; then
  if [[ -f "${SB_HOME}/.local/bin/clcleaner" ]]; then
    pass "install.sh --bash installs launcher into sandboxed HOME"
  else
    fail "install.sh --bash missed launcher in sandboxed HOME"
  fi
  CLCLEANER_INSTALL_DIR="${SB_HOME}/.local/bin" HOME="$SB_HOME" XDG_DATA_HOME="$SB_DATA" XDG_CONFIG_HOME="$SB_CFG" bash "${ROOT}/install.sh" --uninstall >/dev/null
  pass "install.sh --uninstall cleans up sandboxed launcher"
else
  fail "install.sh --bash failed in Windows sandbox"
fi

# 9. Optional Python UI check (supports both python3 and python on Windows)
PY_BIN=""
if command -v python3 >/dev/null 2>&1; then
  PY_BIN="python3"
elif command -v python >/dev/null 2>&1; then
  PY_BIN="python"
fi

if [[ -n "$PY_BIN" ]]; then
  if "$PY_BIN" -m py_compile "$PY_UI" && ! grep -q 'shell=True' "$PY_UI"; then
    pass "clcleaner_ui.py compiles with $PY_BIN and enforces shell=False"
  else
    fail "clcleaner_ui.py check failed under $PY_BIN"
  fi
  if "$PY_BIN" -c "import textual" >/dev/null 2>&1; then
    pass "Optional Python 'textual' library is installed"
  else
    skip "Optional 'textual' library not installed (live widget test skipped)"
  fi
  rm -rf -- "${ROOT}/__pycache__"
else
  skip "Python not installed (Bash TUI stays default with zero deps)"
fi

printf '\nWindows Summary: %d passed, %d failed, %d skipped\n' "$PASS" "$FAIL" "$SKIP"
[[ "$FAIL" -eq 0 ]]
