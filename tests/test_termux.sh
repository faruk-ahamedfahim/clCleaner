#!/usr/bin/env bash
# Safe, free, offline automated test suite for Termux (Android).
# Runs safely on real Termux OR in simulated mode on Linux/CI (never edits real $PREFIX, ~/storage, or /sdcard).
# Usage: bash tests/test_termux.sh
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

IS_REAL_TERMUX=0
if [[ -n "${TERMUX_VERSION:-}" || "${PREFIX:-}" == *"/com.termux/files/usr"* ]]; then
  IS_REAL_TERMUX=1
fi

TMP_DIR="$(mktemp -d)"
trap 'rm -rf -- "$TMP_DIR"' EXIT
SB_HOME="${TMP_DIR}/home"
SB_DATA="${TMP_DIR}/data"
SB_CFG="${TMP_DIR}/config"
SB_PREFIX="${TMP_DIR}/termux_prefix"
mkdir -p "$SB_HOME" "$SB_DATA" "$SB_CFG" "${SB_PREFIX}/etc" "${SB_PREFIX}/bin"

printf 'clCLEANER Termux (Android) Automated Test Suite (Offline & Sandboxed)\n'
printf '=====================================================================\n'
if (( IS_REAL_TERMUX == 1 )); then
  printf 'Env    : REAL Termux (%s)\n' "${TERMUX_VERSION:-detected via PREFIX}"
else
  printf 'Env    : Simulated Termux mode (safe on Linux/CI)\n'
fi
printf 'Bash   : %s\n' "${BASH_VERSION:-unknown}"
printf 'Mode   : Read-only / sandboxed temp dir (%s)\n\n' "$TMP_DIR"

# 1. Syntax & offline checks
if bash -n "$SCRIPT" && bash -n "${ROOT}/install.sh" && bash -n "${BASH_SOURCE[0]}"; then
  pass "Syntax check (bash -n) passed for clcleaner.sh, install.sh, and test_termux.sh"
else
  fail "Syntax check (bash -n) failed"
fi

# 2. Termux doctor (read-only)
doc_out="$(HOME="$SB_HOME" PREFIX="$SB_PREFIX" bash "$SCRIPT" --no-color --platform termux --run termux-doctor 2>&1)"
check_contains "termux-doctor reports storage symlink status read-only" "Storage symlink" "$doc_out"
check_contains "termux-doctor reports UTF-8 locale status read-only" "Locale LANG" "$doc_out"

# 3. Termux net-diag offline resolver reading ($PREFIX/etc/resolv.conf + hosts)
printf 'nameserver 9.9.9.9\n' > "${SB_PREFIX}/etc/resolv.conf"
printf '127.0.0.1 localhost\n' > "${SB_PREFIX}/etc/hosts"
net_out="$(HOME="$SB_HOME" PREFIX="$SB_PREFIX" bash "$SCRIPT" --no-color --platform termux --run net-diag 2>&1)"
check_contains "net-diag stays offline by default on Termux" "Zero outbound traffic sent" "$net_out"
check_contains "net-diag reads \$PREFIX/etc/resolv.conf" "9.9.9.9" "$net_out"
check_contains "net-diag reports loopback OK" "OK" "$net_out"

# Verify --online handles missing DNS lookup binaries gracefully (no real network request sent)
empty_bin="${TMP_DIR}/empty_bin"
mkdir -p "$empty_bin"
for t in grep head uname; do
  if command -v "$t" >/dev/null 2>&1; then
    ln -s "$(command -v "$t")" "${empty_bin}/${t}"
  fi
done
bash_bin="$(command -v bash)"
miss_dns="$(PATH="$empty_bin" HOME="$SB_HOME" PREFIX="$SB_PREFIX" "$bash_bin" "$SCRIPT" --no-color --platform termux --online --run net-diag 2>&1)"
check_contains "net-diag --online explains missing DNS lookup tools cleanly" "No DNS lookup tool found" "$miss_dns"

# 4. Termux shebang fixer (CRLF + /bin/bash + /usr/bin/env python3)
sheb_dir="${TMP_DIR}/scripts"
mkdir -p "$sheb_dir"
printf '#!/bin/bash\r\necho hello\r\n' > "${sheb_dir}/bad_bash.sh"
printf '#!/usr/bin/env python3\nprint("ok")\n' > "${sheb_dir}/env_py.py"
sheb_dry="$(HOME="$SB_HOME" PREFIX="$SB_PREFIX" bash "$SCRIPT" --no-color --platform termux --dry-run --run termux-fix-shebangs "$sheb_dir" 2>&1)"
check_contains "termux-fix-shebangs flags CRLF #!/bin/bash" "bad_bash.sh" "$sheb_dry"
check_contains "termux-fix-shebangs flags #!/usr/bin/env python3" "env_py.py" "$sheb_dry"

# 5. Android 10+ port-inspector notice
port_out="$(HOME="$SB_HOME" PREFIX="$SB_PREFIX" bash "$SCRIPT" --no-color --platform termux --run port-inspector 8080 2>&1)"
check_contains "port-inspector explains Android 10+ /proc/net/tcp restriction" "Android 10+" "$port_out"

# 6. Protected Termux roots in safe-trash ($PREFIX and /sdcard)
if PREFIX="$SB_PREFIX" bash "$SCRIPT" --no-color --platform termux --run safe-trash "$SB_PREFIX" >/dev/null 2>&1; then
  fail "safe-trash failed to block Termux \$PREFIX"
else
  pass "safe-trash refuses Termux \$PREFIX"
