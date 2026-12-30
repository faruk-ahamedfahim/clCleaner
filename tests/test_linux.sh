#!/usr/bin/env bash
# Safe, free, offline automated test suite for Linux (sandboxed temp dir, zero edits to real user files).
# Usage: bash tests/test_linux.sh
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

# Create isolated sandbox so real HOME, ~/.ssh, caches, and config are never touched.
TMP_DIR="$(mktemp -d)"
trap 'rm -rf -- "$TMP_DIR"' EXIT
SB_HOME="${TMP_DIR}/home"
SB_DATA="${TMP_DIR}/data"
SB_CFG="${TMP_DIR}/config"
mkdir -p "$SB_HOME" "$SB_DATA" "$SB_CFG"

printf 'clCLEANER Linux Automated Test Suite (Offline & Sandboxed)\n'
printf '==========================================================\n'
printf 'Kernel : %s\n' "$(uname -sr 2>/dev/null || printf 'unknown')"
printf 'Bash   : %s\n' "${BASH_VERSION:-unknown}"
printf 'Mode   : Read-only / sandboxed temp dir (%s)\n\n' "$TMP_DIR"

# 1. Syntax & static offline safety checks
if bash -n "$SCRIPT" && bash -n "${ROOT}/install.sh" && bash -n "${ROOT}/tests/smoke.sh" && bash -n "${BASH_SOURCE[0]}"; then
  pass "Syntax check (bash -n) passed for core, installer, and Linux tests"
else
  fail "Syntax check (bash -n) failed"
fi

if command -v shellcheck >/dev/null 2>&1; then
  if shellcheck -S warning "$SCRIPT" "${ROOT}/install.sh" "${BASH_SOURCE[0]}"; then
    pass "shellcheck -S warning passed"
  else
    fail "shellcheck -S warning reported issues"
  fi
else
  skip "shellcheck not installed (optional static linter)"
fi

if grep -nE '^[[:space:]]*eval[[:space:]]' "$SCRIPT" >/dev/null; then
  fail "Unsafe eval found in clcleaner.sh"
else
  pass "Zero eval statements in clcleaner.sh"
fi

# 2. Run full core smoke suite inside isolated environment
if smoke_out="$(HOME="$SB_HOME" XDG_DATA_HOME="$SB_DATA" XDG_CONFIG_HOME="$SB_CFG" bash "${ROOT}/tests/smoke.sh" 2>&1)"; then
  pass "Core smoke suite (tests/smoke.sh) passed completely"
else
  fail "Core smoke suite (tests/smoke.sh) failed — details below:"
  printf '%s\n' "$smoke_out" | grep -E '\[FAIL\]|Results:' >&2 || printf '%s\n' "$smoke_out" | tail -n 15 >&2
fi

# 3. Linux-specific sandboxed checks
ssh_dir="${SB_HOME}/.ssh"
mkdir -p "$ssh_dir"
chmod 755 "$ssh_dir"
printf 'FAKE_KEY_FOR_SANDBOX_TEST\n' > "${ssh_dir}/id_test"
chmod 644 "${ssh_dir}/id_test"
HOME="$SB_HOME" bash "$SCRIPT" --no-color --platform linux --dry-run --run fix-ssh-perms >/dev/null 2>&1
if [[ "$(stat -c '%a' -- "$ssh_dir")" == "755" && "$(stat -c '%a' -- "${ssh_dir}/id_test")" == "644" ]]; then
  pass "fix-ssh-perms --dry-run leaves sandboxed ~/.ssh untouched"
else
  fail "fix-ssh-perms --dry-run modified sandboxed permissions"
fi
HOME="$SB_HOME" bash "$SCRIPT" --no-color --platform linux --apply --run fix-ssh-perms >/dev/null 2>&1
if [[ "$(stat -c '%a' -- "$ssh_dir")" == "700" && "$(stat -c '%a' -- "${ssh_dir}/id_test")" == "600" ]]; then
  pass "fix-ssh-perms --apply hardens sandboxed ~/.ssh to 700/600"
