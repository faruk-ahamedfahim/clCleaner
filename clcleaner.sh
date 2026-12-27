#!/usr/bin/env bash
# ==============================================================================
# clCLEANER — Ultra-Fast, Free, Offline, Safe Cross-Platform CLI & TUI Toolkit
# Platforms : Linux, Windows (Git Bash / MSYS2 / WSL / Cygwin), Termux (Android)
# License   : MIT (100% Free & Open Source, Zero Telemetry, Offline-First)
# Speed     : Zero-fork buffered renderer + 2-row differential ANSI redraw
# Safety    : set -euo pipefail, zero eval, zero untrusted source, dry-run first
# ==============================================================================

set -euo pipefail
IFS=$'\n\t'

readonly CLCLEANER_VERSION="2.1.0"
readonly CLCLEANER_NAME="clCLEANER"
readonly CLCLEANER_BIN="clcleaner"

# ------------------------------------------------------------------------------
# Runtime Defaults (safe, offline, non-destructive)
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
DEL=$'\177'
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

rebuild_hline() {
  local h="$BOX_H"
  while (( ${#h} < TUI_INNER )); do
    h="${h}${h}"
  done
  TUI_HLINE="${h:0:TUI_INNER}"
}

handle_winch() {
  refresh_term_size
  NEED_REDRAW=1
}

trap cleanup EXIT INT TERM HUP
trap handle_winch WINCH

ensure_tmp_dir() {
  if [[ -z "$TMP_DIR" || ! -d "$TMP_DIR" ]]; then
    TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/clcleaner.XXXXXX")"
    chmod 700 -- "$TMP_DIR"
  fi
}

themes_config_dir() {
  printf '%s/clcleaner/themes' "${XDG_CONFIG_HOME:-${HOME}/.config}"
}

# ------------------------------------------------------------------------------
# Safe Utility Helpers
# ------------------------------------------------------------------------------
has_cmd() {
  command -v "$1" >/dev/null 2>&1
}

die() {
  printf '%s: error: %s\n' "$CLCLEANER_NAME" "$*" >&2
  exit 1
}

warn() {
  printf '%s[warn]%s %s\n' "$C_WARN" "$C_RESET" "$*" >&2
}

info() {
  printf '%s[info]%s %s\n' "$C_ACCENT" "$C_RESET" "$*"
}

ok() {
  printf '%s[ok]%s %s\n' "$C_OK" "$C_RESET" "$*"
}

err_msg() {
  printf '%s[err]%s %s\n' "$C_ERR" "$C_RESET" "$*" >&2
}

is_hex_color() {
  [[ "$1" =~ ^#[0-9a-fA-F]{6}$ ]]
}

is_safe_theme_slug() {
  [[ "$1" =~ ^[a-z0-9][a-z0-9_-]{0,31}$ ]]
}

is_port() {
  local p="$1"
  [[ "$p" =~ ^[0-9]+$ ]] && (( p >= 1 && p <= 65535 ))
}

safe_dir_arg() {
  local d="${1:-.}"
  if [[ ! -d "$d" ]]; then
    err_msg "Directory does not exist: $d"
    return 1
  fi
  printf '%s' "$d"
}

# Zero-fork truncation storing result directly in RET_TEXT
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

# Zero-fork ANSI converter storing sequence in RET_TEXT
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
# ------------------------------------------------------------------------------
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

export_theme_conf() {
  local name="$1"
  load_builtin_theme "$name" || die "Unknown theme: $name"
  format_current_theme_conf
}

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

# 1. Convert Windows / POSIX paths purely via Bash parameter expansion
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

# 2. Audit PATH accurately (catches leading, middle, AND trailing empty entries)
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

# 3. Safely detect & convert CRLF line endings to LF
action_fix_crlf() {
  local target_dir="${1:-.}"
  target_dir="$(safe_dir_arg "$target_dir")" || return 1

  local found=0 fixed=0
  local file
  while IFS= read -r -d '' file; do
    if [[ ! -s "$file" ]]; then continue; fi
    if ! grep -Iq . -- "$file" 2>/dev/null; then continue; fi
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
    -o -type f ! -type l -print0 2>/dev/null)

  if [[ "$found" -eq 0 ]]; then
    ok "No CRLF text files found in $target_dir."
  elif [[ "$DRY_RUN" -eq 1 ]]; then
    info "Found $found file(s) with CRLF endings. Re-run with --apply to convert."
  else
    ok "Converted $fixed file(s) from CRLF to LF."
  fi
}

# 4. Repair ~/.ssh permissions safely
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
  done < <(find "$ssh_dir" -maxdepth 1 -type f ! -type l -print0 2>/dev/null)

  if [[ "$changes" -eq 0 ]]; then
    ok "SSH permissions are already properly hardened."
  elif [[ "$DRY_RUN" -eq 1 ]]; then
    info "$changes permission change(s) planned. Re-run with --apply to enforce."
  else
    ok "Applied $changes SSH permission fix(es)."
  fi
}

# 5. Inspect process listening on a validated TCP port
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
}

# 6. Cross-platform Git defaults check & safe apply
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

# 7. Package manager cache inspector & cleaner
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

# 8. Safe Disk Usage Analyzer
action_disk_usage() {
  local target_dir="${1:-.}"
  target_dir="$(safe_dir_arg "$target_dir")" || return 1
  info "Top entries by size in $target_dir:"
  if has_cmd du && has_cmd sort; then
    du -xhd1 -- "$target_dir" 2>/dev/null | sort -hr | head -n 12 || true
  else
    warn "Required utilities (du/sort) not available."
  fi
}

# 9. Normalize filenames safely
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
      mv -n -- "$path" "$dest"
      renamed=$((renamed + 1))
      printf '  [renamed] %s -> %s\n' "$base" "$clean"
    fi
  done < <(find "$target_dir" -maxdepth 1 -type f ! -type l -print0 2>/dev/null)

  if [[ "$count" -eq 0 ]]; then
    ok "All top-level filenames in $target_dir are already clean."
  elif [[ "$DRY_RUN" -eq 1 ]]; then
    info "$count file(s) would be renamed. Re-run with --apply to rename."
  else
    ok "Renamed $renamed file(s)."
  fi
}

# 10. Termux Environment Doctor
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

# 11. Termux Shebang Fixer
action_termux_fix_shebangs() {
  local target_dir="${1:-.}"
  target_dir="$(safe_dir_arg "$target_dir")" || return 1

  local found=0 file first_line
  while IFS= read -r -d '' file; do
    IFS= read -r first_line < "$file" || continue
    case "$first_line" in
      '#!/bin/bash'|'#!/bin/sh'|'#!/usr/bin/env bash'|'#!/usr/bin/python3')
        found=$((found + 1))
        if [[ "$DRY_RUN" -eq 1 ]]; then
          printf '  [hardcoded shebang] %s (%s)\n' "$file" "$first_line"
        elif has_cmd termux-fix-shebang; then
          termux-fix-shebang "$file"
          printf '  [fixed] %s\n' "$file"
        fi
        ;;
    esac
  done < <(find "$target_dir" -maxdepth 3 -type f ! -type l -print0 2>/dev/null)

  if [[ "$found" -eq 0 ]]; then
    ok "No hardcoded POSIX shebangs found."
  elif ! has_cmd termux-fix-shebang; then
    warn "Found $found script(s). On Termux, run: pkg install termux-tools"
  elif [[ "$DRY_RUN" -eq 1 ]]; then
    info "Found $found script(s). Re-run with --apply to invoke termux-fix-shebang."
  fi
}

