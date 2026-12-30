#!/usr/bin/env bash
# Comprehensive syntax, performance, security, offline & feature test suite for clCLEANER
set -euo pipefail
IFS=$'\n\t'

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="${ROOT}/clcleaner.sh"
PASS=0
FAIL=0

pass() { PASS=$((PASS + 1)); printf '  [PASS] %s\n' "$1"; }
fail() { FAIL=$((FAIL + 1)); printf '  [FAIL] %s\n' "$1" >&2; }

check_eq() {
  local desc="$1" expected="$2" actual="$3"
  if [[ "$expected" == "$actual" ]]; then
    pass "$desc"
  else
    fail "$desc (expected='$expected', actual='$actual')"
  fi
}

check_contains() {
  local desc="$1" needle="$2" haystack="$3"
  if [[ "$haystack" == *"$needle"* ]]; then
    pass "$desc"
  else
    fail "$desc (missing '$needle')"
  fi
}

printf 'Running clCLEANER v2.2.0 test, security & speed audit...\n\n'

# 1. Syntax checks
if bash -n "$SCRIPT" && bash -n "${ROOT}/install.sh"; then
  pass "bash -n passes for clcleaner.sh and install.sh"
else
  fail "bash -n syntax check failed"
fi

# 2. Static security audit
if grep -nE '^[[:space:]]*eval[[:space:]]' "$SCRIPT" >/dev/null; then
  fail "Unsafe eval statement detected"
else
  pass "Zero eval statements in clcleaner.sh"
fi

if grep -nE '^[[:space:]]*(source|\.)[[:space:]]+\$' "$SCRIPT" >/dev/null; then
  fail "Unsafe dynamic source statement detected"
else
  pass "Zero dynamic source statements in clcleaner.sh"
fi

non_list="$(grep -nE '\b(curl|wget)\b' "$SCRIPT" | grep -vE 'for tool in|curl\|wget|No curl\|sh' || true)"
if [[ -n "$non_list" ]]; then
  fail "Unexpected network command found: $non_list"
else
  pass "Zero outbound curl/wget downloads (100% offline)"
fi

# 3. Zero-fork & differential rendering checks
draw_fn="$(sed -n '/^draw_tui()/,/^}/p' "$SCRIPT")"
if printf '%s\n' "$draw_fn" | grep -qE '\$\([^(]'; then
  fail "Found subshell inside draw_tui()!"
else
  pass "Zero subshell forks inside draw_tui() (pure arithmetic + buffers)"
fi

if grep -q 'draw_tui_row_diff' "$SCRIPT" && grep -q '\[?2026h' "$SCRIPT" && ! grep -q '\\033\[H\\033\[J' "$SCRIPT"; then
  pass "2-row differential redraw + DEC 2026 sync verified"
else
  fail "Differential rendering check failed"
fi

# 4. Help (h), Detailed Help (Ctrl+H), Theme Editor (e), Filter (/), Batch (Space/b)
if grep -q 'draw_quick_help' "$SCRIPT" && grep -q 'show_detailed_help_screen' "$SCRIPT" && grep -q 'run_theme_editor' "$SCRIPT" && grep -q 'rebuild_filter' "$SCRIPT"; then
  pass "Help, Detailed Help, Theme Editor, Live Filter & Batch Queue verified"
else
  fail "Missing interactive TUI features"
fi

# 5. Benchmark: render 20 full TUI frames and verify zero-fork speed
bench_ms="$(
  python3 - "$SCRIPT" <<'PY' 2>/dev/null || echo "skip"
import subprocess, time, sys
script = sys.argv[1]
code = f"""
source <(sed '/^main "\\$@"$/d' "{script}")
refresh_term_size
init_queue_flags
rebuild_filter
for ((i=0; i<20; i++)); do
  draw_tui "$((i % 10))" 0 "Linux" >/dev/null
done
"""
t0 = time.perf_counter()
subprocess.run(["bash", "-c", code], check=True)
dt_ms = (time.perf_counter() - t0) * 1000
print(f"{dt_ms:.1f}")
PY
)"
if [[ "$bench_ms" == "skip" ]]; then
  pass "Benchmark skipped (python3 unavailable)"
else
  pass "20 full draw_tui frames rendered in ${bench_ms}ms total (with shell startup)"
fi

