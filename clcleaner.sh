#!/usr/bin/env bash
# ==============================================================================
# clCLEANER — Ultra-Fast, Free, Offline, Safe Cross-Platform CLI & TUI Toolkit
# Platforms : Linux, Windows (Git Bash / MSYS2 / WSL / Cygwin), Termux (Android)
# License   : Apache-2.0 (100% Free & Open Source, Zero Telemetry, Offline-First)
# Speed     : Zero-fork buffered renderer + 2-row differential ANSI redraw
# Safety    : set -euo pipefail, zero eval, zero untrusted source, dry-run first
# ==============================================================================

set -euo pipefail
IFS=$'\n\t'

readonly CLCLEANER_VERSION="2.2.0"
readonly CLCLEANER_NAME="clCLEANER"
readonly CLCLEANER_BIN="clcleaner"

# ------------------------------------------------------------------------------
# Runtime Defaults (safe, offline, non-destructive)
# Sets safe starting values for flags, UI size, and mode before parse_args() runs.
# Kept global so every action, theme loader, and renderer shares one state.
# ------------------------------------------------------------------------------
DRY_RUN=1
NO_COLOR_FLAG=0
ASCII_MODE=0
ONLINE_CHECK=0
THEME_NAME="nord"
THEME_FILE=""
FORCE_PLATFORM=""
TUI_MODE="bash"
RUN_ACTION=""
RUN_ARGS=()
EDIT_THEME_FLAG=0
EDIT_THEME_INIT=""
FIX_ERROR_FLAG=0
FIX_ERROR_TEXT=""
PARSE_LOG_FLAG=0
PARSE_LOG_TARGET=""
PICKED_PATH=""
TMP_DIR=""
STTY_SAVED=""
IN_ALT_SCREEN=0
CURSOR_HIDDEN=0
NEED_REDRAW=1
TERM_ROWS=24
TERM_COLS=80
TUI_INNER=74
TUI_HLINE=""
TUI_STATUS_MSG=""
TUI_STATUS_KIND="info"
FILTER_QUERY=""

# Zero-fork string buffers (doubled once at startup, sliced in O(1))
SPACES_BUF=" "
while (( ${#SPACES_BUF} < 256 )); do
  SPACES_BUF="${SPACES_BUF}${SPACES_BUF}"
done

# Active theme color palette
T_BG="#2e3440"
T_SURFACE="#3b4252"
T_BORDER="#4c566a"
T_FG="#eceff4"
T_MUTED="#9aa5b8"
T_ACCENT="#88c0d0"
T_OK="#a3be8c"
T_WARN="#ebcb8b"
T_ERR="#bf616a"
T_BOX_STYLE="rounded"

# Box-drawing characters
BOX_TL="╭"
BOX_TR="╮"
BOX_BL="╰"
BOX_BR="╯"
BOX_H="─"
BOX_V="│"
BOX_ML="├"
BOX_MR="┤"

# ANSI escape sequences
ESC=$'\033'
BS=$'\010'
CTRL_E=$'\005'
DEL=$'\177'

# Restores the terminal safely and exits immediately on Ctrl+Alt+E.
emergency_exit() {
  cleanup
  printf 'clCLEANER: Emergency exit (Ctrl+Alt+E).\n' >&2
  exit 130
}
C_RESET=""
C_BOLD=""
C_FG=""
C_MUTED=""
C_BORDER=""
C_ACCENT=""
C_OK=""
C_WARN=""
C_ERR=""
C_BG=""
C_SEL_BG=""

# Shared global return slot (avoids subshell forks inside render loops)
RET_TEXT=""

# ------------------------------------------------------------------------------
# Cleanup & Terminal Restoration
# ------------------------------------------------------------------------------
# Runs automatically on exit or Ctrl+C via the trap below.
# Restores terminal settings, cursor, alt screen, and deletes our temp folder.
cleanup() {
  local exit_code=$?
  if [[ "$CURSOR_HIDDEN" -eq 1 ]]; then
    printf '\033[?25h' 2>/dev/null || true
    CURSOR_HIDDEN=0
  fi
  if [[ "$IN_ALT_SCREEN" -eq 1 ]]; then
    printf '\033[?2026l\033[?1049l' 2>/dev/null || true
    IN_ALT_SCREEN=0
  fi
  if [[ -n "$STTY_SAVED" ]]; then
    stty "$STTY_SAVED" 2>/dev/null || true
    STTY_SAVED=""
  fi
  if [[ -n "$TMP_DIR" && -d "$TMP_DIR" ]]; then
    rm -rf -- "$TMP_DIR" 2>/dev/null || true
  fi
  return "$exit_code"
}

# Saves terminal rows/cols once and computes box width (TUI_INNER).
# Called at startup and on window resize (handle_winch) so drawing stays fast.
refresh_term_size() {
  local r="${LINES:-0}"
  local c="${COLUMNS:-0}"
  if (( r < 12 )) && command -v tput >/dev/null 2>&1; then
    r="$(tput lines 2>/dev/null || printf '24')"
  fi
  if (( c < 40 )) && command -v tput >/dev/null 2>&1; then
    c="$(tput cols 2>/dev/null || printf '80')"
  fi
  if [[ ! "$r" =~ ^[0-9]+$ ]] || (( r < 12 )); then r=24; fi
  if [[ ! "$c" =~ ^[0-9]+$ ]] || (( c < 40 )); then c=80; fi
  TERM_ROWS="$r"
  TERM_COLS="$c"
  TUI_INNER=$(( TERM_COLS - 4 ))
  if (( TUI_INNER > 78 )); then TUI_INNER=78; fi
  if (( TUI_INNER < 50 )); then TUI_INNER=50; fi
  rebuild_hline
}

# Builds one reusable horizontal border line (TUI_HLINE) from BOX_H.
# Called by refresh_term_size() and apply_box_style() to avoid rebuilding per frame.
rebuild_hline() {
  local h="$BOX_H"
  while (( ${#h} < TUI_INNER )); do
    h="${h}${h}"
  done
  TUI_HLINE="${h:0:TUI_INNER}"
}

# Signal handler for terminal resize (SIGWINCH); asks run_tui() to repaint.
handle_winch() {
  refresh_term_size
  NEED_REDRAW=1
}

trap cleanup EXIT INT TERM HUP
trap handle_winch WINCH

# Creates one private temp folder (mode 700) on first need.
# Reused by fix-crlf and save_theme_file(); deleted automatically by cleanup().
ensure_tmp_dir() {
  if [[ -z "$TMP_DIR" || ! -d "$TMP_DIR" ]]; then
    TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/clcleaner.XXXXXX")"
    chmod 700 -- "$TMP_DIR"
  fi
}

# Returns the folder where saved user theme (.conf) files live.
# Shared with install.sh and clcleaner_ui.py so both TUIs use the same themes.
themes_config_dir() {
  printf '%s/clcleaner/themes' "${XDG_CONFIG_HOME:-${HOME}/.config}"
}

# ------------------------------------------------------------------------------
# Safe Utility Helpers
# Small reusable checks, colored message printers, and zero-fork helpers
# used across the actions, theme parser, and TUI screens.
# ------------------------------------------------------------------------------
# Checks if a command is installed and available on PATH.
has_cmd() {
  command -v "$1" >/dev/null 2>&1
}

# Prints a fatal error to stderr and stops the script with exit code 1.
die() {
  printf '%s: error: %s\n' "$CLCLEANER_NAME" "$*" >&2
  exit 1
}

# Prints a yellow warning message to stderr (uses active theme color C_WARN).
warn() {
  printf '%s[warn]%s %s\n' "$C_WARN" "$C_RESET" "$*" >&2
}

# Prints a blue/accent info line to stdout (uses active theme color C_ACCENT).
info() {
  printf '%s[info]%s %s\n' "$C_ACCENT" "$C_RESET" "$*"
}

# Prints a green success message to stdout (uses active theme color C_OK).
ok() {
  printf '%s[ok]%s %s\n' "$C_OK" "$C_RESET" "$*"
}

# Prints a red error line to stderr without exiting (caller decides next step).
err_msg() {
  printf '%s[err]%s %s\n' "$C_ERR" "$C_RESET" "$*" >&2
}

# Accepts only strict 6-digit hex colors (#RRGGBB). Used by theme parser & editor.
is_hex_color() {
  [[ "$1" =~ ^#[0-9a-fA-F]{6}$ ]]
}

# Accepts only safe lowercase filenames for custom themes (blocks ../ path tricks).
is_safe_theme_slug() {
  [[ "$1" =~ ^[a-z0-9][a-z0-9_-]{0,31}$ ]]
}

# Checks that a TCP port is a whole number from 1 to 65535 (used by port-inspector).
is_port() {
  local p="$1"
  [[ "$p" =~ ^[0-9]+$ ]] && (( p >= 1 && p <= 65535 ))
}

# Validates a target directory (defaults to current folder '.') before actions scan it.
safe_dir_arg() {
  local d="${1:-.}"
  if [[ ! -d "$d" ]]; then
    err_msg "Directory does not exist: $d"
    return 1
  fi
  printf '%s' "$d"
}

# Shortens text with '...' and stores the result in RET_TEXT (avoids slow subshells).
trunc_into_ret() {
  local text="$1" max_len="$2"
  if (( max_len <= 0 )); then
    RET_TEXT=""
    return 0
  fi
  if (( ${#text} > max_len )); then
    if (( max_len > 3 )); then
      RET_TEXT="${text:0:$((max_len - 3))}..."
    else
      RET_TEXT="${text:0:max_len}"
    fi
  else
    RET_TEXT="$text"
  fi
}

# Safety gate for system-changing actions (fix-git-defaults, clean-pkg-cache).
# Refuses to proceed in dry-run mode or without a real interactive terminal.
confirm_action() {
  local prompt="${1:-Proceed?}"
  if [[ "$DRY_RUN" -eq 1 ]]; then
    info "Dry-run enabled — no changes were written."
    return 1
  fi
  if [[ ! -t 0 ]]; then
    warn "Non-interactive input detected; refusing to modify system without TTY."
    return 1
  fi
  local reply=""
  printf '%s [y/N]: ' "$prompt"
  IFS= read -r reply || return 1
  case "$reply" in
    y|Y|yes|YES) return 0 ;;
    *)
      info "Cancelled."
      return 1
      ;;
  esac
}

# Converts a #RRGGBB hex color into a terminal ANSI escape code in RET_TEXT.
# Called by init_colors() and the Theme Editor swatch preview without subshells.
hex_to_ansi_into_ret() {
  local mode="$1"
  local hex="${2#\#}"
  RET_TEXT=""
  if [[ ${#hex} -ne 6 || ! "$hex" =~ ^[0-9a-fA-F]{6}$ ]]; then
    return 0
  fi
  local r=$((16#${hex:0:2}))
  local g=$((16#${hex:2:2}))
  local b=$((16#${hex:4:2}))
  printf -v RET_TEXT '%s[%s;2;%d;%d;%dm' "$ESC" "$mode" "$r" "$g" "$b"
}

# ------------------------------------------------------------------------------
# Platform Detection (Linux / Windows / Termux)
# Identifies whether we are on Linux, Windows (Git Bash/WSL/MSYS), or Termux.
# Respects --platform override. Used by net-diag, git defaults, pkg cache, and UI header.
detect_platform() {
  if [[ -n "$FORCE_PLATFORM" ]]; then
    case "$FORCE_PLATFORM" in
      linux|windows|termux)
        printf '%s' "$FORCE_PLATFORM"
        return 0
        ;;
      *)
        die "Invalid --platform value: $FORCE_PLATFORM (expected: linux, windows, termux)"
        ;;
    esac
  fi

  if [[ -n "${TERMUX_VERSION:-}" ]] || [[ "${PREFIX:-}" == *"/com.termux/"* ]]; then
    printf 'termux'
    return 0
  fi

  local uname_s
  uname_s="$(uname -s 2>/dev/null || printf 'Unknown')"
  case "$uname_s" in
    MINGW*|MSYS*|CYGWIN*)
      printf 'windows'
      return 0
      ;;
    Linux*)
      if [[ -r /proc/version ]] && grep -qiE 'microsoft|wsl' /proc/version; then
        printf 'windows'
      else
        printf 'linux'
      fi
      return 0
      ;;
    *)
      printf 'linux'
      return 0
      ;;
  esac
}

# Turns the short platform id from detect_platform() into a readable title for display.
detect_platform_label() {
  local plat="$1"
  local uname_s
  uname_s="$(uname -s 2>/dev/null || printf 'Unknown')"
  case "$plat" in
    termux)
      printf 'Termux (Android)'
      ;;
    windows)
      if [[ -r /proc/version ]] && grep -qiE 'microsoft|wsl' /proc/version; then
        printf 'Windows (WSL)'
      elif [[ "$uname_s" == MINGW* || "$uname_s" == MSYS* ]]; then
        printf 'Windows (Git Bash)'
      else
        printf 'Windows (POSIX)'
      fi
      ;;
    *)
      printf 'Linux (%s)' "$(uname -m 2>/dev/null || printf 'x86_64')"
      ;;
  esac
}

# ------------------------------------------------------------------------------
# Theme Engine & Safe key=value Parser (ZERO eval / ZERO source)
# ------------------------------------------------------------------------------
# Prints all 8 built-in theme names (used by --list-themes, Theme Editor, and TUI cycling).
list_themes() {
  cat <<'EOF'
nord
catppuccin-mocha
gruvbox-dark
tokyo-night
dracula
one-dark
solarized-light
monochrome-paper
EOF
}

# Loads one of the 8 built-in palettes into the global T_* color variables.
# Call init_colors() afterward so the terminal escape codes update too.
load_builtin_theme() {
  local name="$1"
  case "$name" in
    nord)
      T_BG="#2e3440"; T_SURFACE="#3b4252"; T_BORDER="#4c566a"
      T_FG="#eceff4"; T_MUTED="#9aa5b8"; T_ACCENT="#88c0d0"
      T_OK="#a3be8c"; T_WARN="#ebcb8b"; T_ERR="#bf616a"; T_BOX_STYLE="rounded"
      ;;
    catppuccin-mocha)
      T_BG="#1e1e2e"; T_SURFACE="#313244"; T_BORDER="#45475a"
      T_FG="#cdd6f4"; T_MUTED="#9399b2"; T_ACCENT="#89b4fa"
      T_OK="#a6e3a1"; T_WARN="#f9e2af"; T_ERR="#f38ba8"; T_BOX_STYLE="rounded"
      ;;
    gruvbox-dark)
      T_BG="#282828"; T_SURFACE="#3c3836"; T_BORDER="#504945"
      T_FG="#ebdbb2"; T_MUTED="#a89984"; T_ACCENT="#83a598"
      T_OK="#b8bb26"; T_WARN="#fabd2f"; T_ERR="#fb4934"; T_BOX_STYLE="square"
      ;;
    tokyo-night)
      T_BG="#1a1b26"; T_SURFACE="#24283b"; T_BORDER="#414868"
      T_FG="#c0caf5"; T_MUTED="#808ab2"; T_ACCENT="#7aa2f7"
      T_OK="#9ece6a"; T_WARN="#e0af68"; T_ERR="#f7768e"; T_BOX_STYLE="rounded"
      ;;
    dracula)
      T_BG="#282a36"; T_SURFACE="#343746"; T_BORDER="#4d5066"
      T_FG="#f8f8f2"; T_MUTED="#99a2c4"; T_ACCENT="#bd93f9"
      T_OK="#50fa7b"; T_WARN="#f1fa8c"; T_ERR="#ff5555"; T_BOX_STYLE="rounded"
      ;;
    one-dark)
      T_BG="#21252b"; T_SURFACE="#2c313c"; T_BORDER="#434957"
      T_FG="#dcdfe4"; T_MUTED="#8c94a3"; T_ACCENT="#61afef"
      T_OK="#98c379"; T_WARN="#e5c07b"; T_ERR="#e06c75"; T_BOX_STYLE="square"
      ;;
    solarized-light)
      T_BG="#fdf6e3"; T_SURFACE="#eee8d5"; T_BORDER="#cbc4b0"
      T_FG="#073642"; T_MUTED="#586e75"; T_ACCENT="#268bd2"
      T_OK="#6c8200"; T_WARN="#b58900"; T_ERR="#dc322f"; T_BOX_STYLE="square"
      ;;
    monochrome-paper)
      T_BG="#f6f6f4"; T_SURFACE="#e8e8e3"; T_BORDER="#c7c7bf"
      T_FG="#171717"; T_MUTED="#595954"; T_ACCENT="#111111"
      T_OK="#2f6f3e"; T_WARN="#8c5a00"; T_ERR="#a32222"; T_BOX_STYLE="ascii"
      ;;
    *)
      return 1
      ;;
  esac
  THEME_NAME="$name"
  return 0
}

# Reads a user .conf theme line-by-line safely (no code execution).
# Skips symlinks, caps at 128 lines, and validates every hex color and theme name.
load_theme_file() {
  local file="$1"
  if [[ ! -f "$file" || ! -r "$file" ]]; then
    warn "Theme file not readable: $file"
    return 1
  fi
  if [[ -L "$file" ]]; then
    warn "Refusing symlink theme file for safety: $file"
    return 1
  fi

  local line_count=0
  local line key val
  while IFS= read -r line || [[ -n "$line" ]]; do
    line_count=$((line_count + 1))
    if (( line_count > 128 )); then
      warn "Theme file exceeds 128 lines; stopping parse."
      break
    fi
    line="${line%$'\r'}"
    if [[ -z "$line" || "$line" == \#* ]]; then
      continue
    fi
    if [[ ! "$line" =~ ^([a-z_]+)=([#0-9a-zA-Z_-]+)$ ]]; then
      continue
    fi
    key="${BASH_REMATCH[1]}"
    val="${BASH_REMATCH[2]}"
    case "$key" in
      bg)        if is_hex_color "$val"; then T_BG="$val"; fi ;;
      surface)   if is_hex_color "$val"; then T_SURFACE="$val"; fi ;;
      border)    if is_hex_color "$val"; then T_BORDER="$val"; fi ;;
      fg)        if is_hex_color "$val"; then T_FG="$val"; fi ;;
      muted)     if is_hex_color "$val"; then T_MUTED="$val"; fi ;;
      accent)    if is_hex_color "$val"; then T_ACCENT="$val"; fi ;;
      ok)        if is_hex_color "$val"; then T_OK="$val"; fi ;;
      warn)      if is_hex_color "$val"; then T_WARN="$val"; fi ;;
      err)       if is_hex_color "$val"; then T_ERR="$val"; fi ;;
      box_style)
        case "$val" in
          rounded|square|double|ascii) T_BOX_STYLE="$val" ;;
        esac
        ;;
      name)
        if is_safe_theme_slug "$val"; then
          THEME_NAME="$val"
        fi
        ;;
    esac
  done < "$file"
  return 0
}

# Prints the active theme colors in safe key=value format (used for exporting and saving).
format_current_theme_conf() {
  cat <<EOF
# clCLEANER theme file (safe key=value format — parsed without eval/source)
name=${THEME_NAME}
bg=${T_BG}
surface=${T_SURFACE}
border=${T_BORDER}
fg=${T_FG}
muted=${T_MUTED}
accent=${T_ACCENT}
ok=${T_OK}
warn=${T_WARN}
err=${T_ERR}
box_style=${T_BOX_STYLE}
EOF
}

# Loads a built-in theme by name and prints its .conf text (backs --export-theme).
export_theme_conf() {
  local name="$1"
  load_builtin_theme "$name" || die "Unknown theme: $name"
  format_current_theme_conf
}

# Safely writes the current theme to ~/.config/clcleaner/themes/<slug>.conf.
# Validates the name, refuses symlinks, writes to temp file first, then moves it in place.
save_theme_file() {
  local slug="$1"
  if ! is_safe_theme_slug "$slug"; then
    return 1
  fi
  local dir
  dir="$(themes_config_dir)"
  mkdir -p -- "$dir"
  local dest="${dir}/${slug}.conf"
  if [[ -L "$dest" ]]; then
    return 1
  fi
  THEME_NAME="$slug"
  local tmp_out
  ensure_tmp_dir
  tmp_out="$(mktemp "${TMP_DIR}/theme.XXXXXX")"
  format_current_theme_conf > "$tmp_out"
  chmod 644 -- "$tmp_out"
  mv -- "$tmp_out" "$dest"
  printf '%s' "$dest"
}

# Chooses rounded, square, double, or plain ASCII box border characters
# (forced to ASCII if --ascii is set), then refreshes TUI_HLINE.
apply_box_style() {
  local style="$T_BOX_STYLE"
  if [[ "$ASCII_MODE" -eq 1 ]]; then
    style="ascii"
  fi
  case "$style" in
    rounded)
      BOX_TL="╭"; BOX_TR="╮"; BOX_BL="╰"; BOX_BR="╯"
      BOX_H="─";  BOX_V="│";  BOX_ML="├"; BOX_MR="┤"
      ;;
    double)
      BOX_TL="╔"; BOX_TR="╗"; BOX_BL="╚"; BOX_BR="╝"
      BOX_H="═";  BOX_V="║";  BOX_ML="╠"; BOX_MR="╣"
      ;;
    ascii)
      BOX_TL="+"; BOX_TR="+"; BOX_BL="+"; BOX_BR="+"
      BOX_H="-";  BOX_V="|";  BOX_ML="+"; BOX_MR="+"
      ;;
    *)
      BOX_TL="┌"; BOX_TR="┐"; BOX_BL="└"; BOX_BR="┘"
      BOX_H="─";  BOX_V="│";  BOX_ML="├"; BOX_MR="┤"
      ;;
  esac
  rebuild_hline
}

# Converts the active T_* hex colors into ANSI escape codes (C_* vars).
# Disables colors cleanly when --no-color, NO_COLOR, or non-terminal output is used.
init_colors() {
  apply_box_style
  if [[ "$NO_COLOR_FLAG" -eq 1 || -n "${NO_COLOR:-}" || ! -t 1 ]]; then
    C_RESET=""; C_BOLD=""; C_FG=""; C_MUTED=""; C_BORDER=""
    C_ACCENT=""; C_OK=""; C_WARN=""; C_ERR=""; C_BG=""; C_SEL_BG=""
    return 0
  fi

  C_RESET="${ESC}[0m"
  C_BOLD="${ESC}[1m"

  hex_to_ansi_into_ret 38 "$T_FG";      C_FG="$RET_TEXT"
  hex_to_ansi_into_ret 38 "$T_MUTED";   C_MUTED="$RET_TEXT"
  hex_to_ansi_into_ret 38 "$T_BORDER";  C_BORDER="$RET_TEXT"
  hex_to_ansi_into_ret 38 "$T_ACCENT";  C_ACCENT="$RET_TEXT"
  hex_to_ansi_into_ret 38 "$T_OK";      C_OK="$RET_TEXT"
  hex_to_ansi_into_ret 38 "$T_WARN";    C_WARN="$RET_TEXT"
  hex_to_ansi_into_ret 38 "$T_ERR";     C_ERR="$RET_TEXT"
  hex_to_ansi_into_ret 48 "$T_BG";      C_BG="$RET_TEXT"
  hex_to_ansi_into_ret 48 "$T_SURFACE"; C_SEL_BG="$RET_TEXT"
}