# 12. Safe Trash (reversible alternative to rm -rf)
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
  if [[ "$check_target" != "/" ]]; then
    check_target="${check_target%/}"
  fi
  case "$check_target" in
    /|/bin|/boot|/dev|/etc|/home|/lib|/lib64|/proc|/root|/run|/sbin|/sys|/tmp|/usr|/var|"${HOME}"|.|..)
      err_msg "Refusing to trash protected path: $target"
      return 1
      ;;
  esac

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
  mv -n -- "$check_target" "${dest_dir}/"
  printf '%s\t%s\n' "$stamp" "$check_target" >> "${trash_root}/manifest.tsv"
  ok "Moved to reversible trash: ${dest_dir}/"
}

# 13. Safe Archive Extractor (zip-slip + link guard)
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

action_safe_extract() {
  local archive="${1:-}"
  if [[ -z "$archive" || ! -f "$archive" ]]; then
    err_msg "Usage: ${CLCLEANER_BIN} --run safe-extract <archive.(tar.gz|tar.xz|zip)>"
    return 1
  fi

  local entry unsafe=0
  case "$archive" in
    *.tar.gz|*.tgz|*.tar.xz|*.tar.bz2|*.tar)
      has_cmd tar || die "tar is required"
      local meta_line
      while IFS= read -r meta_line; do
        case "$meta_line" in
          l*|h*)
            err_msg "Blocked archive link entry for safety: $meta_line"
            unsafe=1
            ;;
        esac
      done < <(tar -tvf "$archive" 2>/dev/null)
      while IFS= read -r entry; do
        if ! validate_archive_entry "$entry"; then
          err_msg "Blocked unsafe archive entry (path traversal): $entry"
          unsafe=1
        fi
      done < <(tar -tf "$archive" 2>/dev/null)
      ;;
    *.zip)
      has_cmd unzip || die "unzip is required"
      while IFS= read -r entry; do
        if ! validate_archive_entry "$entry"; then
          err_msg "Blocked unsafe zip entry (zip-slip): $entry"
          unsafe=1
        fi
      done < <(unzip -Z1 "$archive" 2>/dev/null)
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