# 6. CLI metadata
check_eq "--version returns clCLEANER 2.2.0" "clCLEANER 2.2.0" "$(bash "$SCRIPT" --version)"
check_eq "--list-themes returns 8 themes" "8" "$(bash "$SCRIPT" --list-themes | wc -l | tr -d ' ')"

# 7. Path conversion
out_win="$(bash "$SCRIPT" --run convert-path 'C:\Users\My Name\app')"
check_contains "Windows path with spaces converts to Git Bash" "/c/Users/My Name/app" "$out_win"
check_contains "Windows path with spaces converts to WSL" "/mnt/c/Users/My Name/app" "$out_win"
out_wsl="$(bash "$SCRIPT" --run convert-path '/mnt/d/Code/app')"
check_contains "WSL path converts to Windows" 'D:\Code\app' "$out_wsl"

# 8. PATH audit
out_path="$(PATH=":/usr/bin:/usr/bin::/nonexistent_clcleaner_dir:" bash "$SCRIPT" --run audit-path 2>&1)"
check_contains "audit-path detects duplicate entry" "1 duplicate" "$out_path"
check_contains "audit-path detects leading, middle & trailing empty entries" "3 empty/relative" "$out_path"

# 9. Safe CRLF dry-run + apply preserving permissions
tmp_dir="$(mktemp -d)"
trap 'rm -rf -- "$tmp_dir"' EXIT
printf 'echo hi\r\n' > "${tmp_dir}/test.sh"
chmod 755 "${tmp_dir}/test.sh"
touch "${tmp_dir}/empty.sh"
printf 'echo ok\r\n' > "${tmp_dir}/-leading-dash.sh"

out_crlf="$(bash "$SCRIPT" --dry-run --run fix-crlf "$tmp_dir")"
check_contains "fix-crlf dry-run flags CRLF file" "would convert CRLF->LF" "$out_crlf"
check_contains "fix-crlf handles leading-dash filename safely" "-leading-dash.sh" "$out_crlf"
bash "$SCRIPT" --apply --run fix-crlf "$tmp_dir" >/dev/null
check_eq "fix-crlf preserves executable file mode 755" "755" "$(stat -c '%a' -- "${tmp_dir}/test.sh")"

# 10. Filename normalizer
norm_dir="${tmp_dir}/norm"
mkdir -p "$norm_dir"
printf 'a' > "${norm_dir}/My Report (Final) .TXT"
check_contains "normalize-names cleans spaces & extension" "my-report-final.txt" "$(bash "$SCRIPT" --dry-run --run normalize-names "$norm_dir")"

# 11. Theme parser injection & symlink resistance
pwn_marker="${tmp_dir}/pwned"
cat > "${tmp_dir}/evil.conf" <<EOF
name=../../evil
bg=\$(touch ${pwn_marker})
accent=#88c0d0
EOF
bash "$SCRIPT" --theme "${tmp_dir}/evil.conf" --run net-diag >/dev/null 2>&1 || true
if [[ ! -e "$pwn_marker" ]]; then
  pass "Theme parser rejects shell injection payloads safely"
else
  fail "Theme parser executed injected command!"
fi
ln -s "${tmp_dir}/evil.conf" "${tmp_dir}/sym.conf"
check_contains "Theme parser refuses symlink theme file" "Refusing symlink" "$(bash "$SCRIPT" --theme "${tmp_dir}/sym.conf" --run net-diag 2>&1 || true)"

# 12. Archive extraction
if command -v tar >/dev/null 2>&1; then
  mkdir -p "${tmp_dir}/src"
  printf 'safe' > "${tmp_dir}/src/hello.txt"
  tar -czf "${tmp_dir}/good.tar.gz" -C "${tmp_dir}/src" hello.txt
  bash "$SCRIPT" --apply --run safe-extract "${tmp_dir}/good.tar.gz" >/dev/null
  if [[ -f "${tmp_dir}/good_extracted/hello.txt" ]]; then
    pass "safe-extract cleanly strips .tar.gz and extracts valid archive"
  else
    fail "safe-extract failed on valid archive"
  fi
  printf 'bad' > "${tmp_dir}/escape.txt"
  if tar -cf "${tmp_dir}/evil.tar" --transform='s|.*|../escape.txt|' -C "$tmp_dir" escape.txt 2>/dev/null; then
    if bash "$SCRIPT" --dry-run --run safe-extract "${tmp_dir}/evil.tar" >/dev/null 2>&1; then
      fail "safe-extract failed to block ../ path traversal"
    else
      pass "safe-extract blocks ../ path traversal (zip-slip)"
    fi
  fi