# ------------------------------------------------------------------------------
# Core Safe Offline Actions (20 Real Cross-Platform Tools)
# ------------------------------------------------------------------------------

# 1. Converts Windows (C:\...), WSL (/mnt/c/...), and Git Bash (/c/...) paths cleanly.
action_convert_path() {
  local input="${1:-}"
  if [[ -z "$input" ]]; then
    if [[ -t 0 ]]; then
      printf 'Enter path to convert (e.g. C:\\Users\\dev or /mnt/c/Users/dev): '
      IFS= read -r input || return 0
    else
      err_msg "Usage: ${CLCLEANER_BIN} --run convert-path <path>"
      return 1
    fi
  fi
  if [[ -z "$input" ]]; then
    err_msg "Empty path provided."
    return 1
  fi

  if [[ "$input" =~ ^([a-zA-Z]):[\\/](.*)$ ]]; then
    local drive="${BASH_REMATCH[1]}"
    local drive_low
    drive_low="$(printf '%s' "$drive" | tr '[:upper:]' '[:lower:]')"
    local rest="${BASH_REMATCH[2]//\\//}"
    printf 'Git Bash / MSYS2 : /%s/%s\n' "$drive_low" "$rest"
    printf 'WSL              : /mnt/%s/%s\n' "$drive_low" "$rest"
    printf 'Cygwin           : /cygdrive/%s/%s\n' "$drive_low" "$rest"
  elif [[ "$input" =~ ^/mnt/([a-zA-Z])/(.*)$ ]]; then
    local drive="${BASH_REMATCH[1]}"
    local drive_up drive_low
    drive_up="$(printf '%s' "$drive" | tr '[:lower:]' '[:upper:]')"
    drive_low="$(printf '%s' "$drive" | tr '[:upper:]' '[:lower:]')"
    local rest="${BASH_REMATCH[2]//\//\\}"
    printf 'Windows          : %s:\\%s\n' "$drive_up" "$rest"
    printf 'Git Bash / MSYS2 : /%s/%s\n' "$drive_low" "${BASH_REMATCH[2]}"
  elif [[ "$input" =~ ^/([a-zA-Z])/(.*)$ ]]; then
    local drive="${BASH_REMATCH[1]}"
    local drive_up drive_low
    drive_up="$(printf '%s' "$drive" | tr '[:lower:]' '[:upper:]')"
    drive_low="$(printf '%s' "$drive" | tr '[:upper:]' '[:lower:]')"
    local rest="${BASH_REMATCH[2]//\//\\}"
    printf 'Windows          : %s:\\%s\n' "$drive_up" "$rest"
    printf 'WSL              : /mnt/%s/%s\n' "$drive_low" "${BASH_REMATCH[2]}"
  else
    printf 'POSIX-normalized : %s\n' "${input//\\//}"
  fi
}

# 2. Scans PATH for duplicates, missing folders, unsafe world-writable dirs, and empty entries.
action_audit_path() {
  local raw_path="${PATH:-}"
  if [[ -z "$raw_path" ]]; then
    warn "PATH is empty."
    return 0
  fi

  local -a entries=()
  local -a unique=()
  local rest="$raw_path"
  local part=""

  while true; do
    if [[ "$rest" == *:* ]]; then
      part="${rest%%:*}"
      rest="${rest#*:}"
      entries+=("$part")
    else
      entries+=("$rest")
      break
    fi
  done

  local dup_count=0 empty_count=0 missing_count=0 unsafe_count=0
  local entry seen u

  for entry in "${entries[@]}"; do
    if [[ -z "$entry" || "$entry" == "." ]]; then
      empty_count=$((empty_count + 1))
      warn "Unsafe empty/relative PATH entry detected (current directory risk)."
      continue
    fi

    seen=0
    for u in "${unique[@]+"${unique[@]}"}"; do
      if [[ "$u" == "$entry" ]]; then
        seen=1
        break
      fi
    done
    if [[ "$seen" -eq 1 ]]; then
      dup_count=$((dup_count + 1))
      continue
    fi

    unique+=("$entry")
    if [[ ! -d "$entry" ]]; then
      missing_count=$((missing_count + 1))
      printf '  %s[missing]%s  %s\n' "$C_WARN" "$C_RESET" "$entry"
    elif [[ -n "$(find "$entry" -maxdepth 0 -perm -0002 ! -perm -1000 2>/dev/null || true)" ]]; then
      unsafe_count=$((unsafe_count + 1))
      printf '  %s[unsafe]%s   %s (world-writable)\n' "$C_ERR" "$C_RESET" "$entry"
    fi
  done

  printf '\nSummary: %d unique, %d duplicate, %d missing, %d empty/relative, %d unsafe\n' \
    "${#unique[@]}" "$dup_count" "$missing_count" "$empty_count" "$unsafe_count"

  if (( dup_count > 0 || empty_count > 0 || missing_count > 0 )); then
    local clean_joined=""
    for u in "${unique[@]+"${unique[@]}"}"; do
      if [[ -d "$u" ]]; then
        if [[ -z "$clean_joined" ]]; then
          clean_joined="$u"
        else
          clean_joined="${clean_joined}:${u}"
        fi
      fi
    done
    printf '\nSuggested clean PATH:\nexport PATH="%s"\n' "$clean_joined"
  else
    ok "PATH looks clean and deduplicated."
  fi
}

# Portable binary-file check (compares NUL-stripped byte count in the first 4 KB).
is_binary_file() {
  local f="$1" raw nonul
  raw="$(head -c 4096 -- "$f" 2>/dev/null | wc -c | tr -d '[:space:]')"
  nonul="$(head -c 4096 -- "$f" 2>/dev/null | tr -d '\000' | wc -c | tr -d '[:space:]')"
  [[ "$raw" =~ ^[0-9]+$ && "$nonul" =~ ^[0-9]+$ ]] && (( nonul < raw ))
}

# Portable no-overwrite move (works on GNU, BSD, Git Bash, and BusyBox builds without mv -n).
safe_mv_no_clobber() {
  local src="$1" dst="$2"
  if [[ -e "$dst" ]]; then
    return 1
  fi
  if mv -n -- "$src" "$dst" 2>/dev/null; then
    return 0
  fi
  if [[ ! -e "$dst" ]]; then
    mv -- "$src" "$dst"
    return $?
  fi
  return 1
}

# 3. Finds text files with Windows CRLF endings and strips \r on --apply while keeping file mode.
action_fix_crlf() {
  local target_dir="${1:-.}"
  target_dir="$(safe_dir_arg "$target_dir")" || return 1

  local found=0 fixed=0
  local file
  while IFS= read -r -d '' file; do
    if [[ ! -s "$file" ]]; then continue; fi
    if is_binary_file "$file"; then continue; fi
    if LC_ALL=C grep -q $'\r' -- "$file" 2>/dev/null; then
      found=$((found + 1))
      if [[ "$DRY_RUN" -eq 1 ]]; then
        printf '  [would convert CRLF->LF] %s\n' "$file"
      else
        ensure_tmp_dir
        local tmp_file
        tmp_file="$(mktemp "${TMP_DIR}/crlf.XXXXXX")"
        tr -d '\r' < "$file" > "$tmp_file"
        if has_cmd chmod && has_cmd stat; then
          local mode=""
          mode="$(stat -c '%a' -- "$file" 2>/dev/null || stat -f '%Lp' -- "$file" 2>/dev/null || true)"
          if [[ "$mode" =~ ^[0-7]{3,4}$ ]]; then
            chmod -- "$mode" "$tmp_file" 2>/dev/null || true
          fi
        fi
        mv -- "$tmp_file" "$file"
        fixed=$((fixed + 1))
        printf '  [converted] %s\n' "$file"
      fi
    fi
  done < <(find "$target_dir" \
    \( -name .git -o -name node_modules -o -name .venv -o -name dist -o -name build \) -prune \
    -o -type f -print0 2>/dev/null)

  if [[ "$found" -eq 0 ]]; then
    ok "No CRLF text files found in $target_dir."
  elif [[ "$DRY_RUN" -eq 1 ]]; then
    info "Found $found file(s) with CRLF endings. Re-run with --apply to convert."
  else
    ok "Converted $fixed file(s) from CRLF to LF."
  fi
}

# 4. Checks ~/.ssh folder (700), private keys/config (600), and public keys (644); skips symlinks.
action_fix_ssh_perms() {
  local ssh_dir="${HOME}/.ssh"
  if [[ ! -d "$ssh_dir" ]]; then
    info "No ~/.ssh directory found at $ssh_dir."
    return 0
  fi
  if [[ -L "$ssh_dir" ]]; then
    err_msg "Refusing to modify symlinked SSH directory: $ssh_dir"
    return 1
  fi

  local changes=0 mode=""
  mode="$(stat -c '%a' -- "$ssh_dir" 2>/dev/null || stat -f '%Lp' -- "$ssh_dir" 2>/dev/null || printf '???')"
  if [[ "$mode" != "700" ]]; then
    changes=$((changes + 1))
    printf '  %s: %s -> 700\n' "$ssh_dir" "$mode"
    if [[ "$DRY_RUN" -eq 0 ]]; then chmod 700 -- "$ssh_dir"; fi
  fi

  local f base target_mode
  while IFS= read -r -d '' f; do
    base="${f##*/}"
    case "$base" in
      *.pub|known_hosts|known_hosts.old) target_mode="644" ;;
      config|authorized_keys|id_*|*.pem|*.key) target_mode="600" ;;
      *) continue ;;
    esac
    mode="$(stat -c '%a' -- "$f" 2>/dev/null || stat -f '%Lp' -- "$f" 2>/dev/null || printf '???')"
    if [[ "$mode" != "$target_mode" ]]; then
      changes=$((changes + 1))
      printf '  %s: %s -> %s\n' "$f" "$mode" "$target_mode"
      if [[ "$DRY_RUN" -eq 0 ]]; then chmod "$target_mode" -- "$f"; fi
    fi
  done < <(find "$ssh_dir" -maxdepth 1 -type f -print0 2>/dev/null)

  local plat
  plat="$(detect_platform)"
  if [[ "$changes" -eq 0 ]]; then
    ok "SSH permissions are already properly hardened."
  elif [[ "$DRY_RUN" -eq 1 ]]; then
    info "$changes permission change(s) planned. Re-run with --apply to enforce."
    if [[ "$plat" == "windows" ]]; then
      info "Note: Windows NTFS may ignore POSIX chmod bits in Git Bash; use WSL or icacls if modes stay unchanged."
    fi
  else
    ok "Applied $changes SSH permission fix(es)."
    if [[ "$plat" == "windows" ]]; then
      info "Note: Windows NTFS may still report 644/755 in Git Bash after chmod."
    fi
  fi
}

# 5. Validates a port via is_port() and shows which process is listening (ss, lsof, or netstat).
action_port_inspector() {
  local port="${1:-}"
  if [[ -z "$port" && -t 0 ]]; then
    printf 'Enter TCP port (1-65535): '
    IFS= read -r port || return 0
  fi
  if ! is_port "$port"; then
    err_msg "Invalid port number: ${port:-<empty>} (must be 1..65535)"
    return 1
  fi

  local plat
  plat="$(detect_platform)"
  info "Inspecting TCP port $port..."
  if has_cmd ss; then
    ss -tlnp "sport = :${port}" 2>/dev/null || info "No listener reported by ss."
  elif has_cmd lsof; then
    lsof -nP -iTCP:"$port" -sTCP:LISTEN 2>/dev/null || info "No listener reported by lsof."
  elif has_cmd netstat; then
    netstat -ano 2>/dev/null | grep -E "[:.]${port}[[:space:]]" || info "No listener reported by netstat."
  else
    warn "Neither ss, lsof, nor netstat is installed on this system."
  fi
  if [[ "$plat" == "termux" ]]; then
    info "Note: Android 10+ restricts reading /proc/net/tcp without root."
  fi
}

# 6. Shows recommended cross-platform Git settings; applies them only after confirm_action().
action_fix_git_defaults() {
  if ! has_cmd git; then
    warn "git is not installed."
    return 1
  fi
  local plat autocrlf="input"
  plat="$(detect_platform)"
  if [[ "$plat" == "windows" ]]; then autocrlf="true"; fi

  printf 'Recommended cross-platform Git settings (%s):\n' "$plat"
  printf '  core.autocrlf      = %s (current: %s)\n' "$autocrlf" "$(git config --global --get core.autocrlf 2>/dev/null || printf '<unset>')"
  printf '  pull.ff            = only (current: %s)\n' "$(git config --global --get pull.ff 2>/dev/null || printf '<unset>')"
  printf '  fetch.prune        = true (current: %s)\n' "$(git config --global --get fetch.prune 2>/dev/null || printf '<unset>')"
  printf '  init.defaultBranch = main (current: %s)\n' "$(git config --global --get init.defaultBranch 2>/dev/null || printf '<unset>')"
  if [[ "$plat" == "windows" ]]; then
    printf '  core.longpaths     = true (current: %s)\n' "$(git config --global --get core.longpaths 2>/dev/null || printf '<unset>')"
  fi

  if confirm_action "Apply these global git settings?"; then
    git config --global core.autocrlf "$autocrlf"
    git config --global pull.ff only
    git config --global fetch.prune true
    git config --global init.defaultBranch main
    if [[ "$plat" == "windows" ]]; then
      git config --global core.longpaths true
    fi
    ok "Global Git defaults updated."
  fi
}

# 7. Detects the platform package manager; runs 'pkg clean' on Termux with confirm_action(),
#    or prints the manual command on Linux (never runs sudo silently).
action_clean_pkg_cache() {
  local plat
  plat="$(detect_platform)"
  if [[ "$plat" == "termux" ]] && has_cmd pkg; then
    info "Detected Termux pkg manager."
    if confirm_action "Run 'pkg clean' to remove cached .deb downloads?"; then
      pkg clean
      ok "Termux package cache cleaned."
    else
      info "Preview command: pkg clean"
    fi
  elif has_cmd apt-get; then
    info "Detected apt-get (Debian/Ubuntu)."
    if [[ -d /var/cache/apt/archives ]]; then
      du -sh -- /var/cache/apt/archives 2>/dev/null || true
    fi
    info "Run manually with privileges if desired: sudo apt-get clean && sudo apt-get autoremove"
  elif has_cmd dnf; then
    info "Detected dnf (Fedora/RHEL)."
    info "Run manually with privileges if desired: sudo dnf clean packages"
  elif has_cmd pacman; then
    info "Detected pacman (Arch)."
    info "Run manually with privileges if desired: sudo paccache -r (or sudo pacman -Sc)"
  elif has_cmd apk; then
    info "Detected apk (Alpine)."
    info "Run manually with privileges if desired: sudo apk cache clean"
  else
    info "No supported system package manager detected."
  fi
}

# 8. Prints the 12 biggest folders/files at depth 1 in the target directory.
action_disk_usage() {
  local target_dir="${1:-.}"
  target_dir="$(safe_dir_arg "$target_dir")" || return 1
  info "Top entries by size in $target_dir:"
  if has_cmd du && has_cmd sort; then
    if du -xhd1 -- "$target_dir" >/dev/null 2>&1 && printf '1K\n2K\n' | sort -hr >/dev/null 2>&1; then
      du -xhd1 -- "$target_dir" 2>/dev/null | sort -hr | head -n 12 || true
    else
      # Fallback for BusyBox / non-GNU du or sort without -h support (reports KB)
      info "Showing sizes in KB (du -h / sort -h unavailable on this system):"
      du -xkd1 -- "$target_dir" 2>/dev/null | sort -nr | head -n 12 || true
    fi
  else
    warn "Required utilities (du/sort) not available."
  fi
}

# 9. Lowercases top-level filenames and replaces spaces/symbols with '-', skipping collisions.
action_normalize_names() {
  local target_dir="${1:-.}"
  target_dir="$(safe_dir_arg "$target_dir")" || return 1

  local count=0 renamed=0 path dir base clean stem ext dest
  while IFS= read -r -d '' path; do
    if [[ "$path" == */* ]]; then
      dir="${path%/*}"
      base="${path##*/}"
    else
      dir="."
      base="$path"
    fi

    if [[ "$base" == ?*.* ]]; then
      ext=".${base##*.}"
      ext="$(printf '%s' "$ext" | tr '[:upper:]' '[:lower:]' | sed -E 's/[^.a-z0-9]//g')"
      stem="${base%.*}"
    else
      ext=""
      stem="$base"
    fi

    stem="$(printf '%s' "$stem" | tr '[:upper:]' '[:lower:]' | sed -E 's/[^a-z0-9._-]+/-/g; s/-+/-/g; s/^-+//; s/-+$//')"
    if [[ -z "$stem" ]]; then continue; fi
    clean="${stem}${ext}"
    if [[ "$clean" == "$base" ]]; then continue; fi
    dest="${dir}/${clean}"
    if [[ -e "$dest" ]]; then
      warn "Collision skipped: $base -> $clean (destination exists)"
      continue
    fi
    count=$((count + 1))
    if [[ "$DRY_RUN" -eq 1 ]]; then
      printf '  [would rename] %s -> %s\n' "$base" "$clean"
    else
      if safe_mv_no_clobber "$path" "$dest"; then
        renamed=$((renamed + 1))
        printf '  [renamed] %s -> %s\n' "$base" "$clean"
      else
        warn "Collision skipped: $base -> $clean (destination exists)"
      fi
    fi
  done < <(find "$target_dir" -maxdepth 1 -type f -print0 2>/dev/null)

  if [[ "$count" -eq 0 ]]; then
    ok "All top-level filenames in $target_dir are already clean."
  elif [[ "$DRY_RUN" -eq 1 ]]; then
    info "$count file(s) would be renamed. Re-run with --apply to rename."
  else
    ok "Renamed $renamed file(s)."
  fi
}

# 10. Checks common Termux essentials (storage link, UTF-8 locale, core tools).
action_termux_doctor() {
  local plat
  plat="$(detect_platform)"
  if [[ "$plat" != "termux" ]]; then
    info "Not running in Termux (detected: $(detect_platform_label "$plat")). Showing diagnostic checklist."
  fi
  if [[ -d "${HOME}/storage" ]]; then
    printf 'Storage symlink  : OK (~/storage exists)\n'
  else
    printf 'Storage symlink  : MISSING (run: termux-setup-storage)\n'
  fi
  printf 'Locale LANG      : %s\n' "${LANG:-<unset> (recommend en_US.UTF-8)}"
  printf 'fix-shebang tool : %s\n' "$(has_cmd termux-fix-shebang && printf 'installed' || printf 'missing (pkg install termux-tools)')"
  printf 'wake-lock tool   : %s\n' "$(has_cmd termux-wake-lock && printf 'installed' || printf 'missing (pkg install termux-api/tools)')"
  local tool
  for tool in git curl jq ssh bash; do
    printf '  %-14s : %s\n' "$tool" "$(has_cmd "$tool" && printf 'installed' || printf 'missing')"
  done
}

# 11. Finds scripts with hardcoded /bin or /usr/bin shebangs; runs termux-fix-shebang on --apply.
action_termux_fix_shebangs() {
  local target_dir="${1:-.}"
  target_dir="$(safe_dir_arg "$target_dir")" || return 1

  local found=0 file first_line
  while IFS= read -r -d '' file; do
    IFS= read -r first_line < "$file" || continue
    first_line="${first_line%$'\r'}"
    case "$first_line" in
      '#!/bin/bash'|'#!/bin/sh'|'#!/usr/bin/env bash'|'#!/usr/bin/env sh'|'#!/usr/bin/python'|'#!/usr/bin/python3'|'#!/usr/bin/env python3')
        found=$((found + 1))
        if [[ "$DRY_RUN" -eq 1 ]]; then
          printf '  [hardcoded shebang] %s (%s)\n' "$file" "$first_line"
        elif has_cmd termux-fix-shebang; then
          termux-fix-shebang "$file"
          printf '  [fixed] %s\n' "$file"
        fi
        ;;
    esac
  done < <(find "$target_dir" -maxdepth 3 -type f -print0 2>/dev/null)

  if [[ "$found" -eq 0 ]]; then
    ok "No hardcoded POSIX shebangs found."
  elif ! has_cmd termux-fix-shebang; then
    warn "Found $found script(s). On Termux, run: pkg install termux-tools"
  elif [[ "$DRY_RUN" -eq 1 ]]; then
    info "Found $found script(s). Re-run with --apply to invoke termux-fix-shebang."
  fi
}

# 12. Moves a file/folder to a timestamped trash folder with manifest.tsv (blocks system paths).
action_safe_trash() {
  local target="${1:-}"
  if [[ -z "$target" ]]; then
    err_msg "Usage: ${CLCLEANER_BIN} --run safe-trash <file_or_dir>"
    return 1
  fi
  if [[ ! -e "$target" && ! -L "$target" ]]; then
    err_msg "Path does not exist: $target"
    return 1
  fi
  local check_target="$target"
  # Strip repeated trailing slashes so paths like "/etc///" cannot bypass protection.
  while [[ "$check_target" != "/" && "$check_target" == */ ]]; do
    check_target="${check_target%/}"
  done
  case "$check_target" in
    /|/bin|/boot|/dev|/etc|/home|/lib|/lib64|/proc|/root|/run|/sbin|/sys|/tmp|/usr|/var|/sdcard|/storage|/data/data/com.termux/files/usr|/data/data/com.termux/files/home|"${HOME}"|.|..)
      err_msg "Refusing to trash protected path: $target"
      return 1
      ;;
  esac
  if [[ -n "${PREFIX:-}" && "$check_target" == "${PREFIX%/}" ]]; then
    err_msg "Refusing to trash Termux PREFIX root: $target"
    return 1
  fi

  local trash_root="${XDG_DATA_HOME:-${HOME}/.local/share}/clcleaner-trash"
  local stamp
  stamp="$(date +%Y%m%d_%H%M%S)_$$"
  local dest_dir="${trash_root}/${stamp}"

  if [[ "$DRY_RUN" -eq 1 ]]; then
    printf '  [would move] %s -> %s/\n' "$target" "$dest_dir"
    info "Dry-run enabled. Re-run with --apply to move safely to trash."
    return 0
  fi

  mkdir -p -- "$dest_dir"
  chmod 700 -- "$trash_root"
  local base_name="${check_target%/}"
  base_name="${base_name##*/}"
  local trash_dst="${dest_dir}/${base_name}"
  # Save origin metadata before moving so a crash mid-move never loses the recovery path.
  printf '%s\t%s\n' "$stamp" "$check_target" > "${dest_dir}/.clcleaner-origin"
  if ! safe_mv_no_clobber "$check_target" "$trash_dst"; then
    rm -rf -- "$dest_dir"
    err_msg "Failed to move target to trash (destination exists or permission denied): $check_target"
    return 1
  fi
  # Atomically append to manifest.tsv via temp file + mv so crashes never truncate history.
  local manifest="${trash_root}/manifest.tsv"
  local tmp_manifest="${trash_root}/.manifest.tmp.$$"
  if [[ -f "$manifest" ]]; then
    cat -- "$manifest" > "$tmp_manifest"
  else
    : > "$tmp_manifest"
  fi
  printf '%s\t%s\n' "$stamp" "$check_target" >> "$tmp_manifest"
  mv -f -- "$tmp_manifest" "$manifest"
  ok "Moved to reversible trash: ${dest_dir}/"
}