# 14. Network & DNS Diagnostic (100% offline by default)
action_net_diag() {
  info "Inspecting local resolver config (offline mode)..."
  if [[ -r /etc/resolv.conf ]]; then
    grep -E '^nameserver[[:space:]]+' /etc/resolv.conf | head -n 4 || true
  else
    info "No /etc/resolv.conf readable on this system."
  fi
  if has_cmd ip; then
    ip route show default 2>/dev/null | head -n 2 || true
  fi
  if [[ -r /etc/hosts ]]; then
    local localhost_ok
    localhost_ok="$(grep -cE '^[[:space:]]*127\.0\.0\.1[[:space:]]+localhost' /etc/hosts || true)"
    if [[ "${localhost_ok:-0}" -gt 0 ]]; then
      printf 'Hosts loopback   : OK (127.0.0.1 localhost)\n'
    else
      printf 'Hosts loopback   : not found\n'
    fi
  fi
  if [[ "$ONLINE_CHECK" -eq 1 ]]; then
    info "Running opt-in DNS lookup (--online)..."
    if has_cmd getent && getent hosts example.com >/dev/null 2>&1; then
      ok "DNS lookup succeeded for example.com"
    else
      warn "DNS lookup failed for example.com"
    fi
  else
    info "Zero outbound traffic sent. Pass --online to test external DNS."
  fi
}

# 15. Git Repository Health Check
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

# 16. Shell RC Safety Auditor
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

# 17. Find Top Largest Files (skips .git and node_modules)
action_find_large_files() {
  local target_dir="${1:-.}"
  target_dir="$(safe_dir_arg "$target_dir")" || return 1
  info "Top 15 largest files in $target_dir (excluding .git & node_modules):"
  local out
  out="$(find "$target_dir" \
    \( -name .git -o -name node_modules -o -name .venv \) -prune \
    -o -type f ! -type l -exec ls -ln -- {} + 2>/dev/null \
    | sort -k5 -nr | head -n 15 | awk '{printf "%10d B  %s\n", $5, substr($0, index($0,$9))}' || true)"
  if [[ -n "$out" ]]; then
    printf '%s\n' "$out"
  else
    ok "No files found in $target_dir."
  fi
}

# 18. Find Broken / Dangling Symlinks (read-only by default)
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

# 19. Clean Empty Subdirectories safely (never touches .git or target root)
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

# 20. Export Sanitized Offline System Report (redacts secrets/tokens/keys)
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

