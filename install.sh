#!/usr/bin/env bash
# ==============================================================================
# clCLEANER Interactive Hybrid Installer
# Lets you choose between:
#   1) Bash TUI   (default — zero dependencies, 100% offline)
#   2) Python TUI (Textual — ultra-smooth scrolling & mouse support; optional)
# ==============================================================================
set -euo pipefail
IFS=$'\n\t'

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
CORE_SRC="${SCRIPT_DIR}/clcleaner.sh"
PY_UI_SRC="${SCRIPT_DIR}/clcleaner_ui.py"
REQ_SRC="${SCRIPT_DIR}/requirements.txt"

detect_install_dir() {
  if [[ -n "${TERMUX_VERSION:-}" ]] || [[ "${PREFIX:-}" == *"/com.termux/"* ]]; then
    printf '%s/bin' "$PREFIX"
  elif [[ -d "${HOME}/.local/bin" ]] || mkdir -p -- "${HOME}/.local/bin" 2>/dev/null; then
    printf '%s/.local/bin' "$HOME"
  else
    printf '%s/bin' "$HOME"
  fi
}

INSTALL_DIR="$(detect_install_dir)"
DATA_DIR="${XDG_DATA_HOME:-${HOME}/.local/share}/clcleaner"
THEMES_DIR="${XDG_CONFIG_HOME:-${HOME}/.config}/clcleaner/themes"
BIN_PATH="${INSTALL_DIR}/clcleaner"
CORE_DEST="${DATA_DIR}/clcleaner.sh"
PY_UI_DEST="${DATA_DIR}/clcleaner_ui.py"
VENV_DIR="${DATA_DIR}/venv"

uninstall() {
  rm -f -- "$BIN_PATH" "$CORE_DEST" "$PY_UI_DEST"
  if [[ -d "$VENV_DIR" ]]; then
    rm -rf -- "$VENV_DIR"
  fi
  printf 'Removed clCLEANER from %s and %s\n' "$BIN_PATH" "$DATA_DIR"
  printf '(Saved themes preserved at %s)\n' "$THEMES_DIR"
  exit 0
}

CHOICE=""
while (( $# > 0 )); do
  case "$1" in
    --bash) CHOICE="bash" ;;
    --python) CHOICE="python" ;;
    --uninstall) uninstall ;;
    -h|--help)
      cat <<'EOF'
clCLEANER Installer

Usage:
  bash install.sh            Interactive prompt (choose Bash or Python Textual TUI)
  bash install.sh --bash     Install default zero-dependency Bash TUI (offline)
  bash install.sh --python   Install optional Python Textual TUI + Bash core
  bash install.sh --uninstall Remove clCLEANER binaries and optional venv
EOF
      exit 0
      ;;
    *)
      printf 'error: unknown flag: %s\n' "$1" >&2
      exit 1
      ;;
  esac
  shift
done

[[ -f "$CORE_SRC" ]] || { printf 'error: clcleaner.sh not found next to install.sh\n' >&2; exit 1; }

# Ask user which TUI to install when no flag is supplied
if [[ -z "$CHOICE" ]]; then
  if [[ -t 0 ]]; then
    printf '\n==================================================\n'
    printf '  clCLEANER Installer — Choose Your TUI Frontend\n'
    printf '==================================================\n\n'
    printf '  1) Bash TUI   (default — zero dependencies, 100%% offline)\n'
    printf '  2) Python TUI (Textual — ultra-smooth scrolling & mouse; optional)\n\n'
    printf 'Select [1-2] (default 1): '
    reply=""
    IFS= read -r reply || reply="1"
    case "$reply" in
      2|p|P|python|Python|PYTHON) CHOICE="python" ;;
      ""|1|b|B|bash|Bash|BASH) CHOICE="bash" ;;
      *)
        printf 'Invalid choice "%s" — defaulting to Bash TUI.\n' "$reply"
        CHOICE="bash"
        ;;
    esac
  else
    CHOICE="bash"
  fi
fi

# Verify Bash syntax before installing
bash -n "$CORE_SRC"

mkdir -p -- "$INSTALL_DIR" "$DATA_DIR" "$THEMES_DIR"
install -m 0755 -- "$CORE_SRC" "$CORE_DEST"