# 13a. Rejects archive paths that start with /, \, a Windows drive, or climb out with '..'.
# Called by action_safe_extract() before anything is unpacked.
validate_archive_entry() {
  local entry="$1"
  entry="${entry%$'\r'}"
  if [[ "$entry" == /* || "$entry" == \\* || "$entry" =~ ^[a-zA-Z]: ]]; then
    return 1
  fi
  if [[ "$entry" == ".." || "$entry" == ../* || "$entry" == */.. || "$entry" == */../* ]]; then
    return 1
  fi
  return 0
}

# 13b. Removes compound archive extensions (.tar.gz, .zip, etc.) to build the output folder name.
strip_archive_ext() {
  local name="$1"
  case "$name" in
    *.tar.gz)  printf '%s' "${name%.tar.gz}" ;;
    *.tar.xz)  printf '%s' "${name%.tar.xz}" ;;
    *.tar.bz2) printf '%s' "${name%.tar.bz2}" ;;
    *.tgz)     printf '%s' "${name%.tgz}" ;;
    *.tar)     printf '%s' "${name%.tar}" ;;
    *.zip)     printf '%s' "${name%.zip}" ;;
    *)         printf '%s' "${name%.*}" ;;
  esac
}

# 13. Inspects tar/zip archives first via validate_archive_entry() and blocks links before extracting.
action_safe_extract() {
  local archive="${1:-}"
  if [[ -z "$archive" || ! -f "$archive" ]]; then
    err_msg "Usage: ${CLCLEANER_BIN} --run safe-extract <archive.(tar.gz|tar.xz|zip)>"
    return 1
  fi
  # Guard against archive names starting with '-' so tar/unzip never parse them as flags.
  if [[ "$archive" == -* ]]; then
    archive="./${archive}"
  fi

  local entry unsafe=0 listing=""
  case "$archive" in
    *.tar.gz|*.tgz|*.tar.xz|*.tar.bz2|*.tar)
      has_cmd tar || die "tar is required"
      if ! listing="$(LC_ALL=C tar -tvf "$archive" 2>/dev/null)"; then
        err_msg "Could not list tar archive (corrupted or unsupported): $archive"
        return 1
      fi
      local meta_line
      while IFS= read -r meta_line; do
        case "$meta_line" in
          l*|h*)
            err_msg "Blocked archive link entry for safety: $meta_line"
            unsafe=1
            ;;
        esac
      done <<< "$listing"
      if ! listing="$(LC_ALL=C tar -tf "$archive" 2>/dev/null)"; then
        err_msg "Could not read tar entries: $archive"
        return 1
      fi
      while IFS= read -r entry; do
        if ! validate_archive_entry "$entry"; then
          err_msg "Blocked unsafe archive entry (path traversal): $entry"
          unsafe=1
        fi
      done <<< "$listing"
      ;;
    *.zip)
      has_cmd unzip || die "unzip is required"
      if ! listing="$(unzip -Z "$archive" 2>/dev/null)"; then
        err_msg "Could not inspect zip archive (corrupted or encrypted): $archive"
        return 1
      fi
      local zmeta
      while IFS= read -r zmeta; do
        if [[ "$zmeta" == l* ]]; then
          err_msg "Blocked zip symlink entry for safety: $zmeta"
          unsafe=1
        fi
      done <<< "$listing"
      if ! listing="$(unzip -Z1 "$archive" 2>/dev/null)"; then
        err_msg "Could not list zip entries: $archive"
        return 1
      fi
      while IFS= read -r entry; do
        if ! validate_archive_entry "$entry"; then
          err_msg "Blocked unsafe zip entry (zip-slip): $entry"
          unsafe=1
        fi
      done <<< "$listing"
      ;;
    *)
      err_msg "Unsupported archive format: $archive"
      return 1
      ;;
  esac

  if [[ "$unsafe" -eq 1 ]]; then
    err_msg "Extraction aborted — archive failed safety check."
    return 1
  fi

  local out_dir
  out_dir="$(strip_archive_ext "$archive")_extracted"
  if [[ "$DRY_RUN" -eq 1 ]]; then
    ok "Archive passed path-traversal and link safety checks."
    printf '  [would extract] %s -> %s/\n' "$archive" "$out_dir"
    return 0
  fi

  mkdir -p -- "$out_dir"
  case "$archive" in
    *.zip) unzip -n -d "$out_dir" -- "$archive" ;;
    *)     tar -xf "$archive" -C "$out_dir" --no-same-owner ;;
  esac
  ok "Extracted safely into $out_dir/"
}

# 14. Checks local DNS config (prefers $PREFIX/etc on Termux, then /etc, then Android getprop).
# Stays offline unless --online is passed, then tries getent, nslookup, dig, host, python3, ping.
action_net_diag() {
  local plat resolv_file="" hosts_file="" dns_prop=""
  plat="$(detect_platform)"
  if [[ "$ONLINE_CHECK" -eq 1 ]]; then
    info "Inspecting local resolver config..."
  else
    info "Inspecting local resolver config (offline mode)..."
  fi

  if [[ "$plat" == "termux" && -n "${PREFIX:-}" && -r "${PREFIX}/etc/resolv.conf" ]]; then
    resolv_file="${PREFIX}/etc/resolv.conf"
  elif [[ -r /etc/resolv.conf ]]; then
    resolv_file="/etc/resolv.conf"
  elif [[ -n "${PREFIX:-}" && -r "${PREFIX}/etc/resolv.conf" ]]; then
    resolv_file="${PREFIX}/etc/resolv.conf"
  fi

  if [[ -n "$resolv_file" ]]; then
    info "Resolver file: $resolv_file"
    grep -E '^[[:space:]]*nameserver[[:space:]]+' -- "$resolv_file" | head -n 4 || true
  elif [[ "$plat" == "termux" ]] && has_cmd getprop; then
    local found_prop=0 idx
    for idx in 1 2 3 4; do
      dns_prop="$(getprop "net.dns${idx}" 2>/dev/null || true)"
      if [[ -n "$dns_prop" ]]; then
        printf 'Android net.dns%s : %s\n' "$idx" "$dns_prop"
        found_prop=1
      fi
    done
    if [[ "$found_prop" -eq 0 ]]; then
      info "No /etc/resolv.conf or \${PREFIX}/etc/resolv.conf readable (Android manages DNS automatically)."
    fi
  else
    info "No resolv.conf readable on this system."
  fi

  if has_cmd ip; then
    ip route show default 2>/dev/null | head -n 2 || true
  fi

  if [[ "$plat" == "termux" && -n "${PREFIX:-}" && -r "${PREFIX}/etc/hosts" ]]; then
    hosts_file="${PREFIX}/etc/hosts"
  elif [[ -r /etc/hosts ]]; then
    hosts_file="/etc/hosts"
  elif [[ -n "${PREFIX:-}" && -r "${PREFIX}/etc/hosts" ]]; then
    hosts_file="${PREFIX}/etc/hosts"
  fi

  if [[ -n "$hosts_file" ]]; then
    local localhost_ok
    localhost_ok="$(grep -cE '^[[:space:]]*127\.0\.0\.1[[:space:]]+localhost' -- "$hosts_file" || true)"
    if [[ "${localhost_ok:-0}" -gt 0 ]]; then
      printf 'Hosts loopback   : OK (127.0.0.1 localhost)\n'
    else
      printf 'Hosts loopback   : not found\n'
    fi
  fi

  if [[ "$ONLINE_CHECK" -eq 1 ]]; then
    info "Running opt-in DNS lookup (--online)..."
    local dns_target="example.com"
    local dns_tool="" dns_ok=0 dns_out=""
    if has_cmd getent; then
      dns_tool="getent"
      if dns_out="$(getent hosts "$dns_target" 2>/dev/null)" && [[ -n "$dns_out" ]]; then
        dns_ok=1
      fi
    fi
    if [[ "$dns_ok" -eq 0 ]] && has_cmd nslookup; then
      dns_tool="nslookup"
      if dns_out="$(nslookup "$dns_target" 2>/dev/null)" \
        && [[ "$dns_out" == *"Name:"* && "$dns_out" != *"can't find"* && "$dns_out" != *"NXDOMAIN"* && "$dns_out" != *"SERVFAIL"* && "$dns_out" != *"REFUSED"* ]]; then
        dns_ok=1
      fi
    fi
    if [[ "$dns_ok" -eq 0 ]] && has_cmd dig; then
      dns_tool="dig"
      if dns_out="$(dig +short +time=2 +tries=1 "$dns_target" 2>/dev/null)" && [[ -n "$dns_out" ]]; then
        dns_ok=1
      fi
    fi
    if [[ "$dns_ok" -eq 0 ]] && has_cmd host; then
      dns_tool="host"
      if dns_out="$(host -W 2 "$dns_target" 2>/dev/null)" && [[ "$dns_out" == *"has address"* || "$dns_out" == *"has IPv6 address"* ]]; then
        dns_ok=1
      fi
    fi
    if [[ "$dns_ok" -eq 0 ]] && has_cmd python3; then
      dns_tool="python3"
      if dns_out="$(python3 -c 'import socket,sys; socket.setdefaulttimeout(3); print(socket.getaddrinfo(sys.argv[1],None)[0][4][0])' "$dns_target" 2>/dev/null)" && [[ -n "$dns_out" ]]; then
        dns_ok=1
      fi
    fi
    if [[ "$dns_ok" -eq 0 ]] && has_cmd ping; then
      dns_tool="ping"
      if [[ "$plat" == "windows" ]]; then
        if ping -n 1 -w 2000 "$dns_target" >/dev/null 2>&1; then
          dns_ok=1
          dns_out="reachable via ICMP"
        fi
      else
        if ping -c 1 -W 2 "$dns_target" >/dev/null 2>&1; then
          dns_ok=1
          dns_out="reachable via ICMP"
        fi
      fi
    fi

    if [[ "$dns_ok" -eq 1 ]]; then
      ok "DNS lookup succeeded for ${dns_target} (via ${dns_tool})"
    elif [[ -z "$dns_tool" ]]; then
      warn "No DNS lookup tool found (tried: getent, nslookup, dig, host, python3, ping)."
      if [[ "$plat" == "termux" ]]; then
        info "Install dnsutils on Termux: pkg install dnsutils"
      fi
    else
      warn "DNS lookup failed for ${dns_target} (last tool tried: ${dns_tool})"
      if [[ "$plat" == "termux" ]]; then
        info "Tip: check Android network permissions or install dnsutils (pkg install dnsutils)."
      fi
    fi
  else
    info "Zero outbound traffic sent. Pass --online to test external DNS."
  fi
}

# 15. Shows current branch, modified file count, stashes, and CRLF-tracked files in a Git repo.
action_git_health() {
  if ! has_cmd git || ! git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    info "Not inside a Git working tree."
    return 0
  fi
  local branch dirty stashes crlf_hits
  branch="$(git symbolic-ref --short HEAD 2>/dev/null || printf 'DETACHED HEAD')"
  dirty="$(git status --porcelain 2>/dev/null | wc -l | tr -d ' ')"
  stashes="$(git stash list 2>/dev/null | wc -l | tr -d ' ')"
  crlf_hits="$(git ls-files --eol 2>/dev/null | grep -c 'w/crlf' || true)"
  printf 'Branch        : %s\n' "$branch"
  printf 'Changed files : %s\n' "$dirty"
  printf 'Stashes       : %s\n' "$stashes"
  printf 'CRLF tracked  : %s\n' "$crlf_hits"
}

# 16. Scans ~/.bashrc, ~/.zshrc, and ~/.profile for risky non-commented patterns.
action_shell_rc_audit() {
  local rc_file found=0
  for rc_file in "${HOME}/.bashrc" "${HOME}/.zshrc" "${HOME}/.profile"; do
    [[ -f "$rc_file" ]] || continue
    found=1
    printf 'Scanning %s:\n' "$rc_file"
    local risky
    risky="$(grep -nE '(curl|wget)[^|]*\|[[:space:]]*(sh|bash|zsh)|chmod[[:space:]]+777|eval[[:space:]]+"\$\(' -- "$rc_file" | grep -vE '^[0-9]+:[[:space:]]*#' || true)"
    if [[ -n "$risky" ]]; then
      warn "Found potentially risky lines:"
      printf '%s\n' "$risky"
    else
      ok "No curl|sh, chmod 777, or unsafe eval patterns found."
    fi
  done
  if [[ "$found" -eq 0 ]]; then
    info "No standard shell rc files found."
  fi
}

# 17. Lists the 15 largest regular files (skips .git, node_modules, and .venv).
action_find_large_files() {
  local target_dir="${1:-.}"
  target_dir="$(safe_dir_arg "$target_dir")" || return 1
  info "Top 15 largest files in $target_dir (excluding .git & node_modules):"
  local out=""
  if find "$target_dir" -maxdepth 0 -printf '' >/dev/null 2>&1; then
    # GNU find (Linux, Termux, Git Bash): tab-safe even for spaces or numeric filenames
    out="$(find "$target_dir" \
      \( -name .git -o -name node_modules -o -name .venv \) -prune \
      -o -type f -printf '%s\t%p\n' 2>/dev/null \
      | sort -t $'\t' -k1,1 -nr | head -n 15 \
      | awk -F'\t' '{printf "%10d B  %s\n", $1, substr($0, index($0,"\t")+1)}' || true)"
  else
    # POSIX fallback: strip the first 8 ls fields accurately instead of matching $9 text
    out="$(find "$target_dir" \
      \( -name .git -o -name node_modules -o -name .venv \) -prune \
      -o -type f -exec ls -ln -- {} + 2>/dev/null \
      | sort -k5 -nr | head -n 15 \
      | awk '{size=$5; sub(/^([^[:space:]]+[[:space:]]+){8}/, ""); printf "%10d B  %s\n", size, $0}' || true)"
  fi
  if [[ -n "$out" ]]; then
    printf '%s\n' "$out"
  else
    ok "No files found in $target_dir."
  fi
}

# 18. Finds dangling symlinks whose target no longer exists; removes them only with --apply.
action_find_broken_links() {
  local target_dir="${1:-.}"
  target_dir="$(safe_dir_arg "$target_dir")" || return 1
  local found=0 removed=0 link
  while IFS= read -r -d '' link; do
    if [[ ! -e "$link" ]]; then
      found=$((found + 1))
      if [[ "$DRY_RUN" -eq 1 ]]; then
        printf '  [broken link] %s\n' "$link"
      else
        rm -f -- "$link"
        removed=$((removed + 1))
        printf '  [removed] %s\n' "$link"
      fi
    fi
  done < <(find "$target_dir" \( -name .git -o -name node_modules \) -prune -o -type l -print0 2>/dev/null)

  if [[ "$found" -eq 0 ]]; then
    ok "No broken symlinks found in $target_dir."
  elif [[ "$DRY_RUN" -eq 1 ]]; then
    info "Found $found broken symlink(s). Re-run with --apply to remove."
  else
    ok "Removed $removed broken symlink(s)."
  fi
}

# 19. Finds empty subfolders bottom-up (skips .git, node_modules, and root); removes on --apply.
action_clean_empty_dirs() {
  local target_dir="${1:-.}"
  target_dir="$(safe_dir_arg "$target_dir")" || return 1
  local found=0 removed=0 dir
  while IFS= read -r -d '' dir; do
    if [[ "$dir" == "$target_dir" || "$dir" == */.git || "$dir" == */.git/* ]]; then
      continue
    fi
    found=$((found + 1))
    if [[ "$DRY_RUN" -eq 1 ]]; then
      printf '  [empty dir] %s\n' "$dir"
    else
      rmdir -- "$dir" 2>/dev/null && {
        removed=$((removed + 1))
        printf '  [removed] %s\n' "$dir"
      } || true
    fi
  done < <(find "$target_dir" -depth \( -name .git -o -name node_modules \) -prune -o -mindepth 1 -type d -empty -print0 2>/dev/null)

  if [[ "$found" -eq 0 ]]; then
    ok "No empty subdirectories found in $target_dir."
  elif [[ "$DRY_RUN" -eq 1 ]]; then
    info "Found $found empty directory/directories. Re-run with --apply to remove."
  else
    ok "Removed $removed empty directory/directories."
  fi
}

# 20. Prints an offline environment summary and auto-hides secret env variable values.
action_export_env_report() {
  local plat
  plat="$(detect_platform)"
  printf 'clCLEANER Environment Report (v%s, Offline)\n' "$CLCLEANER_VERSION"
  printf '================================================\n'
  printf 'Platform : %s\n' "$(detect_platform_label "$plat")"
  printf 'Kernel   : %s\n' "$(uname -sr 2>/dev/null || printf 'unknown')"
  printf 'Bash     : %s\n' "${BASH_VERSION:-unknown}"
  printf 'Locale   : %s\n' "${LANG:-<unset>}"
  printf 'Terminal : %s (%dx%d)\n' "${TERM:-unknown}" "$TERM_COLS" "$TERM_ROWS"
  printf 'Theme    : %s (%s)\n' "$THEME_NAME" "$T_BOX_STYLE"
  printf '\nAvailable Tools:\n'
  local tool
  for tool in git ssh tar unzip du find ss lsof netstat python3 node; do
    printf '  %-10s : %s\n' "$tool" "$(has_cmd "$tool" && printf 'yes' || printf 'no')"
  done
  printf '\nSensitive Environment Variables:\n'
  printf '  (All KEY/TOKEN/SECRET/PASS/CREDENTIAL values are redacted automatically)\n'
  local env_line key
  while IFS= read -r env_line; do
    key="${env_line%%=*}"
    if [[ "$key" =~ (KEY|TOKEN|SECRET|PASS|CREDENTIAL|AUTH|COOKIE) ]]; then
      printf '  %s=<REDACTED>\n' "$key"
    fi
  done < <(env | sort)
}

# 21. Dedicated offline Error Fixer: diagnoses pasted CLI errors (16 common patterns
# across Linux, Windows, and Termux) and links directly to safe built-in actions.
# Never executes text from the error message; empty input runs a quick health scan.
action_error_fixer() {
  local raw_err="$*"
  local plat
  plat="$(detect_platform)"

  if [[ -z "$raw_err" && -t 0 ]]; then
    printf 'Paste an error message (or press Enter for quick system scan): '
    IFS= read -r raw_err || raw_err=""
  fi

  # Empty input runs a fast read-only scan of the most common CLI issues.
  if [[ -z "$raw_err" ]]; then
    info "Running quick offline error scan (${plat})..."
    printf '\n--- 1. PATH Audit ---\n'
    action_audit_path || true
    printf '\n--- 2. SSH Permissions Check ---\n'
    action_fix_ssh_perms || true
    printf '\n--- 3. Local Resolver Check ---\n'
    action_net_diag || true
    if [[ "$plat" == "termux" ]]; then
      printf '\n--- 4. Termux Environment Check ---\n'
      action_termux_doctor || true
    fi
    return 0
  fi

  # Lowercase safely for case-insensitive pattern matching (Bash 4+ or tr fallback).
  local err_low=""
  if (( BASH_VERSINFO[0] >= 4 )); then
    err_low="${raw_err,,}"
  else
    err_low="$(printf '%s' "$raw_err" | tr '[:upper:]' '[:lower:]')"
  fi

  local title="" cause="" fix_cmd="" rec_action=""
  local -a rec_args=()

  if [[ "$err_low" == *"bad interpreter"* || "$err_low" == *"\\r: command not found"* || "$err_low" == *"\$'\\r'"* || "$err_low" == *$'\r'* || "$err_low" == *"^m"* ]]; then
    title="CRLF line endings in script"
    cause="Script was saved with Windows line endings (CRLF) instead of Unix (LF)."
    fix_cmd="clcleaner --apply --run fix-crlf ."
    rec_action="fix-crlf"
  elif [[ "$err_low" == *"unprotected private key"* || ( "$err_low" == *"permissions"* && "$err_low" == *"too open"* ) ]]; then
    title="Insecure SSH key permissions"
    cause="SSH refuses private keys readable by other users."
    fix_cmd="clcleaner --apply --run fix-ssh-perms"
    rec_action="fix-ssh-perms"
  elif [[ "$err_low" == *"eaddrinuse"* || "$err_low" == *"address already in use"* || "$err_low" == *"only one usage of each socket address"* ]]; then
    title="TCP port is already in use"
    cause="Another running program is holding the port this command needs."
    local found_port=""
    if [[ "$err_low" =~ (port[[:space:]]+|:)([0-9]{1,5}) ]]; then
      found_port="${BASH_REMATCH[2]:-}"
    fi
    if [[ -n "$found_port" ]] && is_port "$found_port"; then
      rec_args=("$found_port")
      fix_cmd="clcleaner --run port-inspector ${found_port}"
    else
      fix_cmd="clcleaner --run port-inspector <port>"
    fi
    rec_action="port-inspector"
  elif [[ "$err_low" == *"externally-managed-environment"* || "$err_low" == *"pep 668"* ]]; then
    title="Python system environment is protected (PEP 668)"
    cause="Modern Linux/Termux prevents pip from modifying system Python packages directly."
    fix_cmd="python3 -m venv .venv && .venv/bin/pip install <package>"
  elif [[ "$err_low" == *"modulenotfounderror"* || "$err_low" == *"no module named"* ]]; then
    title="Missing Python package"
    cause="The required Python library is not installed in the active Python or venv."
    fix_cmd="python3 -m venv .venv && .venv/bin/pip install <package>"
  elif [[ "$err_low" == *"no space left on device"* || "$err_low" == *"enospc"* ]]; then
    title="Disk or storage is full"
    cause="No free space remains on the current filesystem."
    fix_cmd="clcleaner --run disk-usage .  &&  clcleaner --run find-large-files ."
    rec_action="disk-usage"
  elif [[ "$err_low" == *"temporary failure in name resolution"* || "$err_low" == *"could not resolve host"* || "$err_low" == *"getaddrinfo failed"* || "$err_low" == *"dns"* ]]; then
    title="DNS or network resolution failure"
    cause="System could not translate a domain name into an IP address."
    fix_cmd="clcleaner --online --run net-diag"
    rec_action="net-diag"
  elif [[ "$err_low" == *"dubious ownership"* || "$err_low" == *"detected dubious ownership"* ]]; then
    title="Git safe.directory ownership warning"
    cause="The repository folder belongs to a different user (common on WSL/Windows/Termux)."
    fix_cmd="git config --global --add safe.directory \"$(pwd)\""
  elif [[ "$err_low" == *"not a git repository"* ]]; then
    title="Not inside a Git repository"
    cause="You ran a git command outside a folder initialized with .git."
    fix_cmd="cd <repo-folder>  (or run: git init)"
  elif [[ "$err_low" == *"filename too long"* ]]; then
    title="Windows Git long path limit"
    cause="Path exceeds Windows default 260-character limit."
    fix_cmd="clcleaner --apply --run fix-git-defaults   (enables core.longpaths=true)"
    rec_action="fix-git-defaults"
  elif [[ "$err_low" == *"dpkg was interrupted"* || "$err_low" == *"could not get lock"* || "$err_low" == *"unable to locate package"* ]]; then
    title="Package manager lock or outdated index"
    cause="A previous install stopped midway or the package list is stale."
    if [[ "$plat" == "termux" ]]; then
      fix_cmd="pkg update && pkg upgrade"
      rec_action="clean-pkg-cache"
    else
      fix_cmd="sudo dpkg --configure -a  &&  sudo apt-get update"
    fi
  elif [[ "$err_low" == *"termux"* && ( "$err_low" == *"maintenance"* || "$err_low" == *"repository"* ) ]]; then
    title="Termux mirror/repository issue"
    cause="The selected Termux package mirror is unreachable or under maintenance."
    fix_cmd="termux-change-repo && pkg update"
  elif [[ "$err_low" == *"cannot execute binary file"* || "$err_low" == *"exec format error"* ]]; then
    title="Wrong CPU architecture or binary format"
    cause="Program was built for a different OS or CPU (e.g., x86_64 binary on ARM/Termux or .exe on Linux)."
    fix_cmd="file <program>  (download the build matching $(uname -m 2>/dev/null || printf 'your CPU'))"
  elif [[ "$err_low" == *"syntax error: \"(\" unexpected"* || "$err_low" == *"bad substitution"* ]]; then
    title="Bash script executed with sh/dash"
    cause="Script uses Bash features but was launched with plain 'sh'."
    fix_cmd="bash <script.sh>   (instead of: sh <script.sh>)"
  elif [[ "$err_low" == *"ssl certificate problem"* || "$err_low" == *"unable to get local issuer certificate"* ]]; then
    title="TLS / CA certificate verification failed"
    cause="System CA certificate bundle is missing or outdated (avoid disabling SSL checks)."
    if [[ "$plat" == "termux" ]]; then
      fix_cmd="pkg update && pkg install ca-certificates"
    else
      fix_cmd="Update system CA certificates (e.g., sudo apt-get install --reinstall ca-certificates)"
    fi
  elif [[ "$err_low" == *"permission denied"* || "$err_low" == *"eacces"* ]]; then
    title="Permission denied"
    cause="Missing execute bit on a script, wrong file owner, or restricted folder (avoid chmod 777)."
    if [[ "$err_low" == *"npm"* ]]; then
      fix_cmd="Use a user-owned prefix: npm config set prefix ~/.local  (no sudo needed)"
    else
      fix_cmd="chmod +x <script.sh>   (for SSH keys, run: clcleaner --apply --run fix-ssh-perms)"
      rec_action="fix-ssh-perms"
    fi
  elif [[ "$err_low" == *"command not found"* || "$err_low" == *"is not recognized as an internal or external command"* ]]; then
    title="Command not found on PATH"
    cause="The tool is either not installed or its folder is missing from PATH."
    if [[ "$plat" == "termux" ]]; then
      fix_cmd="pkg install <package>   (also run: clcleaner --run audit-path)"
    elif [[ "$plat" == "windows" ]]; then
      fix_cmd="winget install <package>   (then restart Git Bash; check PATH with audit-path)"
    else
      fix_cmd="Install the package via apt/dnf/pacman/apk and run: clcleaner --run audit-path"
    fi
    rec_action="audit-path"
  elif [[ "$err_low" == *"no such file or directory"* ]]; then
    title="Missing file, directory, or bad shebang"
    cause="Wrong working directory, broken symlink, or hardcoded /bin/bash shebang on Termux."
    if [[ "$plat" == "termux" ]]; then
      fix_cmd="clcleaner --dry-run --run termux-fix-shebangs .   (also check find-broken-links)"
      rec_action="termux-fix-shebangs"
    else
      fix_cmd="Check pwd & path spelling, or run: clcleaner --run find-broken-links ."
      rec_action="find-broken-links"
    fi
  fi

  if [[ -z "$title" ]]; then
    warn "No exact built-in rule matched that error message."
    info "Try running: clcleaner --run error-fixer   (with empty input) for a quick system scan."
    info "Helpful checks: audit-path, fix-crlf, fix-ssh-perms, net-diag, termux-doctor."
    return 0
  fi

  printf 'Diagnosis    : %s\n' "$title"
  printf 'Cause        : %s\n' "$cause"
  printf 'Safe fix     : %s\n' "$fix_cmd"

  if [[ -n "$rec_action" ]]; then
    printf 'Built-in tool: %s\n' "$rec_action"
    if [[ "$rec_action" == "audit-path" || "$rec_action" == "port-inspector" || "$rec_action" == "disk-usage" || "$rec_action" == "net-diag" ]]; then
      if [[ "$rec_action" == "port-inspector" && ${#rec_args[@]} -eq 0 ]]; then
        info "Run with your port number: clcleaner --run port-inspector <port>"
      else
        printf '\n--- Running %s (safe read-only check) ---\n' "$rec_action"
        run_action_by_id "$rec_action" "${rec_args[@]+"${rec_args[@]}"}" || true
      fi
    elif [[ "$DRY_RUN" -eq 0 && -t 0 ]]; then
      if confirm_action "Run built-in fixer '${rec_action}' now?"; then
        run_action_by_id "$rec_action" "${rec_args[@]+"${rec_args[@]}"}" || true
      fi
    elif [[ -t 0 ]]; then
      printf '\nRun preview check "%s" now? [Y/n]: ' "$rec_action"
      local run_now=""
      IFS= read -r run_now || run_now="n"
      case "$run_now" in
        n|N|no|NO) info "Skipped preview." ;;
        *) run_action_by_id "$rec_action" "${rec_args[@]+"${rec_args[@]}"}" || true ;;
      esac
    else
      info "Tip: run 'clcleaner --dry-run --run ${rec_action}' to preview (add --apply to fix)."
    fi
  fi
}

# ------------------------------------------------------------------------------
# Action 22: Offline Log Parser (Python, Bash & Git) + Redaction
# Scans a log file or raw pasted logs, flags what actually matters,
# groups duplicate issues with line numbers, and suggests safe fixes.
# Zero eval, zero source, zero outbound traffic, refuses device/binary files.
# ------------------------------------------------------------------------------
# Masks common secret patterns (tokens, passwords, bearer headers) in printed log excerpts.
redact_log_line() {
  local line="$1"
  line="${line//$'\r'/}"
  # Strip ESC/control chars so raw logs can never hijack terminal formatting.
  line="${line//$'\033'/}"
  if (( ${#line} > 140 )); then
    line="${line:0:137}..."
  fi
  if has_cmd sed; then
    printf '%s' "$line" | sed -E \
      -e 's/([Bb][Ee][Aa][Rr][Ee][Rr][[:space:]]+)[^[:space:]"'"'"']+/\1<REDACTED>/g' \
      -e 's/(([A-Za-z0-9_]*)(TOKEN|SECRET|PASSWORD|PASSWD|API_?KEY|ACCESS_?KEY|AUTH_?KEY|PRIVATE_?KEY)[[:space:]]*[:=][[:space:]]*)("[^"]*"|'"'"'[^'"'"']*'"'"'|[^[:space:],;]+)/\1<REDACTED>/Ig' 2>/dev/null \
      || printf '%s' "$line"
  else
    printf '%s' "$line"
  fi
}

# Parses log text from a file, piped stdin, raw argument(s), or interactive prompt.
action_log_parser() {
  local input_arg="${1:-}"
  local source_label="raw input"
  local raw_logs=""
  local max_bytes=5242880 # 5 MB safety cap so huge logs never freeze the terminal.
  local max_lines=2000

  if (( $# == 1 )) && [[ -n "$input_arg" && "$input_arg" != *$'\n'* && ${#input_arg} -lt 1024 && -e "$input_arg" ]]; then
    if [[ -d "$input_arg" ]]; then
      err_msg "Expected a log file, not a directory: $input_arg"
      return 1
    fi
    if [[ ! -f "$input_arg" || ! -r "$input_arg" ]]; then
      err_msg "Refusing unreadable or special file: $input_arg"
      return 1
    fi
    local fpath="$input_arg"
    if [[ "$fpath" == -* ]]; then fpath="./${fpath}"; fi
    local fsize=0
    fsize="$(wc -c < "$fpath" 2>/dev/null | tr -d '[:space:]' || printf '0')"
    if [[ ! "$fsize" =~ ^[0-9]+$ ]]; then fsize=0; fi
    # Quick portable binary check (detects NUL bytes without passing NUL in Bash argv).
    local sample_raw sample_nonul
    sample_raw="$(head -c 512 -- "$fpath" 2>/dev/null | wc -c | tr -d '[:space:]')"
    sample_nonul="$(head -c 512 -- "$fpath" 2>/dev/null | tr -d '\000' | wc -c | tr -d '[:space:]')"
    if [[ "$sample_raw" =~ ^[0-9]+$ && "$sample_nonul" =~ ^[0-9]+$ ]] && (( sample_nonul < sample_raw )); then
      err_msg "File appears to be binary (not a plain-text log): $input_arg"
      return 1
    fi
    source_label="$input_arg"
    if (( fsize > max_bytes )); then
      warn "Log file is large (${fsize} bytes) — scanning last ${max_lines} lines safely."
      raw_logs="$(tail -n "$max_lines" -- "$fpath" 2>/dev/null || true)"
    else
      local total_file_lines=0
      total_file_lines="$(wc -l < "$fpath" 2>/dev/null | tr -d '[:space:]' || printf '0')"
      if [[ ! "$total_file_lines" =~ ^[0-9]+$ ]]; then total_file_lines=0; fi
      if (( total_file_lines > max_lines )); then
        info "Scanning the most recent ${max_lines} lines of ${input_arg} (of ${total_file_lines} total)."
        raw_logs="$(tail -n "$max_lines" -- "$fpath" 2>/dev/null || true)"
      else
        raw_logs="$(cat -- "$fpath" 2>/dev/null || true)"
      fi
    fi
  elif (( $# > 0 )) && [[ -n "$input_arg" ]]; then
    # Ingest all raw arguments joined with newlines so no lines are dropped.
    raw_logs="$1"
    shift || true
    while (( $# > 0 )); do
      raw_logs+=$'\n'"$1"
      shift || true
    done
    source_label="raw argument"
  elif [[ ! -t 0 ]]; then
    raw_logs="$(head -c "$max_bytes" 2>/dev/null || true)"
    source_label="stdin"
  else
    printf 'Choose log input:\n'
    printf '  1) Browse and pick a log file (File Manager)\n'
    printf '  2) Paste raw logs (end with a line containing only EOF or Ctrl+D)\n'
    printf 'Select [1-2] (default 1): '
    local pick_mode=""
    IFS= read -r pick_mode || pick_mode="1"
    if [[ "$pick_mode" == "2" ]]; then
      printf 'Paste Python, Bash, or Git logs below. Type EOF on a new line when done:\n'
      local pline="" pcount=0
      while IFS= read -r pline; do
        if [[ "$pline" == "EOF" ]]; then break; fi
        raw_logs+="${pline}"$'\n'
        pcount=$((pcount + 1))
        if (( pcount >= max_lines )); then
          warn "Reached ${max_lines}-line safety limit."
          break
        fi
      done
      source_label="pasted raw logs"
    else
      if run_file_picker "file" "Select log file to parse" "."; then
        action_log_parser "$PICKED_PATH"
        return $?
      fi
      info "Log picker cancelled."
      return 0
    fi
  fi

  if [[ -z "${raw_logs//[[:space:]]/}" ]]; then
    warn "No log content provided."
    info "Usage: clcleaner --parse-log <file.log>   or   cat app.log | clcleaner --parse-log"
    return 0
  fi

  # Deduplicated findings in parallel indexed arrays (Bash 3.2+ safe).
  local -a f_key=() f_sev=() f_src=() f_title=() f_why=() f_fix=() f_lines=() f_excerpt=() f_cnt=() f_tool=()
  local total_lines=0 non_empty_lines=0 err_total=0 warn_total=0 crit_total=0
  local has_py_tb=0
  local clue_py=0 clue_bash=0 clue_git=0

  # Helper to add or increment a finding while preserving matched line numbers (capped display).
  add_log_finding() {
    local k="$1" s="$2" sr="$3" t="$4" w="$5" fx="$6" tl="$7" lno="$8" raw_l="$9"
    local found_idx=-1 idx=0
    while (( idx < ${#f_key[@]} )); do
      if [[ "${f_key[$idx]}" == "$k" ]]; then
        found_idx="$idx"
        break
      fi
      idx=$((idx + 1))
    done
    if (( found_idx >= 0 )); then
      f_cnt[$found_idx]=$(( f_cnt[found_idx] + 1 ))
      local cur_lines="${f_lines[$found_idx]}"
      # Store up to 6 distinct line numbers so long logs stay readable.
      local cur_cnt="${f_cnt[$found_idx]}"
      if (( cur_cnt <= 6 )); then
        f_lines[$found_idx]="${cur_lines}, ${lno}"
      fi
    else
      local clean_ex
      clean_ex="$(redact_log_line "$raw_l")"
      f_key+=("$k"); f_sev+=("$s"); f_src+=("$sr"); f_title+=("$t")
      f_why+=("$w"); f_fix+=("$fx"); f_lines+=("$lno"); f_excerpt+=("$clean_ex")
      f_cnt+=(1); f_tool+=("$tl")
    fi
    case "$s" in
      CRITICAL) crit_total=$((crit_total + 1)) ;;
      ERROR)    err_total=$((err_total + 1)) ;;
      WARN)     warn_total=$((warn_total + 1)) ;;
    esac
  }

  local line_no=0 line low=""
  while IFS= read -r line || [[ -n "$line" ]]; do
    line_no=$((line_no + 1))
    total_lines="$line_no"
    line="${line%$'\r'}"
    [[ -n "${line//[[:space:]]/}" ]] || continue
    non_empty_lines=$((non_empty_lines + 1))

    if (( BASH_VERSINFO[0] >= 4 )); then
      low="${line,,}"
    else
      low="$(printf '%s' "$line" | tr '[:upper:]' '[:lower:]')"
    fi

    # Secondary clues used only if zero findings matched.
    if [[ "$low" == *".py\""* || "$low" == *"python"* || "$low" == *"traceback"* ]]; then clue_py=1; fi
    if [[ "$low" == *"bash:"* || "$low" == *"sh:"* || "$low" == *"jq:"* ]]; then clue_bash=1; fi
    if [[ "$low" == *"git:"* || "$low" == *"git "* || "$low" == *"fatal:"* || "$low" == *"non-fast-forward"* ]]; then clue_git=1; fi

    local line_matched=0 specific_perm=0 specific_cnf=0

    # --- Python rules ---
    if [[ "$low" == *"traceback (most recent call last)"* ]]; then
      has_py_tb=1; line_matched=1
      add_log_finding "py-tb" "ERROR" "Python" "Python Traceback detected" \
        "An unhandled exception stopped the Python script." \
        "Read the LAST line of the traceback (the actual exception) and the innermost .py file/line." "" "$line_no" "$line"
    fi
    if [[ "$low" == *"jsondecodeerror"* || "$low" == *"json.decoder.jsondecodeerror"* || "$low" == *"expecting value: line"* ]]; then
      line_matched=1
      add_log_finding "py-json" "ERROR" "Python" "Python JSONDecodeError (invalid JSON)" \
        "Input is empty, truncated, malformed JSON, or an HTML/text error response instead of JSON." \
        "Inspect the raw payload/status code first, validate JSON (e.g., python3 -m json.tool), and wrap json.loads()/response.json() in try/except json.JSONDecodeError with input validation." "" "$line_no" "$line"
    fi
    if [[ "$low" == *"externally-managed-environment"* || "$low" == *"pep 668"* ]]; then
      line_matched=1
      add_log_finding "py-pep668" "ERROR" "Python" "System Python is locked (PEP 668)" \
        "Linux/Termux blocks direct global pip installs to protect system packages." \
        "Use a virtual environment: python3 -m venv .venv && .venv/bin/pip install <package>." "" "$line_no" "$line"
    fi
    if [[ "$low" == *"modulenotfounderror"* || "$low" == *"no module named"* ]]; then
      line_matched=1
      local mod_name="" mod_re="[Nn]o[[:space:]]+module[[:space:]]+named[[:space:]]+['\"]([A-Za-z0-9_.-]{1,64})['\"]"
      if [[ "$line" =~ $mod_re ]]; then
        mod_name="${BASH_REMATCH[1]:-}"
      fi
      if [[ -n "$mod_name" ]]; then
        add_log_finding "py-mod-${mod_name}" "ERROR" "Python" "Missing Python module: ${mod_name}" \
          "Package '${mod_name}' is not installed in the active Python interpreter or venv." \
          "Confirm your venv is active, then install '${mod_name}' (e.g., python3 -m venv .venv && .venv/bin/pip install ${mod_name})." "" "$line_no" "$line"
      else
        add_log_finding "py-mod" "ERROR" "Python" "Missing Python module" \
          "The imported package is not installed in the active Python interpreter/venv." \
          "Activate your venv (or create one) and run: pip install <missing-package>." "" "$line_no" "$line"
      fi
    elif [[ "$low" == *"importerror"* ]]; then
      line_matched=1
      add_log_finding "py-imp" "ERROR" "Python" "Python import failure" \
        "Missing dependency, circular import, or wrong module/package version." \
        "Check the imported symbol name, avoid naming your script the same as a library, and verify venv packages." "" "$line_no" "$line"
    fi
    if [[ "$low" == *"indentationerror"* || "$low" == *"taberror"* ]]; then
      line_matched=1
      add_log_finding "py-indent" "ERROR" "Python" "Python indentation / tab-space error" \
        "Mixed tabs and spaces or uneven block indentation broke parsing." \
        "Convert tabs to 4 spaces consistently (check .editorconfig or editor whitespace view)." "" "$line_no" "$line"
    elif [[ "$low" == *"syntaxerror"* ]]; then
      line_matched=1
      add_log_finding "py-syn" "ERROR" "Python" "Python syntax error" \
        "Invalid Python syntax (missing colon, unclosed quote/bracket, or older Python version)." \
        "Check the line shown (and the line just above it) plus python3 --version." "" "$line_no" "$line"
    fi
    if [[ "$low" == *"attributeerror"* ]]; then
      line_matched=1
      add_log_finding "py-attr" "ERROR" "Python" "AttributeError (often NoneType)" \
        "Code accessed a method or property on an object that does not have it (frequently None)." \
        "Guard against None before calling the attribute, or check the object's type." "" "$line_no" "$line"
    fi
    if [[ "$low" == *"typeerror"* ]]; then
      line_matched=1
      add_log_finding "py-type" "ERROR" "Python" "TypeError (incompatible types/args)" \
        "Wrong number of arguments or mixing types (like adding str and int)." \
        "Inspect the function signature and convert types explicitly (e.g., str(), int())." "" "$line_no" "$line"
    fi
    if [[ "$low" == *"keyerror"* ]]; then
      line_matched=1
      add_log_finding "py-key" "ERROR" "Python" "KeyError (missing dict key)" \
        "Dictionary lookup tried to read a key that does not exist." \
        "Use dict.get('key', default) or verify the key exists with 'in' before reading." "" "$line_no" "$line"
    fi
    if [[ "$low" == *"valueerror"* ]]; then
      line_matched=1
      add_log_finding "py-val" "ERROR" "Python" "ValueError (invalid value)" \
        "Function received an argument of the right type but an invalid value (e.g., int('abc'))." \
        "Validate or sanitize input values before converting/parsing." "" "$line_no" "$line"
    fi
    if [[ "$low" == *"indexerror"* ]]; then
      line_matched=1
      add_log_finding "py-idx" "ERROR" "Python" "IndexError (list out of range)" \
        "Tried to access a list/tuple position past its length." \
        "Check len(items) before indexing (or check empty input lines/splits)." "" "$line_no" "$line"
    fi
    if [[ "$low" == *"zerodivisionerror"* ]]; then
      line_matched=1
      add_log_finding "py-div0" "ERROR" "Python" "ZeroDivisionError" \
        "A calculation divided by zero." \
        "Check the denominator is non-zero before dividing." "" "$line_no" "$line"
    fi
    if [[ "$low" == *"unicodedecodeerror"* ]]; then
      line_matched=1
      add_log_finding "py-utf8" "ERROR" "Python" "UnicodeDecodeError (file encoding)" \
        "File contains bytes invalid for the active encoding (common on Windows cp1252)." \
        "Open files explicitly with encoding='utf-8', errors='replace'." "" "$line_no" "$line"
    fi
    if [[ "$low" == *"recursionerror"* ]]; then
      line_matched=1
      add_log_finding "py-rec" "CRITICAL" "Python" "RecursionError (infinite recursion)" \
        "A function called itself without hitting a base exit condition." \
        "Add a proper base case or rewrite the loop iteratively." "" "$line_no" "$line"
    fi
    if [[ "$low" == *"database is locked"* ]]; then
      line_matched=1
      add_log_finding "py-sqlite" "ERROR" "Python" "SQLite database is locked" \
        "Another process or open transaction is still holding a write lock." \
        "Close lingering connections, use 'with conn:', or set a timeout/WAL mode." "" "$line_no" "$line"
    fi
    if [[ "$low" == *"memoryerror"* ]]; then
      line_matched=1
      add_log_finding "py-oom" "CRITICAL" "Python" "Python MemoryError (out of RAM)" \
        "Tried to load too much data into memory at once." \
        "Stream files line-by-line or process data in smaller chunks/generators." "" "$line_no" "$line"
    fi
    if [[ "$low" == *"filenotfounderror"* ]]; then
      line_matched=1
      add_log_finding "py-fnf" "ERROR" "Python" "Python FileNotFoundError" \
        "Target file path is wrong, relative to the wrong cwd, or deleted." \
        "Check os.getcwd(), verify the path spelling, or pick the file with File Manager (f)." "" "$line_no" "$line"
    fi

    # --- Bash / Shell rules ---
    if [[ "$low" == *"bad interpreter"* || "$low" == *"\\r: command not found"* || "$low" == *"\$'\\r'"* || "$low" == *$'\r'* || "$low" == *"^m"* ]]; then
      line_matched=1; specific_cnf=1
      add_log_finding "sh-crlf" "ERROR" "Bash" "CRLF line endings in script" \
        "Windows CRLF (\\r\\n) endings break Linux/Termux/Git Bash execution." \
        "Run: clcleaner --apply --run fix-crlf . (preview first with --dry-run)." "fix-crlf" "$line_no" "$line"
    fi
    if [[ "$low" == *"jq: parse error"* || "$low" == *"jq: error"* ]]; then
      line_matched=1
      add_log_finding "sh-jq-parse" "ERROR" "Bash" "jq JSON parse/filter error" \
        "Input piped into jq was invalid/empty JSON, or the jq filter expression failed." \
        "Validate the raw input first (e.g., python3 -m json.tool), check HTTP error text, and double-check jq filter quotes/field names." "" "$line_no" "$line"
    fi
    if [[ "$low" == *"unbound variable"* ]]; then
      line_matched=1
      add_log_finding "sh-setu" "ERROR" "Bash" "Unbound variable (set -u)" \
        "Script referenced an unset variable while strict mode (set -u) is active." \
        "Provide a safe default like \"\${VAR:-}\" or check it is defined before reading." "" "$line_no" "$line"
    fi
    if [[ "$low" == *"bad substitution"* ]]; then
      line_matched=1
      add_log_finding "sh-badsub" "ERROR" "Bash" "Bad substitution (Bash vs sh)" \
        "Bash parameter syntax ran under plain /bin/sh (dash) or has a typo." \
        "Run with 'bash <script.sh>' and check braces in \${...} expressions." "" "$line_no" "$line"
    fi
    if [[ "$low" == *"syntax error: \"(\" unexpected"* ]]; then
      line_matched=1
      add_log_finding "sh-dash" "ERROR" "Bash" "Bash script executed with sh/dash" \
        "Array or function syntax requires Bash, not POSIX sh." \
        "Launch with 'bash <script.sh>' instead of 'sh <script.sh>'." "" "$line_no" "$line"
    fi
    if [[ "$low" == *"unexpected eof while looking for matching"* || "$low" == *"syntax error near unexpected token"* ]]; then
      line_matched=1
      add_log_finding "sh-syn" "ERROR" "Bash" "Bash syntax / unclosed quote error" \
        "Missing quote, fi/done/esac, brace, or CRLF line endings earlier in the script." \
        "Run 'bash -n <script.sh>' (and check fix-crlf if edited on Windows)." "fix-crlf" "$line_no" "$line"
    fi
    if [[ "$specific_cnf" -eq 0 && ( "$low" == *"command not found"* || "$low" == *"is not recognized as an internal or external command"* ) ]]; then
      line_matched=1
      local missing_cmd="" cnf_re1="([a-z0-9._+-]{1,48}):[[:space:]]+command[[:space:]]+not[[:space:]]+found"
      local cnf_re2="command[[:space:]]+not[[:space:]]+found:[[:space:]]*([a-z0-9._+-]{1,48})"
      local cnf_re3="'([a-z0-9._+-]{1,48})'.*is[[:space:]]+not[[:space:]]+recognized"
      if [[ "$low" =~ $cnf_re1 ]]; then
        missing_cmd="${BASH_REMATCH[1]:-}"
      elif [[ "$low" =~ $cnf_re2 ]]; then
        missing_cmd="${BASH_REMATCH[1]:-}"
      elif [[ "$low" =~ $cnf_re3 ]]; then
        missing_cmd="${BASH_REMATCH[1]:-}"
      fi
      if [[ "$missing_cmd" == "jq" || "$low" == *"jq: command not found"* ]]; then
        add_log_finding "sh-cnf-jq" "ERROR" "Bash" "Missing CLI tool: jq (not found on PATH)" \
          "jq is not installed or its directory is missing from PATH." \
          "Install jq (Debian/Ubuntu: sudo apt install jq | Termux: pkg install jq | macOS: brew install jq | Windows: winget install jqlang.jq). If already installed, restart your shell and check PATH." "audit-path" "$line_no" "$line"
      elif [[ -n "$missing_cmd" && "$missing_cmd" != "bash" && "$missing_cmd" != "sh" && "$missing_cmd" != "line" ]]; then
        add_log_finding "sh-cnf-${missing_cmd}" "ERROR" "Bash" "Command not found on PATH: ${missing_cmd}" \
          "'${missing_cmd}' is not installed or its bin folder is missing from PATH." \
          "Install '${missing_cmd}' using your OS package manager; if already installed, restart your shell and run 'clcleaner --run audit-path' to check PATH." "audit-path" "$line_no" "$line"
      else
        add_log_finding "sh-cnf" "ERROR" "Bash" "Command not found on PATH" \
          "Program is not installed or its bin folder is missing from PATH." \
          "Install the missing package or run 'clcleaner --run audit-path' to inspect PATH." "audit-path" "$line_no" "$line"
      fi
    fi
    if [[ "$low" == *"ambiguous redirect"* ]]; then
      line_matched=1
      add_log_finding "sh-redir" "ERROR" "Bash" "Ambiguous redirect" \
        "An unquoted redirect target variable was empty or contained spaces." \
        "Double-quote the target file path: echo hi > \"\$out_file\"." "" "$line_no" "$line"
    fi
    if [[ "$low" == *"unary operator expected"* || "$low" == *"too many arguments"* ]]; then
      line_matched=1
      add_log_finding "sh-quote" "ERROR" "Bash" "Unquoted variable in [ ... ] test" \
        "An empty or multi-word variable broke a single-bracket test." \
        "Use [[ \"\$var\" == ... ]] or always double-quote variables inside [ ... ]." "" "$line_no" "$line"
    fi
    if [[ "$low" == *"argument list too long"* ]]; then
      line_matched=1
      add_log_finding "sh-argmax" "ERROR" "Bash" "Argument list too long" \
        "A wildcard expansion passed too many filenames at once." \
        "Use find ... -exec ... + or xargs -0 instead of passing * directly." "" "$line_no" "$line"
    fi
    if [[ "$low" == *"readonly variable"* ]]; then
      line_matched=1
      add_log_finding "sh-ro" "ERROR" "Bash" "Tried to overwrite readonly variable" \
        "Script reassigned a constant or shell variable marked readonly (e.g., UID)." \
        "Rename your local variable so it does not collide with a readonly name." "" "$line_no" "$line"
    fi
    if [[ "$low" == *"broken pipe"* ]]; then
      line_matched=1
      add_log_finding "sh-pipe" "WARN" "Bash" "Broken pipe (SIGPIPE)" \
        "Downstream reader (like head or grep -q) exited early before writer finished." \
        "Usually harmless with head; if fatal under pipefail, handle exit code 141 safely." "" "$line_no" "$line"
    fi

    # --- Git rules ---
    if [[ "$low" == *"detected dubious ownership"* || "$low" == *"dubious ownership"* ]]; then
      line_matched=1
      add_log_finding "git-own" "ERROR" "Git" "Git safe.directory ownership block" \
        "Repo folder owner differs from current user (common on WSL/Windows/Termux)." \
        "Confirm you trust/own this folder, then run: git config --global --add safe.directory \"\$(pwd)\"." "" "$line_no" "$line"
    fi
    if [[ "$low" == *"not a git repository"* ]]; then
      line_matched=1
      add_log_finding "git-norepo" "ERROR" "Git" "Not inside a Git repository" \
        "Git command ran outside a folder containing .git." \
        "Check pwd and cd into your repo folder (or run 'git init' only if creating a new repo)." "" "$line_no" "$line"
    fi
    if [[ "$low" == *"conflict (content)"* || "$low" == *"merge conflict"* || "$low" == *"automatic merge failed"* ]]; then
      line_matched=1
      add_log_finding "git-conflict" "CRITICAL" "Git" "Git merge conflict" \
        "Both branches edited the same lines; Git paused so nothing is lost." \
        "Run 'git status', resolve <<<<<<< ======= >>>>>>> markers, then 'git add' and 'git commit' (or abort with 'git merge --abort')." "git-health" "$line_no" "$line"
    fi
    if [[ "$low" == *"non-fast-forward"* || "$low" == *"fetch first"* || "$low" == *"updates were rejected"* ]]; then
      line_matched=1
      add_log_finding "git-nff" "ERROR" "Git" "Git push rejected (remote is ahead)" \
        "Remote branch has commits that are not in your local branch yet." \
        "Check 'git status' first. Sync with 'git pull --rebase' for a linear history, or 'git pull --no-rebase' (merge) if unsure or on a shared branch. Avoid '--force' unless rewriting history is intended." "git-health" "$line_no" "$line"
    fi
    if [[ "$low" == *"divergent branches"* || "$low" == *"need to specify how to reconcile"* ]]; then
      line_matched=1
      add_log_finding "git-div" "WARN" "Git" "Git pull needs reconcile strategy" \
        "Local and remote branches diverged and Git requires an explicit strategy." \
        "Choose 'git pull --rebase' (linear history) or 'git pull --no-rebase' (merge commit) depending on team workflow, or inspect git-health." "git-health" "$line_no" "$line"
    fi
    if [[ "$low" == *"index.lock"* || "$low" == *"another git process seems to be running"* ]]; then
      line_matched=1
      add_log_finding "git-lock" "ERROR" "Git" "Stale Git index.lock file" \
        "A previous Git command crashed or another Git process is still running." \
        "Verify no Git process is active first, then remove '.git/index.lock'." "" "$line_no" "$line"
    fi
    if [[ "$low" == *"permission denied (publickey)"* ]]; then
      line_matched=1; specific_perm=1
      add_log_finding "git-ssh" "ERROR" "Git" "Git SSH authentication failed" \
        "SSH key permissions are too open, key is missing from ssh-agent, or public key is not registered." \
        "Check SSH permissions with 'fix-ssh-perms' and verify your key/agent setup (or switch to HTTPS remote if preferred)." "fix-ssh-perms" "$line_no" "$line"
    fi
    if [[ "$low" == *"detached head"* ]]; then
      line_matched=1
      add_log_finding "git-det" "WARN" "Git" "Git is in detached HEAD state" \
        "You checked out a commit or tag directly instead of a branch." \
        "If you plan to make commits, create a branch first: git switch -c my-branch." "git-health" "$line_no" "$line"
    fi
    if [[ "$low" == *"would be overwritten by"* ]]; then
      line_matched=1
      add_log_finding "git-dirty" "ERROR" "Git" "Local changes block checkout/merge" \
        "Uncommitted edits would be lost by switching branches or pulling." \
        "Save work with 'git stash push -u' (or commit it), then retry." "" "$line_no" "$line"
    fi
    if [[ "$low" == *"filename too long"* ]]; then
      line_matched=1
      add_log_finding "git-long" "ERROR" "Git" "Git filename too long (Windows)" \
        "Path exceeds Windows legacy 260-character limit." \
        "Run 'clcleaner --apply --run fix-git-defaults' (or 'git config --global core.longpaths true')." "fix-git-defaults" "$line_no" "$line"
    fi
    if [[ "$low" == *"lf will be replaced by crlf"* || "$low" == *"crlf will be replaced by lf"* ]]; then
      line_matched=1
      add_log_finding "git-eol" "WARN" "Git" "Git line-ending (CRLF/LF) warning" \
        "core.autocrlf differs from file endings in the working tree." \
        "Review 'core.autocrlf' (Windows: true, Linux/Termux: input) via fix-git-defaults and check scripts with fix-crlf." "fix-crlf" "$line_no" "$line"
    fi
    if [[ "$low" == *"refusing to merge unrelated histories"* ]]; then
      line_matched=1
      add_log_finding "git-unrel" "ERROR" "Git" "Unrelated Git histories" \
        "Local repo and remote do not share a common starting commit." \
        "Verify the remote URL is the right repository before considering '--allow-unrelated-histories'." "" "$line_no" "$line"
    fi
    if [[ "$low" == *"src refspec"* && "$low" == *"does not match any"* ]]; then
      line_matched=1
      add_log_finding "git-refspec" "ERROR" "Git" "Git push branch has no commits yet" \
        "You pushed a branch name (e.g., main) before making your first commit." \
        "Check your branch name with 'git branch' and make at least one commit first." "" "$line_no" "$line"
    fi
    if [[ "$low" == *"pathspec"* && "$low" == *"did not match"* ]]; then
      line_matched=1
      add_log_finding "git-pathspec" "ERROR" "Git" "Git pathspec / branch not found" \
        "File path, branch, or tag passed to Git does not exist." \
        "Verify spelling with 'git status' or 'git branch -a'." "" "$line_no" "$line"
    fi
    if [[ "$low" == *"rpc failed"* || "$low" == *"http 413"* || "$low" == *"unexpected disconnect"* ]]; then
      line_matched=1
      add_log_finding "git-rpc" "ERROR" "Git" "Git push/fetch interrupted or too large" \
        "Network drop or oversized binary files inside commit history." \
        "Retry on a stable connection and inspect oversized files with find-large-files." "find-large-files" "$line_no" "$line"
    fi

    # --- General / System rules ---
    if [[ "$low" == *"unprotected private key"* || ( "$low" == *"permissions"* && "$low" == *"too open"* ) ]]; then
      line_matched=1; specific_perm=1
      add_log_finding "sys-ssh" "ERROR" "System" "Insecure SSH key permissions" \
        "OpenSSH refuses private keys readable by group/others." \
        "Run: clcleaner --apply --run fix-ssh-perms" "fix-ssh-perms" "$line_no" "$line"
    fi
    if [[ "$low" == *"eaddrinuse"* || "$low" == *"address already in use"* ]]; then
      line_matched=1
      local lp="" pfix="Run: clcleaner --run port-inspector <port>"
      if [[ "$low" =~ (port[[:space:]]+|:)([0-9]{1,5}) ]]; then
        lp="${BASH_REMATCH[2]:-}"
      fi
      if [[ -n "$lp" ]] && is_port "$lp"; then
        pfix="Run: clcleaner --run port-inspector ${lp}"
      fi
      add_log_finding "sys-port" "ERROR" "System" "TCP port already in use" \
        "Another process is already listening on the same port." \
        "$pfix" "port-inspector" "$line_no" "$line"
    fi
    if [[ "$low" == *"no space left on device"* || "$low" == *"enospc"* ]]; then
      line_matched=1
      add_log_finding "sys-enospc" "CRITICAL" "System" "Disk or storage is full (ENOSPC)" \
        "Zero free space left on the target filesystem." \
        "Run 'clcleaner --run disk-usage .' and 'clcleaner --run find-large-files .'." "disk-usage" "$line_no" "$line"
    fi
    if [[ "$low" == *"ssl certificate problem"* || "$low" == *"unable to get local issuer certificate"* || "$low" == *"sslcertverificationerror"* ]]; then
      line_matched=1
      add_log_finding "sys-tls" "ERROR" "System" "TLS / CA certificate verification failed" \
        "CA certificate bundle is outdated or missing (avoid disabling SSL checks)." \
        "Update system CA certificates (Termux: pkg install ca-certificates; Linux: reinstall ca-certificates)." "" "$line_no" "$line"
    fi
    if [[ "$low" == *"temporary failure in name resolution"* || "$low" == *"could not resolve host"* || "$low" == *"getaddrinfo failed"* ]]; then
      line_matched=1
      add_log_finding "sys-dns" "ERROR" "System" "DNS / name resolution failure" \
        "Domain name could not be resolved to an IP address." \
        "Run: clcleaner --online --run net-diag" "net-diag" "$line_no" "$line"
    fi
    if [[ "$low" == *"connection refused"* || "$low" == *"connectionrefusederror"* ]]; then
      line_matched=1
      add_log_finding "sys-conn" "ERROR" "System" "Connection refused" \
        "No server is listening on the target host and port." \
        "Start the target service first or inspect ports with: clcleaner --run port-inspector <port>" "port-inspector" "$line_no" "$line"
    fi
    if [[ "$low" == *"segmentation fault"* || "$low" == *"out of memory"* || "$low" == *"oom-killer"* ]]; then
      line_matched=1
      add_log_finding "sys-oom" "CRITICAL" "System" "Process crash / Out-of-Memory" \
        "A native binary crashed or the OS killed it for using too much RAM." \
        "Check free RAM, reduce batch sizes, and confirm CPU architecture matches the binary." "" "$line_no" "$line"
    fi
    if [[ "$specific_perm" -eq 0 && ( "$low" == *"permission denied"* || "$low" == *"eacces"* || "$low" == *"permissionerror"* ) ]]; then
      line_matched=1
      add_log_finding "sys-perm" "ERROR" "System" "Permission denied" \
        "Missing execute bit, wrong file owner, or restricted directory (avoid chmod 777)." \
        "Use 'chmod +x <script>' if it is a script, check folder ownership, or run fix-ssh-perms for SSH keys." "fix-ssh-perms" "$line_no" "$line"
    fi
    if [[ "$line_matched" -eq 0 && "$low" == *"no such file or directory"* ]]; then
      line_matched=1
      add_log_finding "sys-enoent" "ERROR" "System" "Missing file, directory, or bad shebang" \
        "Wrong working directory, broken symlink, or hardcoded /bin/bash on Termux." \
        "Check pwd/spelling, run find-broken-links, or termux-fix-shebangs on Termux." "find-broken-links" "$line_no" "$line"
    fi
    if [[ "$line_matched" -eq 0 && ( "$low" == *"deprecated"* || "$low" == *"deprecationwarning"* || "$low" == *"warning:"* ) ]]; then
      add_log_finding "sys-warn" "WARN" "General" "Warning reported in log" \
        "Non-fatal warning noticed; usually safe now but worth reviewing." \
        "Review the excerpt below; prioritize any CRITICAL/ERROR findings first." "" "$line_no" "$line"
    fi
  done <<< "$raw_logs"

  # Derive Detected directly from actual matched findings so header never contradicts findings.
  local has_py=0 has_sh=0 has_git=0 has_sys=0
  local fi=0
  while (( fi < ${#f_src[@]} )); do
    case "${f_src[$fi]}" in
      Python) has_py=1 ;;
      Bash)   has_sh=1 ;;
      Git)    has_git=1 ;;
      System) has_sys=1 ;;
    esac
    fi=$((fi + 1))
  done
  local -a detected=()
  if (( has_py == 1 )); then detected+=("Python"); fi
  if (( has_sh == 1 )); then detected+=("Bash"); fi
  if (( has_git == 1 )); then detected+=("Git"); fi
  if (( ${#detected[@]} == 0 )); then
    if (( has_sys == 1 )); then
      detected+=("System")
    elif (( ${#f_key[@]} == 0 )); then
      if (( clue_py == 1 )); then detected+=("Python"); fi
      if (( clue_bash == 1 )); then detected+=("Bash"); fi
      if (( clue_git == 1 )); then detected+=("Git"); fi
    fi
  fi

  local detected_str="General"
  if (( ${#detected[@]} == 1 )); then
    detected_str="${detected[0]}"
  elif (( ${#detected[@]} > 1 )); then
    local joined="${detected[0]}" di=1
    while (( di < ${#detected[@]} )); do
      joined+=", ${detected[$di]}"
      di=$((di + 1))
    done
    detected_str="Mixed (${joined})"
  fi

  local lines_label="$total_lines"
  if (( non_empty_lines < total_lines )); then
    lines_label="${total_lines} (${non_empty_lines} non-empty)"
  fi

  printf 'clCLEANER Log Parser (Offline, Redacted)\n'
  printf '========================================\n'
  printf 'Source       : %s\n' "$source_label"
  printf 'Detected     : %s\n' "$detected_str"
  printf 'Lines scanned: %s\n' "$lines_label"
  printf 'Findings     : %d unique (%d critical, %d error, %d warning occurrences)\n' "${#f_key[@]}" "$crit_total" "$err_total" "$warn_total"

  if (( ${#f_key[@]} == 0 )); then
    printf '\n'
    ok "No known Python, Bash, Git, or system errors detected in the scanned lines."
    info "If something still looks wrong, inspect the raw tail or run 'clcleaner --fix-error'."
    return 0
  fi

  # Print findings ranked CRITICAL -> ERROR -> WARN so what matters shows first.
  local rank=0 sev_pass=""
  for sev_pass in CRITICAL ERROR WARN; do
    local i=0
    while (( i < ${#f_key[@]} )); do
      if [[ "${f_sev[$i]}" == "$sev_pass" ]]; then
        rank=$((rank + 1))
        local loc_lbl="line ${f_lines[$i]}"
        if (( f_cnt[i] > 1 )); then
          loc_lbl="lines ${f_lines[$i]}"
          if (( f_cnt[i] > 6 )); then
            loc_lbl+=" (+$(( f_cnt[i] - 6 )) more)"
          fi
        fi
        printf '\n%d. [%s] [%s] %s (%s, x%d)\n' \
          "$rank" "${f_sev[$i]}" "${f_src[$i]}" "${f_title[$i]}" "$loc_lbl" "${f_cnt[$i]}"
        printf '   Matched : %s\n' "${f_excerpt[$i]}"
        printf '   Why     : %s\n' "${f_why[$i]}"
        printf '   Fix     : %s\n' "${f_fix[$i]}"
        if [[ -n "${f_tool[$i]}" ]]; then
          printf '   Tool    : clcleaner --run %s\n' "${f_tool[$i]}"
        fi
      fi
      i=$((i + 1))
    done
  done

  if (( has_py_tb == 1 && ${#f_key[@]} == 1 )); then
    info "Tip: Paste the full traceback including its final exception line for an exact Python fix."
  fi
  return 0
}

# ------------------------------------------------------------------------------
# Built-in Interactive File Manager / Picker (Pure Bash, Zero-Fork Redraw)
# Works on Linux, Windows (Git Bash / WSL), and Termux without external tools.
# Sets global PICKED_PATH and returns 0 on selection, 1 on cancel.
# ------------------------------------------------------------------------------
# Removes control chars so hostile filenames can never corrupt terminal display.
sanitize_name_into_ret() {
  local s="$1"
  s="${s//$'\r'/}"
  s="${s//$'\n'/}"
  s="${s//$'\t'/ }"
  s="${s//$'\033'/}"
  RET_TEXT="$s"
}

# Interactive directory browser used by log-parser, safe-extract, safe-trash, and hotkey 'f'.
run_file_picker() {
  local mode="${1:-file}"        # "file" | "dir" | "any"
  local title="${2:-File Manager}"
  local start_dir="${3:-.}"
  PICKED_PATH=""

  if [[ ! -t 0 || ! -t 1 ]]; then
    err_msg "Interactive File Manager requires a terminal."
    return 1
  fi

  local cur_dir
  if [[ -d "$start_dir" ]]; then
    cur_dir="$(cd -- "$start_dir" 2>/dev/null && pwd || pwd)"
  else
    cur_dir="$(pwd)"
  fi

  local show_hidden=0
  local filter_q=""
  local in_filter=0
  local sel=0
  local scroll=0
  local status_msg=""
  local old_alt="$IN_ALT_SCREEN"
  local old_cursor="$CURSOR_HIDDEN"
  local need_save_stty=0

  if [[ "$old_alt" -eq 0 ]]; then
    STTY_SAVED="$(stty -g)"
    need_save_stty=1
    stty -echo -icanon min 1 time 0 2>/dev/null || true
    printf '\033[?1049h\033[?25l'
    IN_ALT_SCREEN=1
    CURSOR_HIDDEN=1
  fi

  local -a entries=() entry_types=() entry_names=()
  local reload_dir=1
  local key rest

  while true; do
    if (( reload_dir == 1 )); then
      entries=(); entry_types=(); entry_names=()
      if [[ "$cur_dir" != "/" ]]; then
        entries+=("..")
        entry_types+=("up")
        entry_names+=(".. (parent folder)")
      fi

      local fq_low=""
      if [[ -n "$filter_q" ]]; then
        if (( BASH_VERSINFO[0] >= 4 )); then fq_low="${filter_q,,}"; else fq_low="$(printf '%s' "$filter_q" | tr '[:upper:]' '[:lower:]')"; fi
      fi

      local -a dirs=() files=()
      local had_nullglob=0 had_dotglob=0
      shopt -q nullglob && had_nullglob=1 || true
      shopt -q dotglob && had_dotglob=1 || true
      shopt -s nullglob
      if (( show_hidden == 1 )); then shopt -s dotglob; else shopt -u dotglob; fi

      local item base base_low
      for item in "$cur_dir"/*; do
        base="${item##*/}"
        [[ "$base" == "." || "$base" == ".." ]] && continue
        if [[ -n "$fq_low" ]]; then
          if (( BASH_VERSINFO[0] >= 4 )); then base_low="${base,,}"; else base_low="$(printf '%s' "$base" | tr '[:upper:]' '[:lower:]')"; fi
          [[ "$base_low" == *"$fq_low"* ]] || continue
        fi
        if [[ -d "$item" ]]; then
          dirs+=("$base")
        elif [[ -e "$item" || -L "$item" ]]; then
          files+=("$base")
        fi
      done

      if (( had_nullglob == 0 )); then shopt -u nullglob; fi
      if (( had_dotglob == 1 )); then shopt -s dotglob; else shopt -u dotglob; fi

      local d
      for d in "${dirs[@]+"${dirs[@]}"}"; do
        sanitize_name_into_ret "$d"
        entries+=("$d")
        entry_types+=("dir")
        entry_names+=("[dir]  ${RET_TEXT}/")
      done
      local f
      for f in "${files[@]+"${files[@]}"}"; do
        sanitize_name_into_ret "$f"
        local tag="[file]"
        if [[ -L "${cur_dir%/}/${f}" ]]; then tag="[link]"; fi
        entries+=("$f")
        entry_types+=("file")
        entry_names+=("${tag} ${RET_TEXT}")
      done

      reload_dir=0
      sel=0
      scroll=0
    fi

    local total="${#entries[@]}"
    local max_vis=$(( TERM_ROWS - 9 ))
    if (( max_vis < 5 )); then max_vis=5; fi
    if (( total > 0 )); then
      if (( sel >= total )); then sel=$((total - 1)); fi
      if (( sel < 0 )); then sel=0; fi
      if (( sel < scroll )); then scroll="$sel"; fi
      if (( sel >= scroll + max_vis )); then scroll=$((sel - max_vis + 1)); fi
    else
      sel=0; scroll=0
    fi

    local inner="$TUI_INNER" hline="$TUI_HLINE"
    frame_reset
    frame_line "${C_BORDER}${BOX_TL}${hline}${BOX_TR}${C_RESET}"
    local hdr_txt=" ${title}  |  Mode: ${mode}"
    trunc_into_ret "$hdr_txt" "$inner"
    append_box_line "$inner" "$RET_TEXT" "${C_BOLD}${C_ACCENT}${RET_TEXT}${C_RESET}"

    sanitize_name_into_ret "$cur_dir"
    local path_txt=" Path: ${RET_TEXT}"
    trunc_into_ret "$path_txt" "$inner"
    append_box_line "$inner" "$RET_TEXT" "${C_MUTED}${RET_TEXT}${C_RESET}"
    frame_line "${C_BORDER}${BOX_ML}${hline}${BOX_MR}${C_RESET}"

    if (( total == 0 )); then
      append_box_line "$inner" " (empty folder or no matches)" "${C_MUTED} (empty folder or no matches)${C_RESET}"
    else
      local end_i=$(( scroll + max_vis ))
      if (( end_i > total )); then end_i="$total"; fi
      local idx="$scroll"
      while (( idx < end_i )); do
        local pref="  "
        if (( idx == sel )); then pref="> "; fi
        trunc_into_ret "${pref}${entry_names[$idx]}" "$inner"
        local disp="$RET_TEXT"
        if (( idx == sel )); then
          append_box_line "$inner" "$disp" "${C_SEL_BG}${C_BOLD}${C_ACCENT}${disp}${C_RESET}"
        elif [[ "${entry_types[$idx]}" == "dir" || "${entry_types[$idx]}" == "up" ]]; then
          append_box_line "$inner" "$disp" "${C_OK}${disp}${C_RESET}"
        else
          append_box_line "$inner" "$disp" "${C_FG}${disp}${C_RESET}"
        fi
        idx=$((idx + 1))
      done
    fi

    frame_line "${C_BORDER}${BOX_ML}${hline}${BOX_MR}${C_RESET}"
    local ftr
    if (( in_filter == 1 )); then
      ftr=" Filter: /${filter_q}_  [Enter] Apply  [Esc] Clear"
    elif [[ "$mode" == "dir" || "$mode" == "any" ]]; then
      ftr=" [↑↓] Move [Enter] Open/Pick [s] Pick Dir [.] Hidden [/] Find [q] Cancel"
    else
      ftr=" [↑↓] Move [Enter] Open/Pick [<-] Up [.] Hidden [/] Find [q] Cancel"
    fi
    trunc_into_ret "$ftr" "$inner"
    append_box_line "$inner" "$RET_TEXT" "${C_MUTED}${RET_TEXT}${C_RESET}"
    frame_line "${C_BORDER}${BOX_BL}${hline}${BOX_BR}${C_RESET}"
    if [[ -n "$status_msg" ]]; then
      trunc_into_ret " ${status_msg}" "$inner"
      frame_line "${C_WARN}${RET_TEXT}${C_RESET}"
    fi
    frame_flush
    status_msg=""

    IFS= read -rsn1 key || break

    if (( in_filter == 1 )); then
      if [[ "$key" == "$ESC" ]]; then
        IFS= read -rsn2 -t 0.01 rest || rest=""
        if [[ "$rest" == "$CTRL_E" ]]; then emergency_exit; fi
        filter_q=""; in_filter=0; reload_dir=1
      elif [[ "$key" == "" ]]; then
        in_filter=0
      elif [[ "$key" == "$DEL" || "$key" == "$BS" ]]; then
        if (( ${#filter_q} > 0 )); then
          filter_q="${filter_q:0:$(( ${#filter_q} - 1 ))}"
          reload_dir=1
        fi
      else
        filter_q+="$key"; reload_dir=1
      fi
      continue
    fi

    if [[ "$key" == "$ESC" ]]; then
      IFS= read -rsn2 -t 0.01 rest || rest=""
      if [[ "$rest" == "$CTRL_E" ]]; then emergency_exit; fi
      case "$rest" in
        '[A'|'OA') if (( total > 0 )); then if (( sel > 0 )); then sel=$((sel - 1)); else sel=$((total - 1)); fi; fi ;;
        '[B'|'OB') if (( total > 0 )); then if (( sel < total - 1 )); then sel=$((sel + 1)); else sel=0; fi; fi ;;
        '[D'|'OD')
          if [[ "$cur_dir" != "/" ]]; then
            cur_dir="$(dirname -- "$cur_dir")"
            filter_q=""; reload_dir=1
          fi
          ;;
        '[5')
          IFS= read -rsn1 -t 0.01 _ || true
          sel=$((sel - max_vis)); if (( sel < 0 )); then sel=0; fi
          ;;
        '[6')
          IFS= read -rsn1 -t 0.01 _ || true
          sel=$((sel + max_vis)); if (( total > 0 && sel >= total )); then sel=$((total - 1)); fi
          ;;
        '')
          if [[ -n "$filter_q" ]]; then
            filter_q=""; reload_dir=1
          else
            break
          fi
          ;;
      esac
      continue
    fi

    case "$key" in
      k|K) if (( total > 0 )); then if (( sel > 0 )); then sel=$((sel - 1)); else sel=$((total - 1)); fi; fi ;;
      j|J) if (( total > 0 )); then if (( sel < total - 1 )); then sel=$((sel + 1)); else sel=0; fi; fi ;;
      g) sel=0 ;;
      G) if (( total > 0 )); then sel=$((total - 1)); fi ;;
      '/' ) in_filter=1 ;;
      '.'|h|H)
        if (( show_hidden == 1 )); then show_hidden=0; else show_hidden=1; fi
        reload_dir=1
        ;;
      '-'|"$DEL"|"$BS")
        if [[ "$cur_dir" != "/" ]]; then
          cur_dir="$(dirname -- "$cur_dir")"
          filter_q=""; reload_dir=1
        fi
        ;;
      s|S)
        if [[ "$mode" == "dir" || "$mode" == "any" ]]; then
          PICKED_PATH="$cur_dir"
          break
        else
          status_msg="Select a file with Enter (this picker expects a file)."
        fi
        ;;
      q|Q)
        break
        ;;
      '')
        if (( total > 0 )); then
          local etype="${entry_types[$sel]}"
          local ename="${entries[$sel]}"
          if [[ "$etype" == "up" ]]; then
            cur_dir="$(dirname -- "$cur_dir")"
            filter_q=""; reload_dir=1
          elif [[ "$etype" == "dir" ]]; then
            local next_dir="${cur_dir%/}/${ename}"
            if [[ -r "$next_dir" && -x "$next_dir" ]]; then
              cur_dir="$next_dir"
              filter_q=""; reload_dir=1
            else
              status_msg="Permission denied opening folder: ${ename}"
            fi
          else
            if [[ "$mode" == "dir" ]]; then
              status_msg="Expected a folder (press 's' to select current directory)."
            else
              PICKED_PATH="${cur_dir%/}/${ename}"
              break
            fi
          fi
        fi
        ;;
    esac
  done

  if (( need_save_stty == 1 )); then
    printf '\033[?25h\033[?1049l'
    IN_ALT_SCREEN=0; CURSOR_HIDDEN=0
    stty "$STTY_SAVED" 2>/dev/null || true
  fi
  NEED_REDRAW=1
  [[ -n "$PICKED_PATH" ]]
}