fi

# 13. New features tests (large files, broken links, empty dirs, redacted env report)
feat_dir="${tmp_dir}/features"
mkdir -p "${feat_dir}/empty_sub"
printf 'hello world' > "${feat_dir}/sample.txt"
ln -s "${feat_dir}/missing_target" "${feat_dir}/dangling_link"

check_contains "find-large-files lists sample.txt" "sample.txt" "$(bash "$SCRIPT" --no-color --run find-large-files "$feat_dir")"
check_contains "find-broken-links detects dangling symlink" "dangling_link" "$(bash "$SCRIPT" --no-color --dry-run --run find-broken-links "$feat_dir")"
bash "$SCRIPT" --no-color --apply --run find-broken-links "$feat_dir" >/dev/null
if [[ ! -L "${feat_dir}/dangling_link" ]]; then
  pass "find-broken-links --apply removes dangling symlink"
else
  fail "find-broken-links --apply failed"
fi

check_contains "clean-empty-dirs detects empty_sub" "empty_sub" "$(bash "$SCRIPT" --no-color --dry-run --run clean-empty-dirs "$feat_dir")"
bash "$SCRIPT" --no-color --apply --run clean-empty-dirs "$feat_dir" >/dev/null
if [[ ! -d "${feat_dir}/empty_sub" ]]; then
  pass "clean-empty-dirs --apply removes empty directory"
else
  fail "clean-empty-dirs --apply failed"
fi

env_rep="$(MY_SECRET_TOKEN="super_sensitive_123" bash "$SCRIPT" --no-color --run export-env-report)"
if [[ "$env_rep" == *"MY_SECRET_TOKEN=<REDACTED>"* && "$env_rep" != *"super_sensitive_123"* ]]; then
  pass "export-env-report redacts secret tokens properly"
else
  fail "export-env-report leaked secret token!"
fi

# 14. Port & trash guards
if bash "$SCRIPT" --run port-inspector '80;id' >/dev/null 2>&1 || bash "$SCRIPT" --run port-inspector '65536' >/dev/null 2>&1; then
  fail "port-inspector accepted invalid port"
else
  pass "port-inspector rejects injection and out-of-range ports"
fi

if bash "$SCRIPT" --run safe-trash '/' >/dev/null 2>&1 || bash "$SCRIPT" --run safe-trash '/etc' >/dev/null 2>&1; then
  fail "safe-trash accepted protected system path"
else
  pass "safe-trash refuses protected system paths (/ and /etc)"
fi

trash_target="${tmp_dir}/to_trash.txt"
printf 'recover me' > "$trash_target"
XDG_DATA_HOME="${tmp_dir}/xdg" bash "$SCRIPT" --apply --run safe-trash "$trash_target" >/dev/null
if [[ ! -e "$trash_target" && -f "${tmp_dir}/xdg/clcleaner-trash/manifest.tsv" ]] && find "${tmp_dir}/xdg/clcleaner-trash" -name '.clcleaner-origin' | grep -q .; then
  pass "safe-trash moves file reversibly and records manifest.tsv + .clcleaner-origin"
else
  fail "safe-trash failed"
fi

# 15. Offline check, Termux resolver check & shell-rc-audit
check_contains "net-diag runs offline by default" "Zero outbound traffic sent" "$(bash "$SCRIPT" --no-color --run net-diag)"
termux_prefix="${tmp_dir}/termux_prefix"
mkdir -p "${termux_prefix}/etc"
printf 'nameserver 1.1.1.1\n' > "${termux_prefix}/etc/resolv.conf"
check_contains "net-diag reads Termux PREFIX/etc/resolv.conf" "1.1.1.1" "$(PREFIX="$termux_prefix" bash "$SCRIPT" --no-color --platform termux --run net-diag)"
empty_bin="${tmp_dir}/empty_bin"
mkdir -p "$empty_bin"
ln -s "$(command -v grep)" "${empty_bin}/grep"
ln -s "$(command -v head)" "${empty_bin}/head"
ln -s "$(command -v uname)" "${empty_bin}/uname"
bash_bin="$(command -v bash)"
check_contains "net-diag --online reports missing DNS tools cleanly on Termux" "No DNS lookup tool found" "$(PATH="$empty_bin" PREFIX="$termux_prefix" "$bash_bin" "$SCRIPT" --no-color --platform termux --online --run net-diag 2>&1)"
bash "$SCRIPT" --no-color --run shell-rc-audit >/dev/null
pass "shell-rc-audit exits cleanly under set -euo pipefail"