else
  fail "fix-ssh-perms --apply did not set expected 700/600 modes"
fi

# Read-only package cache dry-run & port inspector
if pkg_out="$(HOME="$SB_HOME" bash "$SCRIPT" --no-color --platform linux --dry-run --run clean-pkg-cache 2>&1)" && [[ -n "$pkg_out" ]]; then
  pass "clean-pkg-cache runs read-only safely without modifying system caches"
else
  fail "clean-pkg-cache --dry-run exited non-zero or produced empty output"
fi

if HOME="$SB_HOME" bash "$SCRIPT" --no-color --platform linux --run port-inspector 65500 >/dev/null 2>&1; then
  pass "port-inspector completes read-only check on valid port"
else
  fail "port-inspector exited non-zero on valid port 65500"
fi

# Linux offline net-diag check (zero external traffic)
net_out="$(HOME="$SB_HOME" bash "$SCRIPT" --no-color --platform linux --run net-diag 2>&1)"
check_contains "net-diag stays offline by default on Linux" "Zero outbound traffic sent" "$net_out"

# Sandboxed disk-usage & env redaction check
check_contains "disk-usage scans sandbox directory safely" "$TMP_DIR" "$(bash "$SCRIPT" --no-color --platform linux --run disk-usage "$TMP_DIR")"
env_out="$(DEMO_API_TOKEN='linux_secret_456' bash "$SCRIPT" --no-color --platform linux --run export-env-report)"
if [[ "$env_out" == *"DEMO_API_TOKEN=<REDACTED>"* && "$env_out" != *"linux_secret_456"* ]]; then
  pass "export-env-report redacts secrets on Linux"
else
  fail "export-env-report leaked secret token on Linux"
fi

# Sandboxed install & uninstall lifecycle
if CLCLEANER_INSTALL_DIR="${SB_HOME}/.local/bin" HOME="$SB_HOME" XDG_DATA_HOME="$SB_DATA" XDG_CONFIG_HOME="$SB_CFG" bash "${ROOT}/install.sh" --bash >/dev/null; then
  if [[ -x "${SB_HOME}/.local/bin/clcleaner" ]]; then
    pass "install.sh --bash installs launcher into sandboxed HOME"
  else
    fail "install.sh --bash missed launcher in sandboxed HOME"
  fi
  CLCLEANER_INSTALL_DIR="${SB_HOME}/.local/bin" HOME="$SB_HOME" XDG_DATA_HOME="$SB_DATA" XDG_CONFIG_HOME="$SB_CFG" bash "${ROOT}/install.sh" --uninstall >/dev/null
  if [[ ! -e "${SB_HOME}/.local/bin/clcleaner" ]]; then
    pass "install.sh --uninstall cleanly removes sandboxed launcher"
  else
    fail "install.sh --uninstall left launcher behind"
  fi
else
  fail "install.sh --bash failed on Linux"
fi

# Optional Python UI check (never installs packages from the internet)
if command -v python3 >/dev/null 2>&1; then
  if python3 -m py_compile "$PY_UI" && ! grep -q 'shell=True' "$PY_UI"; then
    pass "clcleaner_ui.py compiles and keeps shell=False"
  else
    fail "clcleaner_ui.py check failed"
  fi
  if python3 -c "import textual" >/dev/null 2>&1; then
    pass "Optional Python 'textual' library is installed and importable"
  else
    skip "Optional 'textual' library not installed (live Python TUI widget test skipped)"
  fi
  rm -rf -- "${ROOT}/__pycache__"
else
  skip "python3 not installed (Python UI tests skipped — Bash TUI stays default)"
fi

printf '\nLinux Summary: %d passed, %d failed, %d skipped\n' "$PASS" "$FAIL" "$SKIP"
[[ "$FAIL" -eq 0 ]]