# ------------------------------------------------------------------------------
# Menu Definitions (22 Tools)
# ------------------------------------------------------------------------------
# Three matching lists (same index = same tool) for the 22 CLI tools.
# Read by rebuild_filter(), format_menu_row_into_buf(), and run_tui() batch runner.
MENU_IDS=(
  "error-fixer"
  "log-parser"
  "fix-crlf"
  "audit-path"
  "convert-path"
  "fix-ssh-perms"
  "fix-git-defaults"
  "port-inspector"
  "clean-pkg-cache"
  "disk-usage"
  "find-large-files"
  "find-broken-links"
  "clean-empty-dirs"
  "normalize-names"
  "termux-doctor"
  "termux-fix-shebangs"
  "safe-trash"
  "safe-extract"
  "net-diag"
  "git-health"
  "shell-rc-audit"
  "export-env-report"
)

MENU_LABELS=(
  "Built-in Error Fixer (diagnose & repair)"
  "Log Parser (Python, Bash & Git logs)"
  "Fix CRLF line endings in scripts"
  "Audit PATH duplicates & unsafe entries"
  "Convert Windows <-> POSIX paths"
  "Repair ~/.ssh permissions (700/600)"
  "Apply safe cross-platform Git defaults"
  "Inspect process holding a TCP port"
  "Clean package manager cache"
  "Analyze top disk usage directories"
  "Find top 15 largest files"
  "Find or remove broken symlinks"
  "Find or remove empty subdirectories"
  "Normalize filenames with spaces"
  "Run Termux environment doctor"
  "Check & fix hardcoded Termux shebangs"
  "Move files to reversible safe trash"
  "Extract archive with zip-slip guard"
  "Run offline network & DNS diagnostic"
  "Check Git repository health"
  "Audit shell rc files for risky lines"
  "Export sanitized offline env report"
)