fi
if bash "$SCRIPT" --no-color --platform termux --run safe-trash "/sdcard" >/dev/null 2>&1; then
  fail "safe-trash failed to block /sdcard"
else
  pass "safe-trash refuses /sdcard root"
fi
trash_f="${TMP_DIR}/junk.txt"
printf 'safe delete' > "$trash_f"
XDG_DATA_HOME="$SB_DATA" PREFIX="$SB_PREFIX" bash "$SCRIPT" --no-color --platform termux --apply --run safe-trash "$trash_f" >/dev/null
if [[ ! -e "$trash_f" && -f "${SB_DATA}/clcleaner-trash/manifest.tsv" ]]; then
  pass "safe-trash works reversibly inside sandboxed XDG_DATA_HOME"
else
  fail "safe-trash reversible move failed"
fi

# 7. Log Parser & Error Fixer (Termux-typical mixed logs + secret redaction)
tlog="${TMP_DIR}/termux.log"
cat > "$tlog" <<'EOF'
bash: ./run.sh: /bin/bash^M: bad interpreter
API_KEY=termux_secret_789 ModuleNotFoundError: No module named 'requests'
bash: jq: command not found
error: updates were rejected because the tip of your current branch is behind
error: updates were rejected because the remote contains work that you do not have locally
EOF
lp_out="$(HOME="$SB_HOME" PREFIX="$SB_PREFIX" bash "$SCRIPT" --no-color --platform termux --parse-log "$tlog" 2>&1)"
check_contains "log-parser ingests full 5-line Termux log" "Lines scanned: 5" "$lp_out"
check_contains "log-parser identifies Mixed (Python, Bash, Git)" "Detected     : Mixed (Python, Bash, Git)" "$lp_out"
check_contains "log-parser counts duplicate Git push errors (x2)" "x2" "$lp_out"
check_contains "log-parser suggests Termux pkg install jq" "pkg install jq" "$lp_out"
if [[ "$lp_out" == *"<REDACTED>"* && "$lp_out" != *"termux_secret_789"* ]]; then
  pass "log-parser redacts secrets on Termux"
else
  fail "log-parser leaked secret token!"
fi

ef_out="$(HOME="$SB_HOME" PREFIX="$SB_PREFIX" bash "$SCRIPT" --no-color --platform termux --fix-error 'error: externally-managed-environment' 2>&1)"
check_contains "error-fixer diagnoses PEP 668 cleanly on Termux" "venv" "$ef_out"

# 8. Sandboxed install & uninstall (never modifies real Termux $PREFIX)
if CLCLEANER_INSTALL_DIR="${SB_PREFIX}/bin" HOME="$SB_HOME" XDG_DATA_HOME="$SB_DATA" XDG_CONFIG_HOME="$SB_CFG" bash "${ROOT}/install.sh" --bash >/dev/null; then
  if [[ -x "${SB_PREFIX}/bin/clcleaner" ]]; then
    ver="$("${SB_PREFIX}/bin/clcleaner" --version)"
    check_contains "Installed Termux launcher runs --version inside sandboxed PREFIX/bin" "clCLEANER" "$ver"
  else
    fail "install.sh --bash did not create launcher in sandboxed PREFIX/bin"
  fi
  CLCLEANER_INSTALL_DIR="${SB_PREFIX}/bin" HOME="$SB_HOME" XDG_DATA_HOME="$SB_DATA" XDG_CONFIG_HOME="$SB_CFG" bash "${ROOT}/install.sh" --uninstall >/dev/null
  if [[ ! -e "${SB_PREFIX}/bin/clcleaner" ]]; then
    pass "install.sh --uninstall cleanly removed sandboxed PREFIX/bin launcher"
  else
    fail "install.sh --uninstall left launcher behind in sandboxed PREFIX/bin"
  fi
else
  fail "install.sh --bash failed in sandboxed Termux test"
fi

# 9. Optional Python UI checks (zero pkg/pip installs)
if command -v python3 >/dev/null 2>&1; then
  if python3 -m py_compile "$PY_UI" && python3 - "$ROOT" <<'PY' >/dev/null; then
import sys, pathlib
root = pathlib.Path(sys.argv[1])
sys.path.insert(0, str(root))
import clcleaner_ui as ui
rc, out = ui.run_core_action(root / "clcleaner.sh", "log-parser", True, "bash: jq: command not found\nerror: updates were rejected (non-fast-forward)")
assert rc == 0 and "pkg install jq" in out and "Lines scanned: 2" in out, out
PY
    pass "clcleaner_ui.py compiles and delegates multiline logs via stdin"
  else
    fail "clcleaner_ui.py Termux delegation check failed"
  fi
  if python3 -c "import textual" >/dev/null 2>&1; then
    pass "Optional Python 'textual' library is installed"
  else
    skip "Optional 'textual' library not installed (live widget test skipped)"
  fi
  rm -rf -- "${ROOT}/__pycache__"
else
  skip "python3 not installed (Bash TUI remains default with zero deps)"
fi

if (( IS_REAL_TERMUX == 1 )); then
  # Read-only check of real Termux storage hint (never writes to it)
  if [[ -d "${HOME}/storage" ]]; then
    pass "Real Termux ~/storage link exists (read-only check)"
  else
    skip "Real Termux ~/storage not linked (optional: run termux-setup-storage manually)"
  fi
fi

printf '\nTermux Summary: %d passed, %d failed, %d skipped\n' "$PASS" "$FAIL" "$SKIP"
[[ "$FAIL" -eq 0 ]]