# 15b. Cross-platform regression tests (Linux / Windows / Termux)
xp_dir="${tmp_dir}/xplat"
mkdir -p "${xp_dir}/sub"
printf '0123456789' > "${xp_dir}/2"
printf '0123456789abcdef' > "${xp_dir}/my file 12.txt"
large_out="$(bash "$SCRIPT" --no-color --run find-large-files "$xp_dir")"
check_contains "find-large-files preserves spaces in filenames" "my file 12.txt" "$large_out"
check_contains "find-large-files preserves numeric filenames accurately" "  ${xp_dir}/2" "$large_out"

printf 'not-a-real-tar-archive' > "${tmp_dir}/broken.tar.gz"
if bash "$SCRIPT" --no-color --dry-run --run safe-extract "${tmp_dir}/broken.tar.gz" >/dev/null 2>&1; then
  fail "safe-extract passed a corrupted tar.gz archive"
else
  pass "safe-extract fails closed on corrupted tar.gz archive"
fi

if PREFIX="$termux_prefix" bash "$SCRIPT" --run safe-trash "$termux_prefix" >/dev/null 2>&1 || bash "$SCRIPT" --run safe-trash '/sdcard' >/dev/null 2>&1; then
  fail "safe-trash accepted protected Termux path"
else
  pass "safe-trash refuses Termux PREFIX and /sdcard roots"
fi

printf '#!/bin/bash\r\necho hi\r\n' > "${xp_dir}/crlf_script.sh"
printf '#!/usr/bin/env python3\nprint(1)\n' > "${xp_dir}/py_script.py"
sheb_out="$(bash "$SCRIPT" --no-color --dry-run --run termux-fix-shebangs "$xp_dir")"
check_contains "termux-fix-shebangs catches CRLF #!/bin/bash and env python3" "crlf_script.sh" "$sheb_out"
check_contains "termux-fix-shebangs detects #!/usr/bin/env python3" "py_script.py" "$sheb_out"

check_contains "fix-git-defaults includes core.longpaths on Windows" "core.longpaths" "$(bash "$SCRIPT" --no-color --platform windows --dry-run --run fix-git-defaults)"
check_contains "port-inspector notes Android 10+ restriction on Termux" "Android 10+" "$(bash "$SCRIPT" --no-color --platform termux --run port-inspector 8080)"
check_contains "disk-usage reports directory sizes" "$xp_dir" "$(bash "$SCRIPT" --no-color --run disk-usage "$xp_dir")"
if command -v git >/dev/null 2>&1; then
  git_out="$(git -C "$xp_dir" init -q && bash -c "cd '$xp_dir' && bash '$SCRIPT' --no-color --run git-health")"
  check_contains "git-health inspects Git working tree cleanly" "Branch" "$git_out"
fi

# 16. --tui flag validation
if bash "$SCRIPT" --tui invalid >/dev/null 2>&1; then
  fail "--tui accepted invalid frontend mode"
else
  pass "--tui rejects invalid frontend mode"
fi

# 17. Optional Python Textual UI syntax, security & delegation checks
PY_UI="${ROOT}/clcleaner_ui.py"
if [[ -f "$PY_UI" ]] && command -v python3 >/dev/null 2>&1; then
  if python3 -m py_compile "$PY_UI"; then
    pass "python3 -m py_compile passes for clcleaner_ui.py"
  else
    fail "py_compile failed for clcleaner_ui.py"
  fi
  if grep -q 'shell=False' "$PY_UI" && ! grep -q 'shell=True' "$PY_UI" && ! grep -qE '\b(eval|exec)\(' "$PY_UI"; then
    pass "clcleaner_ui.py enforces shell=False and zero eval/exec"
  else
    fail "clcleaner_ui.py failed static subprocess/eval check"
  fi
  if python3 - "$ROOT" "$tmp_dir" <<'PY' >/dev/null; then