MENU_SCOPES=(
  "All (Offline)"
  "All (Offline)"
  "Windows / All"
  "All"
  "Windows"
  "Linux / Win"
  "All"
  "Linux / Win"
  "All"
  "Linux / Termux"
  "All"
  "Linux / Termux"
  "All"
  "All"
  "Termux"
  "Termux"
  "All"
  "All"
  "All (Offline)"
  "All"
  "All"
  "All (Redacted)"
)

# Filtered & queued indices (pure integer arrays, zero forks)
FILTERED_INDICES=()
QUEUED_FLAGS=()

# Updates FILTERED_INDICES to match FILTER_QUERY (case-insensitive search).
# Called whenever the user types or clears text in '/' filter mode inside run_tui().
rebuild_filter() {
  FILTERED_INDICES=()
  local i=0 total="${#MENU_IDS[@]}"
  local q="$FILTER_QUERY"
  local q_low=""
  if [[ -n "$q" ]]; then
    # Bash 4+ fast lowercase, fallback safe for Bash 3.2
    if (( BASH_VERSINFO[0] >= 4 )); then
      q_low="${q,,}"
    else
      q_low="$(printf '%s' "$q" | tr '[:upper:]' '[:lower:]')"
    fi
  fi
  while (( i < total )); do
    if [[ -z "$q_low" ]]; then
      FILTERED_INDICES+=("$i")
    else
      local hay
      if (( BASH_VERSINFO[0] >= 4 )); then
        hay="${MENU_IDS[$i],,} ${MENU_LABELS[$i],,} ${MENU_SCOPES[$i],,}"
      else
        hay="$(printf '%s %s %s' "${MENU_IDS[$i]}" "${MENU_LABELS[$i]}" "${MENU_SCOPES[$i]}" | tr '[:upper:]' '[:lower:]')"
      fi
      if [[ "$hay" == *"$q_low"* ]]; then
        FILTERED_INDICES+=("$i")
      fi
    fi
    i=$((i + 1))
  done
}