# ------------------------------------------------------------------------------
# Menu Definitions (20 Tools)
# ------------------------------------------------------------------------------
MENU_IDS=(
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

init_queue_flags() {
  QUEUED_FLAGS=()
  local i=0 total="${#MENU_IDS[@]}"
  while (( i < total )); do
    QUEUED_FLAGS+=(0)
    i=$((i + 1))
  done
}

count_queued() {
  local c=0 i=0 total="${#QUEUED_FLAGS[@]}"
  while (( i < total )); do
    if [[ "${QUEUED_FLAGS[$i]}" -eq 1 ]]; then c=$((c + 1)); fi
    i=$((i + 1))
  done
  RET_TEXT="$c"
}

run_action_by_id() {
  local action_id="$1"
  shift || true
  case "$action_id" in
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

frame_reset() {
  FRAME_BUF="${ESC}[?2026h${ESC}[H"
}

frame_line() {
  FRAME_BUF+="${1}${ESC}[K"$'\n'
}

frame_flush() {
  FRAME_BUF+="${ESC}[J${ESC}[?2026l"
  printf '%s' "$FRAME_BUF"
}

append_box_line() {
  local inner="$1" plain="$2" styled="$3"
  local pad=$(( inner - ${#plain} ))
  if (( pad < 0 )); then pad=0; fi
  FRAME_BUF+="${C_BORDER}${BOX_V}${C_RESET}${styled}${SPACES_BUF:0:pad}${C_BORDER}${BOX_V}${C_RESET}${ESC}[K"$'\n'
}

# Zero-fork builder for a single menu row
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

# Instant O(1) partial redraw: updates ONLY the 2 changed rows on scroll!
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
    " h or ?               Toggle this Quick Help screen"
    " Ctrl + H             Open Detailed Help & action guide"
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
    "  - 100% free & MIT-licensed open source. Zero external APIs."
    "  - Fully offline. net-diag is local unless --online is passed."
    "  - Strict Bash: set -euo pipefail, safe IFS, -- guards."
    "  - Zero eval, zero dynamic source of untrusted files."
    "  - Theme files reject symlinks & validate #RRGGBB hex strictly."
    "  - Archive extractor blocks ../ zip-slip & symlink escapes."
    "  - export-env-report auto-redacts keys, tokens, and passwords."
    ""
    "NEW PRODUCTIVITY FEATURES"
    "  - Press '/' to filter the 20 CLI tools live."
    "  - Press 'Space' to queue multiple tools (*), 'b' to run batch."
    "  - Press 'g' / 'G' or PgUp/PgDn for instant navigation."
    "  - Press 'e' for live in-terminal Theme Editor & save."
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
ED_KEYS=("bg" "surface" "border" "fg" "muted" "accent" "ok" "warn" "err" "box_style")
ED_LABELS=("Background" "Selection/Surface" "Borders" "Primary Text" "Muted Text" "Accent / Keys" "Success / Dry-Run" "Warning / Apply" "Error / Blocked" "Box Border Style")
SWATCH_PALETTE=("#1e1e2e" "#282828" "#2e3440" "#0d1117" "#fdf6e3" "#f6f6f4" "#3b4252" "#4c566a" "#eceff4" "#cdd6f4" "#171717" "#88c0d0" "#89b4fa" "#bd93f9" "#268bd2" "#a3be8c" "#a6e3a1" "#b8bb26" "#ebcb8b" "#fabd2f" "#bf616a" "#f38ba8" "#dc322f")
BOX_STYLE_LIST=("rounded" "square" "double" "ascii")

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
          printf '\033[?25h\033[?1049l'
          IN_ALT_SCREEN=0; CURSOR_HIDDEN=0
          stty "$STTY_SAVED" 2>/dev/null || true
          printf '%sRunning:%s %s\n\n' "$C_ACCENT" "$C_RESET" "${MENU_LABELS[$run_idx]}"
          run_action_by_id "${MENU_IDS[$run_idx]}" || true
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
      --run <action>        Run a single action non-interactively

TUI Keybindings:
  j/k or Arrows  Instant move   g/G/PgUp/PgDn Jump     /       Live filter
  Space          Queue batch    b             Run batch Enter  Run item
  t              Cycle theme    d             Mode      e      Theme editor
  h / ?          Quick help     Ctrl+H        Detailed  q/Esc  Back / Quit
EOF
}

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

  if [[ -n "$RUN_ACTION" ]]; then
    run_action_by_id "$RUN_ACTION" "${RUN_ARGS[@]+"${RUN_ARGS[@]}"}"
    return $?
  fi

  # Optional Python Textual UI handoff when requested
  if [[ "${TUI_MODE:-bash}" == "python" || "${TUI_MODE:-bash}" == "auto" ]]; then
    local self_dir py_ui
    self_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
    py_ui="${self_dir}/clcleaner_ui.py"
    if [[ -f "$py_ui" ]] && has_cmd python3 && python3 "$py_ui" --check-textual >/dev/null 2>&1; then
      local -a ui_args=()
      if [[ "$DRY_RUN" -eq 0 ]]; then ui_args+=(--apply); fi
      if [[ -n "$THEME_FILE" ]]; then ui_args+=(--theme "$THEME_FILE"); else ui_args+=(--theme "$THEME_NAME"); fi
      CLCLEANER_SCRIPT="${self_dir}/clcleaner.sh" exec python3 "$py_ui" "${ui_args[@]+"${ui_args[@]}"}"
    elif [[ "${TUI_MODE:-bash}" == "python" ]]; then
      warn "Python Textual UI not installed — launching default Bash TUI."
    fi
  fi

  run_tui
}

main "$@"