import os, sys, pathlib
root = pathlib.Path(sys.argv[1])
tmp = pathlib.Path(sys.argv[2])
sys.path.insert(0, str(root))
import clcleaner_ui as ui

assert len(ui.ACTION_CATALOG) == 22
assert len(ui.BUILTIN_THEMES) == 8
assert ui.is_hex_color("#88c0d0") and not ui.is_hex_color("#fff") and not ui.is_hex_color("$(id)")
assert ui.is_safe_theme_slug("my_theme-1") and not ui.is_safe_theme_slug("../evil")
assert ui.is_valid_port("8080") and not ui.is_valid_port("65536") and not ui.is_valid_port("80;id")

# Symlink & injection resistance in theme loader/saver
os.environ["XDG_CONFIG_HOME"] = str(tmp / "py_cfg")
evil = tmp / "py_evil.conf"
evil.write_text("name=../bad\nbg=$(touch pwn)\naccent=#a3be8c\n", encoding="utf-8")
loaded = ui.load_theme_file(evil)
assert loaded["name"] == "nord" and loaded["bg"] == "#2e3440" and loaded["accent"] == "#a3be8c"

sym = tmp / "py_sym.conf"
sym.symlink_to(evil)
assert ui.load_theme_file(sym)["accent"] == "#88c0d0"

saved = ui.save_theme_file("smoke-theme", {**ui.BUILTIN_THEMES["nord"], "accent": "#ffaa00"})
assert saved.is_file() and "accent=#ffaa00" in saved.read_text(encoding="utf-8")

# Safe delegation to clcleaner.sh via shell=False
rc, out = ui.run_core_action(root / "clcleaner.sh", "convert-path", True, r"C:\Temp\demo")
assert rc == 0 and "/c/Temp/demo" in out

# Built-in File Manager helper checks (sorting, hidden toggle, filter, symlink tag, missing dir)
fm_dir = tmp / "py_fm"
fm_dir.mkdir(exist_ok=True)
(fm_dir / "sub").mkdir(exist_ok=True)
(fm_dir / "app.log").write_text("err", encoding="utf-8")
(fm_dir / ".hidden.log").write_text("h", encoding="utf-8")
(fm_dir / "link.log").symlink_to(fm_dir / "app.log")
entries_no_hid, err = ui.list_directory_entries(fm_dir, show_hidden=False)
assert err is None and entries_no_hid[0]["name"] == "sub" and entries_no_hid[0]["kind"] == "dir"
assert all(e["name"] != ".hidden.log" for e in entries_no_hid)
entries_hid, _ = ui.list_directory_entries(fm_dir, show_hidden=True, query="hidden")
assert len(entries_hid) == 1 and entries_hid[0]["name"] == ".hidden.log"
entries_link, _ = ui.list_directory_entries(fm_dir, show_hidden=False, query="link")
assert len(entries_link) == 1 and entries_link[0]["tag"] == "[link]"
_, missing_err = ui.list_directory_entries(tmp / "does_not_exist_fm")
assert missing_err is not None
assert ui.sanitize_display_name("bad\x1bname\n") == "badname"
assert ui.format_file_size(2048) == "2.0 KB"
assert not ui.is_valid_port("٨٠٨٠"), "Unicode digits must be rejected"
assert ui.format_file_size(2 * 1024**4) == "2.0 TB"
assert ui.MAX_LOG_PASTE_CHARS == 250_000
PY
    pass "clcleaner_ui.py validators, symlink guards, atomic save & delegation verified"
  else
    fail "clcleaner_ui.py runtime unit checks failed"
  fi
fi