# Starts the batch queue with every tool marked 0 (unchecked).
init_queue_flags() {
  QUEUED_FLAGS=()
  local i=0 total="${#MENU_IDS[@]}"
  while (( i < total )); do
    QUEUED_FLAGS+=(0)
    i=$((i + 1))
  done
}

# Counts how many tools are queued with '*' and saves the total in RET_TEXT.
count_queued() {
  local c=0 i=0 total="${#QUEUED_FLAGS[@]}"
  while (( i < total )); do
    if [[ "${QUEUED_FLAGS[$i]}" -eq 1 ]]; then c=$((c + 1)); fi
    i=$((i + 1))
  done
  RET_TEXT="$c"
}

# Routes an action id (from --run, Enter, or batch queue) to its action_* function.
run_action_by_id() {
  local action_id="$1"
  shift || true
  case "$action_id" in
    error-fixer)         action_error_fixer "$@" ;;
    log-parser)          action_log_parser "$@" ;;
    fix-crlf)            action_fix_crlf "$@" ;;
    audit-path)          action_audit_path "$@" ;;
    convert-path)        action_convert_path "$@" ;;
    fix-ssh-perms)       action_fix_ssh_perms "$@" ;;
    fix-git-defaults)    action_fix_git_defaults "$@" ;;
    port-inspector)      action_port_inspector "$@" ;;
    clean-pkg-cache)     action_clean_pkg_cache "$@" ;;
    disk-usage)          action_disk_usage "$@" ;;
    find-large-files)    action_find_large_files "$@" ;;
    find-broken-links)   action_find_broken_links "$@" ;;
    clean-empty-dirs)    action_clean_empty_dirs "$@" ;;
    normalize-names)     action_normalize_names "$@" ;;
    termux-doctor)       action_termux_doctor "$@" ;;
    termux-fix-shebangs) action_termux_fix_shebangs "$@" ;;
    safe-trash)          action_safe_trash "$@" ;;
    safe-extract)        action_safe_extract "$@" ;;
    net-diag)            action_net_diag "$@" ;;
    git-health)          action_git_health "$@" ;;
    shell-rc-audit)      action_shell_rc_audit "$@" ;;
    export-env-report)   action_export_env_report "$@" ;;
    *)
      err_msg "Unknown action: $action_id"
      return 1
      ;;
  esac
}

# ------------------------------------------------------------------------------
# ZERO-FORK Synchronized Frame Renderer + 2-Row Differential Redraw
# ------------------------------------------------------------------------------
FRAME_BUF=""

# Starts a new buffered screen frame in sync mode so terminals never flicker.
frame_reset() {
  FRAME_BUF="${ESC}[?2026h${ESC}[H"
}

# Adds one line (clearing leftover chars to end of line) to FRAME_BUF.
frame_line() {
  FRAME_BUF+="${1}${ESC}[K"$'\n'
}

# Clears below the last line, ends sync mode, and prints the whole frame at once.
frame_flush() {
  FRAME_BUF+="${ESC}[J${ESC}[?2026l"
  printf '%s' "$FRAME_BUF"
}