if [[ -d "${SCRIPT_DIR}/themes" ]]; then
  for conf in "${SCRIPT_DIR}/themes"/*.conf; do
    [[ -f "$conf" && ! -L "$conf" ]] || continue
    install -m 0644 -- "$conf" "${THEMES_DIR}/"
  done
fi

PYTHON_MODE_OK=0
PYTHON_BIN=""

if [[ "$CHOICE" == "python" ]]; then
  if [[ ! -f "$PY_UI_SRC" ]]; then
    printf 'warning: clcleaner_ui.py not found; installing Bash TUI instead.\n' >&2
  elif command -v python3 >/dev/null 2>&1; then
    PYTHON_BIN="$(command -v python3)"
    python3 -m py_compile "$PY_UI_SRC"
    install -m 0755 -- "$PY_UI_SRC" "$PY_UI_DEST"

    if "$PYTHON_BIN" "$PY_UI_DEST" --check-textual >/dev/null 2>&1; then
      PYTHON_MODE_OK=1
      printf 'Detected installed Textual package.\n'
    else
      printf '\nTextual is not yet installed for %s.\n' "$PYTHON_BIN"
      install_textual="n"
      if [[ -t 0 ]]; then
        printf 'Create isolated venv at %s and install textual? [y/N]: ' "$VENV_DIR"
        IFS= read -r install_textual || install_textual="n"
      fi
      case "$install_textual" in
        y|Y|yes|YES)
          if "$PYTHON_BIN" -m venv "$VENV_DIR" && "${VENV_DIR}/bin/pip" install --upgrade pip && "${VENV_DIR}/bin/pip" install -r "$REQ_SRC"; then
            PYTHON_BIN="${VENV_DIR}/bin/python"
            PYTHON_MODE_OK=1
            printf 'Installed Textual safely inside %s\n' "$VENV_DIR"
          else
            printf 'warning: Textual install failed (offline?). Falling back to Bash TUI launcher.\n' >&2
          fi
          ;;
        *)
          printf 'Skipped pip install — Bash TUI will be default (clcleaner --tui python once installed).\n'
          ;;
      esac
    fi
  else
    printf 'warning: python3 not found; falling back to default Bash TUI.\n' >&2
  fi
fi

# Write lightweight safe launcher at ~/.local/bin/clcleaner
DEFAULT_TUI="bash"
if [[ "$PYTHON_MODE_OK" -eq 1 ]]; then
  DEFAULT_TUI="python"
fi

cat > "$BIN_PATH" <<EOF
#!/usr/bin/env bash
set -euo pipefail
CORE_SCRIPT="${CORE_DEST}"
PY_UI="${PY_UI_DEST}"
PY_BIN="${PYTHON_BIN}"
DEFAULT_TUI="${DEFAULT_TUI}"

MODE="\$DEFAULT_TUI"
PASS_ARGS=()
while (( \$# > 0 )); do
  case "\$1" in
    --tui)
      shift
      MODE="\${1:-bash}"
      ;;
    --tui=*)
      MODE="\${1#--tui=}"
      ;;
    --run|--list-themes|--export-theme|--edit-theme|--help|-h|--version|-v)
      exec bash "\$CORE_SCRIPT" "\${PASS_ARGS[@]+"\${PASS_ARGS[@]}"}" "\$@"
      ;;
    *)
      PASS_ARGS+=("\$1")
      ;;
  esac
  shift || true
done

if [[ "\$MODE" == "python" && -f "\$PY_UI" && -n "\$PY_BIN" && -x "\$PY_BIN" ]]; then
  if "\$PY_BIN" "\$PY_UI" --check-textual >/dev/null 2>&1; then
    CLCLEANER_SCRIPT="\$CORE_SCRIPT" exec "\$PY_BIN" "\$PY_UI" "\${PASS_ARGS[@]+"\${PASS_ARGS[@]}"}"
  fi
  printf 'note: Textual unavailable — falling back to Bash TUI.\n' >&2
fi

exec bash "\$CORE_SCRIPT" "\${PASS_ARGS[@]+"\${PASS_ARGS[@]}"}"
EOF

chmod 0755 -- "$BIN_PATH"

printf '\nInstalled clCLEANER to %s\n' "$BIN_PATH"
printf 'Default TUI : %s\n' "$DEFAULT_TUI"
printf 'Core engine : %s\n' "$CORE_DEST"
printf 'Themes dir  : %s\n' "$THEMES_DIR"
printf 'Switch anytime: clcleaner --tui bash  |  clcleaner --tui python\n'

case ":${PATH}:" in
  *":${INSTALL_DIR}:"*) ;;
  *)
    printf '\nNote: add %s to your PATH:\n  export PATH="%s:$PATH"\n' "$INSTALL_DIR" "$INSTALL_DIR"
    ;;
esac