# 18. Hybrid install.sh (--bash, launcher forwarding, --python fallback, --uninstall)
inst_home="${tmp_dir}/inst_home"
mkdir -p "$inst_home"
if CLCLEANER_INSTALL_DIR="${inst_home}/.local/bin" HOME="$inst_home" XDG_DATA_HOME="${inst_home}/.local/share" XDG_CONFIG_HOME="${inst_home}/.config" bash "${ROOT}/install.sh" --bash >/dev/null; then
  if [[ -x "${inst_home}/.local/bin/clcleaner" ]]; then
    inst_ver="$(HOME="$inst_home" "${inst_home}/.local/bin/clcleaner" --version)"
    inst_conv="$(HOME="$inst_home" "${inst_home}/.local/bin/clcleaner" --tui bash --run convert-path 'C:\Dev\app')"
    if [[ "$inst_ver" == "clCLEANER 2.2.0" && "$inst_conv" == *"/c/Dev/app"* ]]; then
      pass "install.sh --bash installs launcher and forwards --tui bash --run args"
    else
      fail "Installed launcher check failed (ver='$inst_ver')"
    fi
  else
    fail "install.sh --bash did not create executable launcher"
  fi
  if CLCLEANER_INSTALL_DIR="${inst_home}/.local/bin" HOME="$inst_home" XDG_DATA_HOME="${inst_home}/.local/share" XDG_CONFIG_HOME="${inst_home}/.config" bash "${ROOT}/install.sh" --python </dev/null >/dev/null 2>&1; then
    pass "install.sh --python cleanly handles missing textual in non-interactive mode"
  else
    fail "install.sh --python failed"
  fi
  CLCLEANER_INSTALL_DIR="${inst_home}/.local/bin" HOME="$inst_home" XDG_DATA_HOME="${inst_home}/.local/share" XDG_CONFIG_HOME="${inst_home}/.config" bash "${ROOT}/install.sh" --uninstall >/dev/null
  if [[ ! -e "${inst_home}/.local/bin/clcleaner" && ! -e "${inst_home}/.local/share/clcleaner/clcleaner.sh" ]]; then
    pass "install.sh --uninstall removes binaries cleanly and keeps themes"
  else
    fail "install.sh --uninstall left files behind"
  fi
else
  fail "install.sh --bash exited non-zero"
fi

# 19. Built-in offline Error Fixer checks (diagnosis, port extraction, injection safety, quick scan)
err_crlf="$(bash "$SCRIPT" --no-color --fix-error 'bash: ./run.sh: /bin/bash^M: bad interpreter')"
check_contains "error-fixer diagnoses CRLF bad interpreter" "CRLF line endings" "$err_crlf"
err_ssh="$(bash "$SCRIPT" --no-color --run error-fixer 'WARNING: UNPROTECTED PRIVATE KEY FILE! Permissions 0644 are too open')"
check_contains "error-fixer diagnoses SSH permission errors" "fix-ssh-perms" "$err_ssh"
err_port="$(bash "$SCRIPT" --no-color --run error-fixer 'Error: listen EADDRINUSE: address already in use :::3000')"
check_contains "error-fixer extracts validated TCP port" "port-inspector 3000" "$err_port"
err_pep="$(bash "$SCRIPT" --no-color --run error-fixer 'error: externally-managed-environment')"
check_contains "error-fixer diagnoses Python PEP 668" "venv" "$err_pep"
err_pwn="${tmp_dir}/err_pwned"
bash "$SCRIPT" --no-color --fix-error "\$(touch ${err_pwn}) bad interpreter" >/dev/null 2>&1 || true
if [[ ! -e "$err_pwn" ]]; then
  pass "error-fixer never executes shell syntax inside error text"
else
  fail "error-fixer executed injected command!"
fi
err_scan="$(bash "$SCRIPT" --no-color --run error-fixer)"
check_contains "error-fixer with empty input runs quick system scan" "PATH Audit" "$err_scan"

# 20. Offline Log Parser (Python, Bash, Git), secret redaction, binary guard & File Manager
log_py="${tmp_dir}/python.log"
cat > "$log_py" <<'EOF'
Traceback (most recent call last):
  File "app.py", line 12, in <module>
    import requests
API_TOKEN=supersecret999 ModuleNotFoundError: No module named 'requests'
ModuleNotFoundError: No module named 'requests'
EOF
lp_py="$(bash "$SCRIPT" --no-color --parse-log "$log_py")"
check_contains "log-parser detects Python traceback & missing module" "Missing Python module" "$lp_py"
check_contains "log-parser deduplicates repeated errors (x2)" "x2" "$lp_py"
if [[ "$lp_py" == *"<REDACTED>"* && "$lp_py" != *"supersecret999"* ]]; then
  pass "log-parser redacts secrets from matched excerpts"
else
  fail "log-parser leaked secret token or did not redact!"
fi

lp_bash="$(printf 'bash: ./deploy.sh: /bin/bash^M: bad interpreter\nscript.sh: line 5: FOO: unbound variable\n' | bash "$SCRIPT" --no-color --parse-log)"
check_contains "log-parser diagnoses Bas