# Draws one bordered row padded to the exact inner box width (counts plain text only).
append_box_line() {
  local inner="$1" plain="$2" styled="$3"
  local pad=$(( inner - ${#plain} ))
  if (( pad < 0 )); then pad=0; fi
  FRAME_BUF+="${C_BORDER}${BOX_V}${C_RESET}${styled}${SPACES_BUF:0:pad}${C_BORDER}${BOX_V}${C_RESET}${ESC}[K"$'\n'
}

# Formats a single tool menu row (with '>' highlight and '*' queue mark) into FRAME_BUF.
# Reused by both draw_tui() (full screen) and draw_tui_row_diff() (2-row scroll).
format_menu_row_into_buf() {
  local vis_pos="$1"
  local is_sel="$2"
  local inner="$TUI_INNER"
  local scope_w=14
  local label_w=$(( inner - scope_w - 8 ))
  if (( label_w < 18 )); then label_w=18; fi

  local real_idx="${FILTERED_INDICES[$vis_pos]}"
  local qmark=" "
  if [[ "${QUEUED_FLAGS[$real_idx]}" -eq 1 ]]; then qmark="*"; fi

  local prefix="  "
  if [[ "$is_sel" -eq 1 ]]; then prefix="> "; fi

  trunc_into_ret "${MENU_LABELS[$real_idx]}" "$label_w"
  local lbl="$RET_TEXT"
  local lpad=$(( label_w - ${#lbl} ))
  if (( lpad < 0 )); then lpad=0; fi

  trunc_into_ret "${MENU_SCOPES[$real_idx]}" "$scope_w"
  local scope="$RET_TEXT"
  local spad=$(( scope_w - ${#scope} ))
  if (( spad < 0 )); then spad=0; fi

  local plain=" ${prefix}${qmark} ${lbl}${SPACES_BUF:0:lpad}  ${scope}${SPACES_BUF:0:spad} "
  local pad=$(( inner - ${#plain} ))
  if (( pad < 0 )); then pad=0; fi

  if [[ "$is_sel" -eq 1 ]]; then
    FRAME_BUF+="${C_BORDER}${BOX_V}${C_RESET}${C_SEL_BG}${C_BOLD}${C_ACCENT} ${prefix}${C_OK}${qmark}${C_ACCENT} ${lbl}${SPACES_BUF:0:lpad}  ${C_RESET}${C_SEL_BG}${C_FG}${scope}${SPACES_BUF:0:spad}${SPACES_BUF:0:pad} ${C_BORDER}${BOX_V}${C_RESET}${ESC}[K"
  else
    FRAME_BUF+="${C_BORDER}${BOX_V}${C_RESET} ${C_FG}${prefix}${C_OK}${qmark}${C_FG} ${lbl}${SPACES_BUF:0:lpad}  ${C_MUTED}${scope}${SPACES_BUF:0:spad}${SPACES_BUF:0:pad} ${C_BORDER}${BOX_V}${C_RESET}${ESC}[K"
  fi
}

# Fast scroll update: repaints only the old and new selected rows in place.
# Called by run_tui() when moving inside the current page without scrolling the window.
draw_tui_row_diff() {
  local old_sel="$1"
  local new_sel="$2"
  local scroll_offset="$3"
  local old_screen_row=$(( old_sel - scroll_offset + 4 ))
  local new_screen_row=$(( new_sel - scroll_offset + 4 ))

  FRAME_BUF="${ESC}[?2026h"
  FRAME_BUF+="${ESC}[${old_screen_row};1H"
  format_menu_row_into_buf "$old_sel" 0
  FRAME_BUF+="${ESC}[${new_screen_row};1H"
  format_menu_row_into_buf "$new_sel" 1
  FRAME_BUF+="${ESC}[?2026l"
  printf '%s' "$FRAME_BUF"
}

# Draws the entire main TUI screen into FRAME_BUF and flushes it once.
# Uses cached TERM_ROWS, TUI_INNER, and TUI_HLINE from refresh_term_size().
draw_tui() {
  local selected="$1"
  local scroll_offset="$2"
  local plat_label="$3"
  local inner="$TUI_INNER"
  local hline="$TUI_HLINE"
  local total="${#FILTERED_INDICES[@]}"

  local max_visible=$(( TERM_ROWS - 8 ))
  if (( max_visible < 5 )); then max_visible=5; fi
  if (( total > 0 && max_visible > total )); then max_visible="$total"; fi

  local mode_label="DRY-RUN" mode_color="$C_OK"
  if [[ "$DRY_RUN" -eq 0 ]]; then
    mode_label="APPLY"
    mode_color="$C_WARN"
  fi

  count_queued
  local qcount="$RET_TEXT"

  frame_reset
  frame_line "${C_BORDER}${BOX_TL}${hline}${BOX_TR}${C_RESET}"

  local header_plain header_styled
  header_plain=" ${CLCLEANER_NAME}  ${plat_label} | ${THEME_NAME} | ${mode_label}"
  if (( qcount > 0 )); then
    header_plain+=" | Q:${qcount}"
  fi
  if (( ${#header_plain} > inner )); then
    trunc_into_ret "$header_plain" "$inner"
    header_plain="$RET_TEXT"
    header_styled="${C_BOLD}${C_ACCENT}${header_plain}${C_RESET}"
  else
    header_styled=" ${C_BOLD}${C_ACCENT}${CLCLEANER_NAME}${C_RESET}  ${C_MUTED}${plat_label}${C_RESET} ${C_BORDER}|${C_RESET} ${C_FG}${THEME_NAME}${C_RESET} ${C_BORDER}|${C_RESET} ${mode_color}${mode_label}${C_RESET}"
    if (( qcount > 0 )); then
      header_styled+=" ${C_BORDER}|${C_RESET} ${C_OK}Q:${qcount}${C_RESET}"
    fi
  fi
  append_box_line "$inner" "$header_plain" "$header_styled"
  frame_line "${C_BORDER}${BOX_ML}${hline}${BOX_MR}${C_RESET}"

  if (( total == 0 )); then
    local empty_msg=" No tools match filter '${FILTER_QUERY}'. Press Esc to clear."
    trunc_into_ret "$empty_msg" "$inner"
    append_box_line "$inner" "$RET_TEXT" "${C_MUTED}${RET_TEXT}${C_RESET}"
  else
    local end_idx=$(( scroll_offset + max_visible ))
    if (( end_idx > total )); then end_idx="$total"; fi
    local i="$scroll_offset"
    while (( i < end_idx )); do
      if (( i == selected )); then
        format_menu_row_into_buf "$i" 1
      else
        format_menu_row_into_buf "$i" 0
      fi
      FRAME_BUF+=$'\n'
      i=$((i + 1))
    done

    if (( total > max_visible )); then
      local scroll_info
      printf -v scroll_info ' Item %d/%d  (showing %d-%d)  [/] Filter  [g/G] Jump' "$((selected + 1))" "$total" "$((scroll_offset + 1))" "$end_idx"
      trunc_into_ret "$scroll_info" "$inner"
      append_box_line "$inner" "$RET_TEXT" "${C_MUTED}${RET_TEXT}${C_RESET}"
    fi
  fi

  frame_line "${C_BORDER}${BOX_ML}${hline}${BOX_MR}${C_RESET}"
  local footer_plain footer_styled
  if [[ -n "$FILTER_QUERY" ]]; then
    footer_plain=" Filter: /${FILTER_QUERY}  [Enter] Run  [Space] Queue  [Esc] Clear"
    trunc_into_ret "$footer_plain" "$inner"
    footer_plain="$RET_TEXT"
    footer_styled=" ${C_ACCENT}Filter:${C_RESET} ${C_FG}/${FILTER_QUERY}${C_RESET}  ${C_ACCENT}[Enter]${C_MUTED} Run  ${C_ACCENT}[Space]${C_MUTED} Queue  ${C_ACCENT}[Esc]${C_MUTED} Clear${C_RESET}"
  elif (( inner >= 72 )); then
    footer_plain=" [↑↓] Move [Enter] Run [Space] Queue [/] Find [e] Theme [h] Help [^H] Ref"
    footer_styled=" ${C_ACCENT}[↑↓]${C_MUTED} Move ${C_ACCENT}[Enter]${C_MUTED} Run ${C_ACCENT}[Space]${C_MUTED} Queue ${C_ACCENT}[/]${C_MUTED} Find ${C_ACCENT}[e]${C_MUTED} Theme ${C_ACCENT}[h]${C_MUTED} Help ${C_ACCENT}[^H]${C_MUTED} Ref${C_RESET}"
  else
    footer_plain=" [↑↓] Move [Enter] Run [/] Find [e] Theme [h] Help [^H] Ref [q] Quit"
    footer_styled=" ${C_ACCENT}[↑↓]${C_MUTED} Move ${C_ACCENT}[Enter]${C_MUTED} Run ${C_ACCENT}[/]${C_MUTED} Find ${C_ACCENT}[e]${C_MUTED} Theme ${C_ACCENT}[h]${C_MUTED} Help ${C_ACCENT}[^H]${C_MUTED} Ref${C_RESET}"
  fi
  append_box_line "$inner" "$footer_plain" "$footer_styled"
  frame_line "${C_BORDER}${BOX_BL}${hline}${BOX_BR}${C_RESET}"

  if [[ -n "$TUI_STATUS_MSG" ]]; then
    local sc="$C_ACCENT"
    if [[ "$TUI_STATUS_KIND" == "ok" ]]; then sc="$C_OK"; fi
    if [[ "$TUI_STATUS_KIND" == "warn" ]]; then sc="$C_WARN"; fi
    if [[ "$TUI_STATUS_KIND" == "err" ]]; then sc="$C_ERR"; fi
    frame_line " ${sc}${TUI_STATUS_MSG}${C_RESET}"
  fi
  frame_flush
}

# ------------------------------------------------------------------------------
# Quick Help (h) & Detailed Help (Ctrl+H) — Zero-Fork Rendering
# ------------------------------------------------------------------------------
# Draws the one-page keyboard shortcut cheat sheet opened with 'h' or '?'.
draw_quick_help() {
  local inner="$TUI_INNER" hline="$TUI_HLINE"
  frame_reset
  frame_line "${C_BORDER}${BOX_TL}${hline}${BOX_TR}${C_RESET}"
  append_box_line "$inner" " ${CLCLEANER_NAME} v${CLCLEANER_VERSION} — Quick Help" " ${C_BOLD}${C_ACCENT}${CLCLEANER_NAME} v${CLCLEANER_VERSION}${C_RESET} ${C_MUTED}— Quick Help${C_RESET}"
  frame_line "${C_BORDER}${BOX_ML}${hline}${BOX_MR}${C_RESET}"
  local -a lines=(
    " j / k or Up / Down   Move instantly (2-row diff redraw)"
    " g / G / PgUp / PgDn  Jump to top, bottom, or page"
    " /                    Filter tools live by keyword"
    " Space                Toggle action in batch queue (*)"
    " b                    Run all queued batch actions"
    " Enter                Run highlighted action"
    " d                    Toggle DRY-RUN (preview) / APPLY"
    " t                    Cycle through 8 built-in themes"
    " e                    Open interactive Theme Editor"
    " x                    Open Built-in Error Fixer (offline)"
    " l                    Open Log Parser (Python/Bash/Git)"
    " f                    Open Built-in File Manager"
    " h or ?               Toggle this Quick Help screen"
    " Ctrl + H             Open Detailed Help & action guide"
    " Ctrl + Alt + E       Emergency exit (restore TTY & quit)"
    " q / Esc              Close view or quit cleanly"
  )
  local l
  for l in "${lines[@]}"; do
    trunc_into_ret "$l" "$inner"
    append_box_line "$inner" "$RET_TEXT" "${C_FG}${RET_TEXT}${C_RESET}"
  done
  frame_line "${C_BORDER}${BOX_ML}${hline}${BOX_MR}${C_RESET}"
  append_box_line "$inner" " Press [Ctrl+H] Detailed Help  |  [h/Esc/q] Return" " ${C_ACCENT}[Ctrl+H]${C_MUTED} Detailed Help  |  ${C_ACCENT}[h/Esc/q]${C_MUTED} Return${C_RESET}"
  frame_line "${C_BORDER}${BOX_BL}${hline}${BOX_BR}${C_RESET}"
  frame_flush
}

# Interactive scrollable reference opened with Ctrl+H (also callable from Theme Editor).
# Restores NEED_REDRAW=1 when closing so run_tui() repaints the main list cleanly.
show_detailed_help_screen() {
  local scroll=0 key rest
  local -a doc=(
    "clCLEANER v${CLCLEANER_VERSION} — Complete Offline Reference"
    "================================================================"
    ""
    "ULTRA-FAST ZERO-FORK RENDERING"
    "  - Zero subshells spawned during scrolling or redraws."
    "  - Caches terminal size; updates instantly on SIGWINCH."
    "  - 2-row differential redraw updates only old & new selection."
    "  - DEC 2026 sync mode eliminates tearing & flicker."
    ""
    "FREE, OFFLINE & SECURITY GUARANTEES"
    "  - 100% free & Apache 2.0 open source. Zero external APIs."
    "  - Fully offline. net-diag is local unless --online is passed."
    "  - Strict Bash: set -euo pipefail, safe IFS, -- guards."
    "  - Zero eval, zero dynamic source of untrusted files."
    "  - Theme files reject symlinks & validate #RRGGBB hex strictly."
    "  - Archive extractor blocks ../ zip-slip & symlink escapes."
    "  - export-env-report auto-redacts keys, tokens, and passwords."
    ""
    "NEW PRODUCTIVITY FEATURES"
    "  - Press '/' to filter the 22 CLI tools live."
    "  - Press 'f' for built-in File Manager (pick files/dirs)."
    "  - Press 'l' for Log Parser (Python, Bash & Git logs)."
    "  - Press 'x' for Built-in Error Fixer (16+ offline rules)."
    "  - Press 'Space' to queue multiple tools (*), 'b' to run batch."
    "  - Press 'g' / 'G' or PgUp/PgDn for instant navigation."
    "  - Press 'e' for live in-terminal Theme Editor & save."
    "  - Press 'Ctrl+Alt+E' anytime for immediate emergency exit."
    ""
    "PLATFORM NOTES"
    "  Linux   : Auto-detects apt-get, dnf, pacman, apk & ss/lsof."
    "  Windows : Git Bash, MSYS2, Cygwin & WSL. Handles C:\\ paths."
    "  Termux  : ~/storage, UTF-8 locale, pkg clean, fix-shebang."
    ""
    "CLI FLAGS"
    "  -h, --help                 Show CLI help text"
    "  -v, --version              Print version (${CLCLEANER_VERSION})"
    "  -t, --theme <name|file>    Apply built-in or .conf theme"
    "      --edit-theme [name]    Launch interactive theme editor"
    "      --list-themes          Print all 8 built-in theme names"
    "      --export-theme <name>  Print safe key=value .conf theme"
    "      --dry-run              Preview without editing (default)"
    "      --apply                Allow mutating actions (w/ prompt)"
    "      --online               Opt-in DNS check inside net-diag"
    "      --no-color             Disable ANSI colors"
    "      --ascii                ASCII-only borders for old TTYs"
    "      --platform <os>        Force linux | windows | termux"
    "      --fix-error [text]     Diagnose error offline (blank=scan)"
    "      --parse-log [file]     Parse Python/Bash/Git log file/raw"
    "      --run <action> [args]  Run one action non-interactively"
  )

  local total="${#doc[@]}"
  while true; do
    local inner="$TUI_INNER" hline="$TUI_HLINE"
    local max_lines=$(( TERM_ROWS - 7 ))
    if (( max_lines < 6 )); then max_lines=6; fi
    if (( max_lines > total )); then max_lines="$total"; fi
    local max_scroll=$(( total - max_lines ))
    if (( max_scroll < 0 )); then max_scroll=0; fi
    if (( scroll > max_scroll )); then scroll="$max_scroll"; fi

    frame_reset
    frame_line "${C_BORDER}${BOX_TL}${hline}${BOX_TR}${C_RESET}"
    local hdr
    printf -v hdr ' Detailed Help (lines %d-%d/%d)' "$((scroll + 1))" "$((scroll + max_lines))" "$total"
    append_box_line "$inner" "$hdr" " ${C_BOLD}${C_ACCENT}Detailed Help${C_RESET} ${C_MUTED}(lines $((scroll + 1))-$((scroll + max_lines))/${total})${C_RESET}"
    frame_line "${C_BORDER}${BOX_ML}${hline}${BOX_MR}${C_RESET}"

    local idx="$scroll" stop=$(( scroll + max_lines ))
    while (( idx < stop )); do
      trunc_into_ret "${doc[$idx]}" "$inner"
      local txt="$RET_TEXT"
      if [[ "$txt" == "ULTRA-FAST"* || "$txt" == "FREE, OFFLINE"* || "$txt" == "NEW PRODUCTIVITY"* || "$txt" == "PLATFORM NOTES"* || "$txt" == "CLI FLAGS"* ]]; then
        append_box_line "$inner" "$txt" "${C_BOLD}${C_ACCENT}${txt}${C_RESET}"
      else
        append_box_line "$inner" "$txt" "${C_FG}${txt}${C_RESET}"
      fi
      idx=$((idx + 1))
    done

    frame_line "${C_BORDER}${BOX_ML}${hline}${BOX_MR}${C_RESET}"
    append_box_line "$inner" " [j/k ↑↓] Scroll  [PgUp/PgDn] Page  [q/Esc/Ctrl+H] Return" " ${C_ACCENT}[j/k ↑↓]${C_MUTED} Scroll  ${C_ACCENT}[PgUp/PgDn]${C_MUTED} Page  ${C_ACCENT}[q/Esc/Ctrl+H]${C_MUTED} Return${C_RESET}"
    frame_line "${C_BORDER}${BOX_BL}${hline}${BOX_BR}${C_RESET}"
    frame_flush

    IFS= read -rsn1 key || break
    if [[ "$key" == "$ESC" ]]; then
      IFS= read -rsn2 -t 0.01 rest || rest=""
      if [[ "$rest" == "$CTRL_E" ]]; then emergency_exit; fi
      case "$rest" in
        '[A'|'OA') if (( scroll > 0 )); then scroll=$((scroll - 1)); fi ;;
        '[B'|'OB') if (( scroll < max_scroll )); then scroll=$((scroll + 1)); fi ;;
        '[5') IFS= read -rsn1 -t 0.01 _ || true; scroll=$(( scroll - max_lines )); if (( scroll < 0 )); then scroll=0; fi ;;
        '[6') IFS= read -rsn1 -t 0.01 _ || true; scroll=$(( scroll + max_lines )); if (( scroll > max_scroll )); then scroll="$max_scroll"; fi ;;
        '') break ;;
      esac
      continue
    fi
    case "$key" in
      j|J) if (( scroll < max_scroll )); then scroll=$((scroll + 1)); fi ;;
      k|K) if (( scroll > 0 )); then scroll=$((scroll - 1)); fi ;;
      g) scroll=0 ;;
      G) scroll="$max_scroll" ;;
      "$BS"|q|Q|h|H) break ;;
    esac
  done
  NEED_REDRAW=1
}

# ------------------------------------------------------------------------------
# Interactive In-Terminal Theme Editor (Zero-Fork Rendering)
# ------------------------------------------------------------------------------
# Lists editable theme keys, human labels, preset swatch colors, and box styles.
ED_KEYS=("bg" "surface" "border" "fg" "muted" "accent" "ok" "warn" "err" "box_style")
ED_LABELS=("Background" "Selection/Surface" "Borders" "Primary Text" "Muted Text" "Accent / Keys" "Success / Dry-Run" "Warning / Apply" "Error / Blocked" "Box Border Style")
SWATCH_PALETTE=("#1e1e2e" "#282828" "#2e3440" "#0d1117" "#fdf6e3" "#f6f6f4" "#3b4252" "#4c566a" "#eceff4" "#cdd6f4" "#171717" "#88c0d0" "#89b4fa" "#bd93f9" "#268bd2" "#a3be8c" "#a6e3a1" "#b8bb26" "#ebcb8b" "#fabd2f" "#bf616a" "#f38ba8" "#dc322f")
BOX_STYLE_LIST=("rounded" "square" "double" "ascii")

# Reads one theme field (by key name) into RET_TEXT without subshells.
get_ed_val_into_ret() {
  case "$1" in
    bg) RET_TEXT="$T_BG" ;;
    surface) RET_TEXT="$T_SURFACE" ;;
    border) RET_TEXT="$T_BORDER" ;;
    fg) RET_TEXT="$T_FG" ;;
    muted) RET_TEXT="$T_MUTED" ;;
    accent) RET_TEXT="$T_ACCENT" ;;
    ok) RET_TEXT="$T_OK" ;;
    warn) RET_TEXT="$T_WARN" ;;
    err) RET_TEXT="$T_ERR" ;;
    box_style) RET_TEXT="$T_BOX_STYLE" ;;
  esac
}

# Updates one theme field after validating hex color or box style name.
set_ed_val() {
  local key="$1" val="$2"
  case "$key" in
    bg)        if is_hex_color "$val"; then T_BG="$val"; fi ;;
    surface)   if is_hex_color "$val"; then T_SURFACE="$val"; fi ;;
    border)    if is_hex_color "$val"; then T_BORDER="$val"; fi ;;
    fg)        if is_hex_color "$val"; then T_FG="$val"; fi ;;
    muted)     if is_hex_color "$val"; then T_MUTED="$val"; fi ;;
    accent)    if is_hex_color "$val"; then T_ACCENT="$val"; fi ;;
    ok)        if is_hex_color "$val"; then T_OK="$val"; fi ;;
    warn)      if is_hex_color "$val"; then T_WARN="$val"; fi ;;
    err)       if is_hex_color "$val"; then T_ERR="$val"; fi ;;
    box_style)
      case "$val" in
        rounded|square|double|ascii) T_BOX_STYLE="$val" ;;
      esac
      ;;
  esac
}

# Steps left/right through SWATCH_PALETTE or BOX_STYLE_LIST for the selected row.
cycle_ed_val() {
  local key="$1" dir="$2"
  get_ed_val_into_ret "$key"
  local cur="$RET_TEXT"
  if [[ "$key" == "box_style" ]]; then
    local idx=0 i=0
    for s in "${BOX_STYLE_LIST[@]}"; do
      if [[ "$s" == "$cur" ]]; then idx="$i"; fi
      i=$((i + 1))
    done
    idx=$(( (idx + dir + ${#BOX_STYLE_LIST[@]}) % ${#BOX_STYLE_LIST[@]} ))
    T_BOX_STYLE="${BOX_STYLE_LIST[$idx]}"
    return 0
  fi
  local idx=0 i=0
  for c in "${SWATCH_PALETTE[@]}"; do
    if [[ "$c" == "$cur" ]]; then idx="$i"; fi
    i=$((i + 1))
  done
  idx=$(( (idx + dir + ${#SWATCH_PALETTE[@]}) % ${#SWATCH_PALETTE[@]} ))
  set_ed_val "$key" "${SWATCH_PALETTE[$idx]}"
}

# Full-screen editor (opened with 'e' or --edit-theme) to tweak colors,
# preview swatches live, load presets, and save safely via save_theme_file().
run_theme_editor() {
  local -a presets=()
  local t
  while IFS= read -r t; do presets+=("$t"); done < <(list_themes)
  local preset_idx=0 i=0
  for t in "${presets[@]}"; do
    if [[ "$t" == "$THEME_NAME" ]]; then preset_idx="$i"; fi
    i=$((i + 1))
  done

  local sel=0 msg="Use [Enter] to type hex, [←/→] to cycle, [p] preset, [s] save." msg_kind="info"
  local key rest

  while true; do
    init_colors
    local inner="$TUI_INNER" hline="$TUI_HLINE"

    frame_reset
    frame_line "${C_BORDER}${BOX_TL}${hline}${BOX_TR}${C_RESET}"
    append_box_line "$inner" " Theme Editor — ${THEME_NAME}  (safe key=value format)" " ${C_BOLD}${C_ACCENT}Theme Editor${C_RESET} ${C_MUTED}— ${THEME_NAME}  (safe key=value format)${C_RESET}"
    frame_line "${C_BORDER}${BOX_ML}${hline}${BOX_MR}${C_RESET}"

    i=0
    while (( i < ${#ED_KEYS[@]} )); do
      local k="${ED_KEYS[$i]}" lbl="${ED_LABELS[$i]}"
      get_ed_val_into_ret "$k"
      local val="$RET_TEXT"
      local pfx="  "
      if (( i == sel )); then pfx="> "; fi

      local lpad=$(( 20 - ${#lbl} ))
      if (( lpad < 0 )); then lpad=0; fi
      local vpad=$(( 10 - ${#val} ))
      if (( vpad < 0 )); then vpad=0; fi

      local swatch_plain="[##]" swatch_styled="${C_MUTED}[--]${C_RESET}"
      if [[ "$k" == "box_style" ]]; then
        swatch_plain="[${BOX_TL}${BOX_H}]"
        swatch_styled="${C_ACCENT}[${BOX_TL}${BOX_H}]${C_RESET}"
      elif [[ "$NO_COLOR_FLAG" -eq 0 && -z "${NO_COLOR:-}" && -t 1 ]]; then
        hex_to_ansi_into_ret 48 "$val"
        swatch_styled="${RET_TEXT}    ${C_RESET}"
      fi

      local row_plain=" ${pfx}${lbl}${SPACES_BUF:0:lpad}  ${val}${SPACES_BUF:0:vpad}  ${swatch_plain} "
      local row_styled
      if (( i == sel )); then
        row_styled="${C_SEL_BG}${C_BOLD}${C_ACCENT} ${pfx}${lbl}${SPACES_BUF:0:lpad}  ${val}${SPACES_BUF:0:vpad}  ${C_RESET}${swatch_styled} "
      else
        row_styled=" ${C_FG}${pfx}${lbl}${SPACES_BUF:0:lpad}  ${C_MUTED}${val}${SPACES_BUF:0:vpad}  ${C_RESET}${swatch_styled} "
      fi
      append_box_line "$inner" "$row_plain" "$row_styled"
      i=$((i + 1))
    done

    frame_line "${C_BORDER}${BOX_ML}${hline}${BOX_MR}${C_RESET}"
    append_box_line "$inner" " Sample: [ok] Clean   [warn] Dry-Run   [err] Blocked" " Sample: ${C_OK}[ok] Clean${C_RESET}   ${C_WARN}[warn] Dry-Run${C_RESET}   ${C_ERR}[err] Blocked${C_RESET}"
    frame_line "${C_BORDER}${BOX_ML}${hline}${BOX_MR}${C_RESET}"
    append_box_line "$inner" " [↑↓] Row  [←→] Cycle  [Enter] Edit  [p] Preset  [s] Save  [q] Done" " ${C_ACCENT}[↑↓]${C_MUTED} Row  ${C_ACCENT}[←→]${C_MUTED} Cycle  ${C_ACCENT}[Enter]${C_MUTED} Edit  ${C_ACCENT}[p]${C_MUTED} Preset  ${C_ACCENT}[s]${C_MUTED} Save  ${C_ACCENT}[q]${C_MUTED} Done${C_RESET}"
    frame_line "${C_BORDER}${BOX_BL}${hline}${BOX_BR}${C_RESET}"

    local mc="$C_ACCENT"
    if [[ "$msg_kind" == "ok" ]]; then mc="$C_OK"; fi
    if [[ "$msg_kind" == "warn" ]]; then mc="$C_WARN"; fi
    if [[ "$msg_kind" == "err" ]]; then mc="$C_ERR"; fi
    frame_line " ${mc}${msg}${C_RESET}"
    frame_flush

    IFS= read -rsn1 key || break
    if [[ "$key" == "$ESC" ]]; then
      IFS= read -rsn2 -t 0.01 rest || rest=""
      if [[ "$rest" == "$CTRL_E" ]]; then emergency_exit; fi
      case "$rest" in
        '[A'|'OA') if (( sel > 0 )); then sel=$((sel - 1)); else sel=$(( ${#ED_KEYS[@]} - 1 )); fi ;;
        '[B'|'OB') if (( sel < ${#ED_KEYS[@]} - 1 )); then sel=$((sel + 1)); else sel=0; fi ;;
        '[C'|'OC') cycle_ed_val "${ED_KEYS[$sel]}" 1 ;;
        '[D'|'OD') cycle_ed_val "${ED_KEYS[$sel]}" -1 ;;
        '') break ;;
      esac
      continue
    fi
    case "$key" in
      k|K) if (( sel > 0 )); then sel=$((sel - 1)); else sel=$(( ${#ED_KEYS[@]} - 1 )); fi ;;
      j|J) if (( sel < ${#ED_KEYS[@]} - 1 )); then sel=$((sel + 1)); else sel=0; fi ;;
      h|H|'[') cycle_ed_val "${ED_KEYS[$sel]}" -1 ;;
      l|L|']') cycle_ed_val "${ED_KEYS[$sel]}" 1 ;;
      p|P)
        preset_idx=$(( (preset_idx + 1) % ${#presets[@]} ))
        load_builtin_theme "${presets[$preset_idx]}"
        msg="Loaded preset: ${THEME_NAME}"; msg_kind="ok"
        ;;
      r|R)
        load_builtin_theme "${presets[$preset_idx]}"
        msg="Reset to ${THEME_NAME}."; msg_kind="info"
        ;;
      s|S)
        printf '\033[?25h'
        stty echo icanon 2>/dev/null || true
        printf '\nSave theme name (a-z, 0-9, -, _) [%s]: ' "$THEME_NAME"
        local save_name=""
        IFS= read -r save_name || save_name=""
        stty -echo -icanon min 1 time 0 2>/dev/null || true
        printf '\033[?25l'
        if [[ -z "$save_name" ]]; then save_name="$THEME_NAME"; fi
        local saved_path=""
        if saved_path="$(save_theme_file "$save_name")"; then
          msg="Saved theme to ${saved_path}"; msg_kind="ok"
        else
          msg="Invalid theme name (use 1-32 chars: a-z, 0-9, -, _)."; msg_kind="err"
        fi
        ;;
      '')
        local k="${ED_KEYS[$sel]}"
        if [[ "$k" == "box_style" ]]; then
          cycle_ed_val "$k" 1
          msg="Box style set to ${T_BOX_STYLE}"; msg_kind="ok"
        else
          printf '\033[?25h'
          stty echo icanon 2>/dev/null || true
          printf '\nEnter hex color for %s (e.g. #88c0d0): ' "${ED_LABELS[$sel]}"
          local new_val=""
          IFS= read -r new_val || new_val=""
          stty -echo -icanon min 1 time 0 2>/dev/null || true
          printf '\033[?25l'
          if is_hex_color "$new_val"; then
            set_ed_val "$k" "$new_val"
            msg="Updated ${k} = ${new_val}"; msg_kind="ok"
          else
            msg="Rejected invalid hex color: ${new_val} (expected #RRGGBB)"; msg_kind="err"
          fi
        fi
        ;;
      "$BS") show_detailed_help_screen ;;
      q|Q) break ;;
    esac
  done
  init_colors
  NEED_REDRAW=1
}

# ------------------------------------------------------------------------------
# Main Interactive TUI Loop (Instant <1ms Differential Scrolling)
# ------------------------------------------------------------------------------
# Main event loop for the default Bash TUI.
# Switches to alt screen, handles keys (scroll, filter, queue, help, editor, run),
# and relies on cleanup() trap to restore the terminal on exit.
run_tui() {
  if [[ ! -t 0 || ! -t 1 ]]; then
    die "Interactive TUI requires a terminal (use --run <action> in non-interactive mode)."
  fi

  refresh_term_size
  local plat plat_label
  plat="$(detect_platform)"
  plat_label="$(detect_platform_label "$plat")"

  local -a themes_list=()
  local t
  while IFS= read -r t; do themes_list+=("$t"); done < <(list_themes)
  local theme_idx=0 i=0
  for t in "${themes_list[@]}"; do
    if [[ "$t" == "$THEME_NAME" ]]; then theme_idx="$i"; fi
    i=$((i + 1))
  done

  init_queue_flags
  rebuild_filter

  STTY_SAVED="$(stty -g)"
  stty -echo -icanon min 1 time 0 2>/dev/null || true
  printf '\033[?1049h\033[?25l'
  IN_ALT_SCREEN=1
  CURSOR_HIDDEN=1

  local selected=0
  local scroll_offset=0
  local key rest
  local in_quick_help=0
  local in_filter_mode=0
  local last_drawn_sel=-1
  local last_drawn_scroll=-1
  NEED_REDRAW=1

  while true; do
    local total="${#FILTERED_INDICES[@]}"
    if (( total == 0 )); then
      selected=0
      scroll_offset=0
    else
      if (( selected >= total )); then selected=$((total - 1)); fi
      if (( selected < 0 )); then selected=0; fi
    fi

    local max_visible=$(( TERM_ROWS - 8 ))
    if (( max_visible < 5 )); then max_visible=5; fi
    if (( selected < scroll_offset )); then
      scroll_offset="$selected"
      NEED_REDRAW=1
    elif (( selected >= scroll_offset + max_visible )); then
      scroll_offset=$(( selected - max_visible + 1 ))
      NEED_REDRAW=1
    fi

    if [[ "$NEED_REDRAW" -eq 1 ]]; then
      if [[ "$in_quick_help" -eq 1 ]]; then
        draw_quick_help
      else
        draw_tui "$selected" "$scroll_offset" "$plat_label"
        last_drawn_sel="$selected"
        last_drawn_scroll="$scroll_offset"
      fi
      NEED_REDRAW=0
    elif [[ "$in_quick_help" -eq 0 && "$scroll_offset" -eq "$last_drawn_scroll" && "$selected" -ne "$last_drawn_sel" && "$last_drawn_sel" -ge 0 && "$total" -gt 0 ]]; then
      # Instant 2-row differential update! Zero full repaint!
      draw_tui_row_diff "$last_drawn_sel" "$selected" "$scroll_offset"
      last_drawn_sel="$selected"
    fi

    # Blocking read (0% CPU idle, interrupted instantly by keypress or SIGWINCH)
    if ! IFS= read -rsn1 key; then
      continue
    fi

    # Live filter input mode ('/')
    if [[ "$in_filter_mode" -eq 1 ]]; then
      if [[ "$key" == "$ESC" ]]; then
        IFS= read -rsn2 -t 0.01 rest || rest=""
        if [[ "$rest" == "$CTRL_E" ]]; then emergency_exit; fi
        FILTER_QUERY=""
        in_filter_mode=0
        rebuild_filter
        selected=0; scroll_offset=0
        NEED_REDRAW=1
      elif [[ "$key" == "" ]]; then
        in_filter_mode=0
        NEED_REDRAW=1
      elif [[ "$key" == "$DEL" || "$key" == "$BS" ]]; then
        if (( ${#FILTER_QUERY} > 0 )); then
          FILTER_QUERY="${FILTER_QUERY:0:$(( ${#FILTER_QUERY} - 1 ))}"
          rebuild_filter
          selected=0; scroll_offset=0
          NEED_REDRAW=1
        fi
      else
        FILTER_QUERY+="$key"
        rebuild_filter
        selected=0; scroll_offset=0
        NEED_REDRAW=1
      fi
      continue
    fi

    if [[ "$key" == "$ESC" ]]; then
      IFS= read -rsn2 -t 0.01 rest || rest=""
      if [[ "$rest" == "$CTRL_E" ]]; then emergency_exit; fi
      if [[ "$in_quick_help" -eq 1 ]]; then
        in_quick_help=0
        NEED_REDRAW=1
        continue
      fi
      case "$rest" in
        '[A'|'OA')
          if (( total > 0 )); then
            if (( selected > 0 )); then selected=$((selected - 1)); else selected=$((total - 1)); fi
          fi
          ;;
        '[B'|'OB')
          if (( total > 0 )); then
            if (( selected < total - 1 )); then selected=$((selected + 1)); else selected=0; fi
          fi
          ;;
        '[5')
          IFS= read -rsn1 -t 0.01 _ || true
          selected=$(( selected - max_visible ))
          if (( selected < 0 )); then selected=0; fi
          ;;
        '[6')
          IFS= read -rsn1 -t 0.01 _ || true
          selected=$(( selected + max_visible ))
          if (( total > 0 && selected >= total )); then selected=$((total - 1)); fi
          ;;
        '')
          if [[ -n "$FILTER_QUERY" ]]; then
            FILTER_QUERY=""
            rebuild_filter
            selected=0; scroll_offset=0
            NEED_REDRAW=1
          else
            break
          fi
          ;;
      esac
      continue
    fi

    if [[ "$key" == "$BS" ]]; then
      in_quick_help=0
      show_detailed_help_screen
      continue
    fi

    if [[ "$in_quick_help" -eq 1 ]]; then
      case "$key" in
        h|H|'?'|q|Q)
          in_quick_help=0
          NEED_REDRAW=1
          ;;
      esac
      continue
    fi

    case "$key" in
      k|K)
        if (( total > 0 )); then
          if (( selected > 0 )); then selected=$((selected - 1)); else selected=$((total - 1)); fi
        fi
        ;;
      j|J)
        if (( total > 0 )); then
          if (( selected < total - 1 )); then selected=$((selected + 1)); else selected=0; fi
        fi
        ;;
      g)
        selected=0
        ;;
      G)
        if (( total > 0 )); then selected=$((total - 1)); fi
        ;;
      '/')
        in_filter_mode=1
        TUI_STATUS_MSG="Typing filter (Enter keep, Esc clear)..."
        TUI_STATUS_KIND="info"
        NEED_REDRAW=1
        ;;
      ' ')
        if (( total > 0 )); then
          local real_idx="${FILTERED_INDICES[$selected]}"
          if [[ "${QUEUED_FLAGS[$real_idx]}" -eq 1 ]]; then
            QUEUED_FLAGS[$real_idx]=0
          else
            QUEUED_FLAGS[$real_idx]=1
          fi
          NEED_REDRAW=1
        fi
        ;;
      b|B)
        count_queued
        if (( RET_TEXT > 0 )); then
          printf '\033[?25h\033[?1049l'
          IN_ALT_SCREEN=0; CURSOR_HIDDEN=0
          stty "$STTY_SAVED" 2>/dev/null || true
          printf '%sRunning %d queued batch action(s)...%s\n\n' "$C_ACCENT" "$RET_TEXT" "$C_RESET"
          local qi=0
          while (( qi < ${#QUEUED_FLAGS[@]} )); do
            if [[ "${QUEUED_FLAGS[$qi]}" -eq 1 ]]; then
              printf '%s--- %s ---%s\n' "$C_BOLD" "${MENU_LABELS[$qi]}" "$C_RESET"
              run_action_by_id "${MENU_IDS[$qi]}" || true
              printf '\n'
              QUEUED_FLAGS[$qi]=0
            fi
            qi=$((qi + 1))
          done
          printf 'Press Enter to return to %s...' "$CLCLEANER_NAME"
          IFS= read -r _ || true
          stty -echo -icanon min 1 time 0 2>/dev/null || true
          printf '\033[?1049h\033[?25l'
          IN_ALT_SCREEN=1; CURSOR_HIDDEN=1
          TUI_STATUS_MSG="Batch queue completed."
          TUI_STATUS_KIND="ok"
          NEED_REDRAW=1
        else
          TUI_STATUS_MSG="Queue is empty. Press Space on items to queue (*)."
          TUI_STATUS_KIND="warn"
          NEED_REDRAW=1
        fi
        ;;
      d|D)
        if [[ "$DRY_RUN" -eq 1 ]]; then
          DRY_RUN=0
          TUI_STATUS_MSG="Mode: APPLY (still asks [y/N] confirmation)."
          TUI_STATUS_KIND="warn"
        else
          DRY_RUN=1
          TUI_STATUS_MSG="Mode: DRY-RUN (safe read-only preview)."
          TUI_STATUS_KIND="ok"
        fi
        NEED_REDRAW=1
        ;;
      t|T)
        theme_idx=$(( (theme_idx + 1) % ${#themes_list[@]} ))
        load_builtin_theme "${themes_list[$theme_idx]}"
        init_colors
        TUI_STATUS_MSG="Theme: ${THEME_NAME}."
        TUI_STATUS_KIND="info"
        NEED_REDRAW=1
        ;;
      e|E)
        run_theme_editor
        TUI_STATUS_MSG="Theme editor closed (active: ${THEME_NAME})."
        TUI_STATUS_KIND="ok"
        NEED_REDRAW=1
        ;;
      x|X)
        printf '\033[?25h\033[?1049l'
        IN_ALT_SCREEN=0; CURSOR_HIDDEN=0
        stty "$STTY_SAVED" 2>/dev/null || true
        printf '%sclCLEANER Error Fixer%s (offline, zero-eval)\n\n' "$C_ACCENT" "$C_RESET"
        action_error_fixer || true
        printf '\nPress Enter to return to %s...' "$CLCLEANER_NAME"
        IFS= read -r _ || true
        stty -echo -icanon min 1 time 0 2>/dev/null || true
        printf '\033[?1049h\033[?25l'
        IN_ALT_SCREEN=1; CURSOR_HIDDEN=1
        NEED_REDRAW=1
        ;;
      l|L)
        printf '\033[?25h\033[?1049l'
        IN_ALT_SCREEN=0; CURSOR_HIDDEN=0
        stty "$STTY_SAVED" 2>/dev/null || true
        printf '%sclCLEANER Log Parser%s (Python, Bash & Git)\n\n' "$C_ACCENT" "$C_RESET"
        action_log_parser || true
        printf '\nPress Enter to return to %s...' "$CLCLEANER_NAME"
        IFS= read -r _ || true
        stty -echo -icanon min 1 time 0 2>/dev/null || true
        printf '\033[?1049h\033[?25l'
        IN_ALT_SCREEN=1; CURSOR_HIDDEN=1
        NEED_REDRAW=1
        ;;
      f|F)
        if run_file_picker "any" "clCLEANER File Manager" "."; then
          local picked="$PICKED_PATH"
          printf '\033[?25h\033[?1049l'
          IN_ALT_SCREEN=0; CURSOR_HIDDEN=0
          stty "$STTY_SAVED" 2>/dev/null || true
          printf '%sSelected:%s %s\n\n' "$C_ACCENT" "$C_RESET" "$picked"
          if [[ -f "$picked" ]]; then
            printf '  1) Parse with Log Parser\n'
            printf '  2) Extract safely (safe-extract)\n'
            printf '  3) Move to safe trash (safe-trash)\n'
            printf '  4) Check CRLF endings (fix-crlf)\n'
            printf '  5) Cancel\n'
            printf 'Choice [1-5]: '
            local fch=""
            IFS= read -r fch || fch="5"
            printf '\n'
            case "$fch" in
              1) action_log_parser "$picked" || true ;;
              2) action_safe_extract "$picked" || true ;;
              3) action_safe_trash "$picked" || true ;;
              4) action_fix_crlf "$picked" || true ;;
              *) info "Cancelled." ;;
            esac
          elif [[ -d "$picked" ]]; then
            printf '  1) Disk usage\n'
            printf '  2) Find largest files\n'
            printf '  3) Fix CRLF in folder\n'
            printf '  4) Move to safe trash\n'
            printf '  5) Cancel\n'
            printf 'Choice [1-5]: '
            local dch=""
            IFS= read -r dch || dch="5"
            printf '\n'
            case "$dch" in
              1) action_disk_usage "$picked" || true ;;
              2) action_find_large_files "$picked" || true ;;
              3) action_fix_crlf "$picked" || true ;;
              4) action_safe_trash "$picked" || true ;;
              *) info "Cancelled." ;;
            esac
          fi
          printf '\nPress Enter to return to %s...' "$CLCLEANER_NAME"
          IFS= read -r _ || true
          stty -echo -icanon min 1 time 0 2>/dev/null || true
          printf '\033[?1049h\033[?25l'
          IN_ALT_SCREEN=1; CURSOR_HIDDEN=1
        fi
        NEED_REDRAW=1
        ;;
      h|H|'?')
        in_quick_help=1
        NEED_REDRAW=1
        ;;
      q|Q)
        break
        ;;
      '')
        if (( total > 0 )); then
          local run_idx="${FILTERED_INDICES[$selected]}"
          local run_id="${MENU_IDS[$run_idx]}"
          local -a extra_args=()
          if [[ "$run_id" == "safe-extract" ]]; then
            if run_file_picker "file" "Select archive to extract" "."; then
              extra_args+=("$PICKED_PATH")
            else
              TUI_STATUS_MSG="Cancelled archive selection."
              TUI_STATUS_KIND="info"
              NEED_REDRAW=1
              continue
            fi
          elif [[ "$run_id" == "safe-trash" ]]; then
            if run_file_picker "any" "Select file or folder for safe trash" "."; then
              extra_args+=("$PICKED_PATH")
            else
              TUI_STATUS_MSG="Cancelled trash selection."
              TUI_STATUS_KIND="info"
              NEED_REDRAW=1
              continue
            fi
          fi
          printf '\033[?25h\033[?1049l'
          IN_ALT_SCREEN=0; CURSOR_HIDDEN=0
          stty "$STTY_SAVED" 2>/dev/null || true
          printf '%sRunning:%s %s\n\n' "$C_ACCENT" "$C_RESET" "${MENU_LABELS[$run_idx]}"
          run_action_by_id "$run_id" "${extra_args[@]+"${extra_args[@]}"}" || true
          printf '\nPress Enter to return to %s...' "$CLCLEANER_NAME"
          IFS= read -r _ || true
          stty -echo -icanon min 1 time 0 2>/dev/null || true
          printf '\033[?1049h\033[?25l'
          IN_ALT_SCREEN=1; CURSOR_HIDDEN=1
          NEED_REDRAW=1
        fi
        ;;
    esac
  done
}

# ------------------------------------------------------------------------------
# CLI Argument Parsing
# ------------------------------------------------------------------------------
# Prints CLI flags and TUI shortcut summary (used by -h / --help).
usage() {
  cat <<'EOF'
clCLEANER — Ultra-fast, free, offline, safe CLI repair toolkit & TUI

Usage:
  clcleaner [options]
  clcleaner --edit-theme [name]
  clcleaner --run <action> [args...]

Options:
  -h, --help                Show this help message and exit
  -v, --version             Print version and exit
  -t, --theme <name|file>   Load a built-in theme name or safe .conf theme file
      --edit-theme [name]   Open the interactive terminal theme editor
      --list-themes         List built-in themes and exit
      --export-theme <name> Print a theme file in safe key=value format
      --dry-run             Preview changes without modifying files (default)
      --apply               Allow mutating actions (still asks confirmation)
      --online              Opt-in DNS lookup in net-diag (offline by default)
      --no-color            Disable ANSI colors
      --ascii               Use ASCII-only borders for legacy terminals
      --platform <os>       Override detection (linux | windows | termux)
      --tui <mode>          Frontend: bash (default) | python | auto
      --fix-error [text]    Run Built-in Error Fixer on an error message
      --parse-log [file]    Parse Python, Bash & Git logs (file, text, or stdin)
      --run <action>        Run a single action non-interactively

TUI Keybindings:
  j/k or Arrows  Instant move   g/G/PgUp/PgDn Jump     /       Live filter
  Space          Queue batch    b             Run batch Enter  Run item
  t              Cycle theme    d             Mode      e      Theme editor
  x              Error fixer    l             Log parse f      File manager
  h / ?          Quick help     ^H            Detailed Reference
EOF
}

# Reads all command-line flags and fills global settings before main() decides what to launch.
parse_args() {
  while (( $# > 0 )); do
    case "$1" in
      -h|--help)
        usage
        exit 0
        ;;
      -v|--version)
        printf '%s %s\n' "$CLCLEANER_NAME" "$CLCLEANER_VERSION"
        exit 0
        ;;
      --list-themes)
        list_themes
        exit 0
        ;;
      --export-theme)
        shift
        (( $# > 0 )) || die "--export-theme requires a theme name"
        export_theme_conf "$1"
        exit 0
        ;;
      --edit-theme)
        EDIT_THEME_FLAG=1
        if (( $# > 1 )) && [[ "${2}" != -* ]]; then
          shift
          EDIT_THEME_INIT="$1"
        fi
        ;;
      -t|--theme)
        shift
        (( $# > 0 )) || die "--theme requires a name or file path"
        if load_builtin_theme "$1"; then
          THEME_FILE=""
        else
          THEME_FILE="$1"
        fi
        ;;
      --dry-run)
        DRY_RUN=1
        ;;
      --apply)
        DRY_RUN=0
        ;;
      --online)
        ONLINE_CHECK=1
        ;;
      --no-color)
        NO_COLOR_FLAG=1
        ;;
      --ascii)
        ASCII_MODE=1
        ;;
      --platform)
        shift
        (( $# > 0 )) || die "--platform requires linux, windows, or termux"
        FORCE_PLATFORM="$1"
        ;;
      --tui)
        shift
        (( $# > 0 )) || die "--tui requires bash, python, or auto"
        case "$1" in
          bash|python|auto) TUI_MODE="$1" ;;
          *) die "Invalid --tui mode: $1 (expected bash, python, or auto)" ;;
        esac
        ;;
      --tui=*)
        case "${1#--tui=}" in
          bash|python|auto) TUI_MODE="${1#--tui=}" ;;
          *) die "Invalid --tui mode: ${1#--tui=} (expected bash, python, or auto)" ;;
        esac
        ;;
      --fix-error)
        FIX_ERROR_FLAG=1
        if (( $# > 1 )) && [[ "${2}" != -* ]]; then
          shift
          FIX_ERROR_TEXT="$1"
        fi
        ;;
      --parse-log)
        PARSE_LOG_FLAG=1
        if (( $# > 1 )) && [[ "${2}" != -* ]]; then
          shift
          PARSE_LOG_TARGET="$1"
        fi
        ;;
      --run)
        shift
        (( $# > 0 )) || die "--run requires an action id"
        RUN_ACTION="$1"
        shift
        RUN_ARGS=("$@")
        return 0
        ;;
      --)
        shift
        break
        ;;
      *)
        die "Unknown option: $1 (try --help)"
        ;;
    esac
    shift
  done
}

# Entry point: parses flags, loads theme & colors, then launches either the Theme Editor,
# a single --run action, the optional Python Textual UI, or the default Bash TUI.
main() {
  parse_args "$@"

  if [[ -n "$EDIT_THEME_INIT" ]]; then
    if ! load_builtin_theme "$EDIT_THEME_INIT"; then
      load_theme_file "$EDIT_THEME_INIT" || true
    fi
  elif [[ -n "$THEME_FILE" ]]; then
    load_theme_file "$THEME_FILE" || true
  fi

  init_colors

  if [[ "$EDIT_THEME_FLAG" -eq 1 ]]; then
    if [[ ! -t 0 || ! -t 1 ]]; then
      die "--edit-theme requires an interactive terminal."
    fi
    refresh_term_size
    STTY_SAVED="$(stty -g)"
    stty -echo -icanon min 1 time 0 2>/dev/null || true
    printf '\033[?1049h\033[?25l'
    IN_ALT_SCREEN=1
    CURSOR_HIDDEN=1
    run_theme_editor
    return 0
  fi

  if [[ "$FIX_ERROR_FLAG" -eq 1 ]]; then
    if [[ -n "$FIX_ERROR_TEXT" ]]; then
      action_error_fixer "$FIX_ERROR_TEXT"
    else
      action_error_fixer
    fi
    return $?
  fi

  if [[ "$PARSE_LOG_FLAG" -eq 1 ]]; then
    if [[ -n "$PARSE_LOG_TARGET" ]]; then
      action_log_parser "$PARSE_LOG_TARGET"
    else
      action_log_parser
    fi
    return $?
  fi

  if [[ -n "$RUN_ACTION" ]]; then
    run_action_by_id "$RUN_ACTION" "${RUN_ARGS[@]+"${RUN_ARGS[@]}"}"
    return $?
  fi

  # Optional Python Textual UI handoff when requested (prefers isolated venv, then python3)
  if [[ "${TUI_MODE:-bash}" == "python" || "${TUI_MODE:-bash}" == "auto" ]]; then
    local self_dir py_ui py_bin="" venv_base
    self_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
    py_ui="${self_dir}/clcleaner_ui.py"
    venv_base="${XDG_DATA_HOME:-${HOME}/.local/share}/clcleaner/venv"
    if [[ -x "${venv_base}/bin/python" ]]; then
      py_bin="${venv_base}/bin/python"
    elif [[ -x "${venv_base}/Scripts/python.exe" ]]; then
      py_bin="${venv_base}/Scripts/python.exe"
    elif has_cmd python3; then
      py_bin="$(command -v python3)"
    fi
    if [[ -f "$py_ui" && -n "$py_bin" ]] && "$py_bin" "$py_ui" --check-textual >/dev/null 2>&1; then
      local -a ui_args=()
      if [[ "$DRY_RUN" -eq 0 ]]; then ui_args+=(--apply); fi
      if [[ -n "$THEME_FILE" ]]; then ui_args+=(--theme "$THEME_FILE"); else ui_args+=(--theme "$THEME_NAME"); fi
      CLCLEANER_SCRIPT="${self_dir}/clcleaner.sh" exec "$py_bin" "$py_ui" "${ui_args[@]+"${ui_args[@]}"}"
    elif [[ "${TUI_MODE:-bash}" == "python" ]]; then
      warn "Python Textual UI not installed — launching default Bash TUI."
    fi
  fi

  run_tui
}

# Start execution (tests/smoke.sh strips this line when sourcing helper functions).
main "$@"
