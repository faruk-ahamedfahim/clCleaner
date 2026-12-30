#!/usr/bin/env python3
"""
clCLEANER — Optional Python Textual TUI Frontend (v2.2.0)

Smooth, zero-lag, mouse + keyboard terminal interface that safely delegates
every system action to clcleaner.sh via subprocess(..., shell=False).

License: Apache-2.0 (100% Free & Open Source, Offline-First, Zero Telemetry)
"""

from __future__ import annotations

import os
import platform
import re
import shutil
import subprocess
import sys
import tempfile
from dataclasses import dataclass
from pathlib import Path
from typing import Dict, List, Optional, Tuple

VERSION = "2.2.0"
HEX_RE = re.compile(r"^#[0-9a-fA-F]{6}$")
SLUG_RE = re.compile(r"^[a-z0-9][a-z0-9_-]{0,31}$")
KV_RE = re.compile(r"^([a-z_]+)=([#0-9a-zA-Z_-]+)$")
BOX_STYLES = ("rounded", "square", "double", "ascii")
THEME_COLOR_KEYS = ("bg", "surface", "border", "fg", "muted", "accent", "ok", "warn", "err")
MAX_LOG_PASTE_CHARS = 250_000


# Blueprint for one CLI tool row (kept in sync with MENU_IDS in clcleaner.sh).
@dataclass(frozen=True)
class ActionItem:
    action_id: str
    label: str
    scope: str
    prompt_kind: Optional[str] = None  # "path" | "file" | "any" | "port" | "error" | "log" | None


ACTION_CATALOG: Tuple[ActionItem, ...] = (
    ActionItem("error-fixer", "Built-in Error Fixer (diagnose & repair)", "All (Offline)", "error"),
    ActionItem("log-parser", "Log Parser (Python, Bash & Git logs)", "All (Offline)", "log"),
    ActionItem("fix-crlf", "Fix CRLF line endings in scripts", "Windows / All"),
    ActionItem("audit-path", "Audit PATH duplicates & unsafe entries", "All"),
    ActionItem("convert-path", "Convert Windows <-> POSIX paths", "Windows", "path"),
    ActionItem("fix-ssh-perms", "Repair ~/.ssh permissions (700/600)", "Linux / Win"),
    ActionItem("fix-git-defaults", "Apply safe cross-platform Git defaults", "All"),
    ActionItem("port-inspector", "Inspect process holding a TCP port", "Linux / Win", "port"),
    ActionItem("clean-pkg-cache", "Clean package manager cache", "All"),
    ActionItem("disk-usage", "Analyze top disk usage directories", "Linux / Termux"),
    ActionItem("find-large-files", "Find top 15 largest files", "All"),
    ActionItem("find-broken-links", "Find or remove broken symlinks", "Linux / Termux"),
    ActionItem("clean-empty-dirs", "Find or remove empty subdirectories", "All"),
    ActionItem("normalize-names", "Normalize filenames with spaces", "All"),
    ActionItem("termux-doctor", "Run Termux environment doctor", "Termux"),
    ActionItem("termux-fix-shebangs", "Check & fix hardcoded Termux shebangs", "Termux"),
    ActionItem("safe-trash", "Move files to reversible safe trash", "All", "any"),
    ActionItem("safe-extract", "Extract archive with zip-slip guard", "All", "file"),
    ActionItem("net-diag", "Run offline network & DNS diagnostic", "All (Offline)"),
    ActionItem("git-health", "Check Git repository health", "All"),
    ActionItem("shell-rc-audit", "Audit shell rc files for risky lines", "All"),
    ActionItem("export-env-report", "Export sanitized offline env report", "All (Redacted)"),
)


BUILTIN_THEMES: Dict[str, Dict[str, str]] = {
    "nord": {
        "name": "nord", "bg": "#2e3440", "surface": "#3b4252", "border": "#4c566a",
        "fg": "#eceff4", "muted": "#9aa5b8", "accent": "#88c0d0",
        "ok": "#a3be8c", "warn": "#ebcb8b", "err": "#bf616a", "box_style": "rounded",
    },
    "catppuccin-mocha": {
        "name": "catppuccin-mocha", "bg": "#1e1e2e", "surface": "#313244", "border": "#45475a",
        "fg": "#cdd6f4", "muted": "#9399b2", "accent": "#89b4fa",
        "ok": "#a6e3a1", "warn": "#f9e2af", "err": "#f38ba8", "box_style": "rounded",
    },
    "gruvbox-dark": {
        "name": "gruvbox-dark", "bg": "#282828", "surface": "#3c3836", "border": "#504945",
        "fg": "#ebdbb2", "muted": "#a89984", "accent": "#83a598",
        "ok": "#b8bb26", "warn": "#fabd2f", "err": "#fb4934", "box_style": "square",
    },
    "tokyo-night": {
        "name": "tokyo-night", "bg": "#1a1b26", "surface": "#24283b", "border": "#414868",
        "fg": "#c0caf5", "muted": "#808ab2", "accent": "#7aa2f7",
        "ok": "#9ece6a", "warn": "#e0af68", "err": "#f7768e", "box_style": "rounded",
    },
    "dracula": {
        "name": "dracula", "bg": "#282a36", "surface": "#343746", "border": "#4d5066",
        "fg": "#f8f8f2", "muted": "#99a2c4", "accent": "#bd93f9",
        "ok": "#50fa7b", "warn": "#f1fa8c", "err": "#ff5555", "box_style": "rounded",
    },
    "one-dark": {
        "name": "one-dark", "bg": "#21252b", "surface": "#2c313c", "border": "#434957",
        "fg": "#dcdfe4", "muted": "#8c94a3", "accent": "#61afef",
        "ok": "#98c379", "warn": "#e5c07b", "err": "#e06c75", "box_style": "square",
    },
    "solarized-light": {
        "name": "solarized-light", "bg": "#fdf6e3", "surface": "#eee8d5", "border": "#cbc4b0",
        "fg": "#073642", "muted": "#586e75", "accent": "#268bd2",
        "ok": "#6c8200", "warn": "#b58900", "err": "#dc322f", "box_style": "square",
    },
    "monochrome-paper": {
        "name": "monochrome-paper", "bg": "#f6f6f4", "surface": "#e8e8e3", "border": "#c7c7bf",
        "fg": "#171717", "muted": "#595954", "accent": "#111111",
        "ok": "#2f6f3e", "warn": "#8c5a00", "err": "#a32222", "box_style": "ascii",
    },
}


# Accepts only strict 6-digit hex colors (#RRGGBB). Used by theme loader and editor.
def is_hex_color(value: str) -> bool:
    return bool(HEX_RE.match(value))


# Accepts only safe lowercase theme filenames (blocks path tricks like ../).
def is_safe_theme_slug(value: str) -> bool:
    return bool(SLUG_RE.match(value))


# Checks that a TCP port is an ASCII whole number from 1 to 65535 (used by InputPromptScreen).
def is_valid_port(value: str) -> bool:
    return value.isascii() and value.isdigit() and 1 <= int(value) <= 65535


# Formats byte counts into compact readable sizes for the built-in File Manager.
def format_file_size(num_bytes: int) -> str:
    size = float(max(0, num_bytes))
    for unit in ("B", "KB", "MB", "GB", "TB"):
        if size < 1024 or unit == "TB":
            return f"{int(size)} {unit}" if unit == "B" else f"{size:.1f} {unit}"
        size /= 1024
    return f"{num_bytes} B"


# Strips terminal control chars from untrusted filenames before display.
def sanitize_display_name(name: str) -> str:
    return re.sub(r"[\x00-\x1f\x7f]", "", name)


# Lists folder contents safely (dirs first, catches PermissionError, tags symlinks).
def list_directory_entries(
    directory: Path,
    show_hidden: bool = False,
    query: str = "",
) -> Tuple[List[Dict[str, str]], Optional[str]]:
    dirs: List[Dict[str, str]] = []
    files: List[Dict[str, str]] = []
    q = query.strip().lower()
    try:
        with os.scandir(directory) as it:
            for entry in it:
                name = entry.name
                if not show_hidden and name.startswith("."):
                    continue
                if q and q not in name.lower():
                    continue
                try:
                    is_link = entry.is_symlink()
                    is_dir = entry.is_dir(follow_symlinks=True)
                    size_txt = ""
                    if not is_dir:
                        stat_info = entry.stat(follow_symlinks=False)
                        size_txt = format_file_size(stat_info.st_size)
                except OSError:
                    is_link = entry.is_symlink()
                    is_dir = False
                    size_txt = "?"
                item = {
                    "name": name,
                    "display": sanitize_display_name(name),
                    "path": str(directory / name),
                    "kind": "dir" if is_dir else "file",
                    "tag": "[link]" if is_link else ("[dir]" if is_dir else "[file]"),
                    "size": size_txt,
                }
                if is_dir:
                    dirs.append(item)
                else:
                    files.append(item)
    except OSError as exc:
        return [], f"Cannot read folder: {exc.strerror or exc}"

    dirs.sort(key=lambda x: x["name"].lower())
    files.sort(key=lambda x: x["name"].lower())
    return dirs + files, None


# Shared folder for saved .conf theme files (same path used by clcleaner.sh and install.sh).
def themes_config_dir() -> Path:
    xdg = os.environ.get("XDG_CONFIG_HOME")
    base = Path(xdg) if xdg else Path.home() / ".config"
    return base / "clcleaner" / "themes"


# Returns a short label (Termux, Linux, or Windows) for the top status bar.
def detect_platform_label() -> str:
    if os.environ.get("TERMUX_VERSION") or "/com.termux/" in os.environ.get("PREFIX", ""):
        return "Termux (Android)"
    sys_name = platform.system()
    if sys_name == "Windows":
        return "Windows"
    if sys_name == "Linux":
        try:
            ver = Path("/proc/version").read_text(encoding="utf-8", errors="ignore").lower()
            if "microsoft" in ver or "wsl" in ver:
                return "Windows (WSL)"
        except OSError:
            pass
        return f"Linux ({platform.machine() or 'x86_64'})"
    return sys_name or "POSIX"


# Safely reads a .conf theme file line-by-line (refuses symlinks, caps at 128 lines).
def load_theme_file(path: Path, base: Optional[Dict[str, str]] = None) -> Dict[str, str]:
    """Safely parse key=value theme config WITHOUT exec/eval/import."""
    theme = dict(base or BUILTIN_THEMES["nord"])
    if path.is_symlink() or not path.is_file():
        return theme
    try:
        lines = path.read_text(encoding="utf-8", errors="replace").splitlines()
    except OSError:
        return theme

    for raw in lines[:128]:
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        match = KV_RE.match(line)
        if not match:
            continue
        key, val = match.group(1), match.group(2)
        if key in THEME_COLOR_KEYS and is_hex_color(val):
            theme[key] = val.lower()
        elif key == "box_style" and val in BOX_STYLES:
            theme[key] = val
        elif key == "name" and is_safe_theme_slug(val):
            theme[key] = val
    return theme


# Serializes a theme dictionary into the safe key=value text format shared with clcleaner.sh.
def format_theme_conf(theme: Dict[str, str]) -> str:
    name = theme.get("name", "custom")
    if not is_safe_theme_slug(name):
        name = "custom"
    lines = [
        "# clCLEANER theme file (safe key=value format — parsed without eval/source)",
        f"name={name}",
    ]
    for k in THEME_COLOR_KEYS:
        val = theme.get(k, BUILTIN_THEMES["nord"][k])
        lines.append(f"{k}={val if is_hex_color(val) else BUILTIN_THEMES['nord'][k]}")
    style = theme.get("box_style", "rounded")
    lines.append(f"box_style={style if style in BOX_STYLES else 'rounded'}")
    return "\n".join(lines) + "\n"


# Writes a theme file safely: checks slug, refuses symlinks, writes temp file then replaces.
def save_theme_file(slug: str, theme: Dict[str, str]) -> Path:
    if not is_safe_theme_slug(slug):
        raise ValueError("Invalid theme slug (use 1-32 chars: a-z, 0-9, -, _)")
    cfg_dir = themes_config_dir()
    cfg_dir.mkdir(parents=True, exist_ok=True)
    dest = cfg_dir / f"{slug}.conf"
    if dest.is_symlink():
        raise PermissionError(f"Refusing to overwrite symlink: {dest}")
    payload = format_theme_conf({**theme, "name": slug})
    fd, tmp_name = tempfile.mkstemp(prefix="clcleaner_theme_", dir=str(cfg_dir))
    try:
        with os.fdopen(fd, "w", encoding="utf-8", newline="\n") as handle:
            handle.write(payload)
            handle.flush()
            os.fsync(handle.fileno())
        os.chmod(tmp_name, 0o644)
        os.replace(tmp_name, dest)
    except Exception:
        if os.path.exists(tmp_name):
            os.unlink(tmp_name)
        raise
    return dest


# Finds clcleaner.sh via CLCLEANER_SCRIPT env override, sibling file, or PATH.
def resolve_bash_script() -> Path:
    env_override = os.environ.get("CLCLEANER_SCRIPT")
    if env_override:
        return Path(env_override)
    sibling = Path(__file__).resolve().parent / "clcleaner.sh"
    if sibling.is_file():
        return sibling
    installed = shutil.which("clcleaner-core")
    if installed:
        return Path(installed)
    return sibling


# Builds the exact argument list to invoke clcleaner.sh cleanly without a shell string.
def build_cli_command(
    script_path: Path,
    action_id: str,
    dry_run: bool,
    extra_arg: Optional[str] = None,
) -> List[str]:
    bash_bin = shutil.which("bash") or "bash"
    cmd = [
        bash_bin,
        str(script_path),
        "--no-color",
        "--dry-run" if dry_run else "--apply",
        "--run",
        action_id,
    ]
    if extra_arg is not None and extra_arg != "":
        cmd.append(extra_arg)
    return cmd


# Runs one action inside clcleaner.sh safely (shell=False, 60s timeout) and captures output.
def run_core_action(
    script_path: Path,
    action_id: str,
    dry_run: bool,
    extra_arg: Optional[str] = None,
    stdin_text: Optional[str] = None,
) -> Tuple[int, str]:
    """Run clcleaner.sh safely with shell=False and no command injection surface."""
    if not script_path.is_file():
        return 1, f"[err] Core Bash script not found at: {script_path}"
    effective_arg = extra_arg
    effective_stdin = stdin_text
    # Route multiline or oversized raw log pastes over stdin to avoid ARG_MAX/ENAMETOOLONG.
    if (
        action_id == "log-parser"
        and effective_stdin is None
        and effective_arg is not None
        and ("\n" in effective_arg or "\r" in effective_arg or len(effective_arg) > 1024)
    ):
        effective_stdin = effective_arg
        effective_arg = None
    cmd = build_cli_command(script_path, action_id, dry_run, effective_arg)
    try:
        proc = subprocess.run(
            cmd,
            input=effective_stdin,
            shell=False,
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
            timeout=60,
        )
    except subprocess.TimeoutExpired:
        return 124, "[err] Command timed out after 60 seconds."
    except OSError as exc:
        return 1, f"[err] Could not launch Bash engine: {exc}"
    combined = (proc.stdout or "") + (proc.stderr or "")
    return proc.returncode, combined.rstrip() or "[ok] Completed with no output."


# Checks if the optional 'textual' library is installed without crashing if missing.
def textual_available() -> bool:
    try:
        import textual  # noqa: F401
        return True
    except ImportError:
        return False


# Builds and starts the Textual TUI screens. Imports Textual lazily so helper tests work offline.
def launch_textual_app(initial_theme: Dict[str, str], initial_dry_run: bool) -> int:
    from textual import on
    from textual.app import App, ComposeResult
    from textual.binding import Binding
    from textual.containers import Horizontal, Vertical, VerticalScroll
    from textual.screen import ModalScreen
    from textual.widgets import Button, Footer, Input, Label, OptionList, RichLog, Select, Static, TextArea
    from textual.widgets.option_list import Option

    script_path = resolve_bash_script()
    plat_label = detect_platform_label()

    # Popup cheat sheet opened with 'h' or '?'; links directly to DetailedHelpScreen (Ctrl+H).
    class QuickHelpScreen(ModalScreen[None]):
        BINDINGS = [
            Binding("escape,q,h", "dismiss_modal", "Close"),
            Binding("ctrl+h", "open_detailed", "Detailed"),
        ]

        def compose(self) -> ComposeResult:
            with Vertical(id="modal-card"):
                yield Label("clCLEANER — Quick Help", id="modal-title")
                yield Static(
                    "↑ / ↓ or j / k   Move instantly (mouse wheel supported)\n"
                    "g / G            Jump to top / bottom\n"
                    "/                Focus live filter box\n"
                    "Space            Toggle action in batch queue (*)\n"
                    "b                Run all queued batch actions\n"
                    "Enter            Run highlighted action\n"
                    "d                Toggle DRY-RUN / APPLY mode\n"
                    "t                Cycle built-in theme\n"
                    "e                Open Theme Editor\n"
                    "x                Open Built-in Error Fixer (offline)\n"
                    "l                Open Log Parser (Python / Bash / Git)\n"
                    "f                Open Built-in File Manager\n"
                    "h or ?           Quick Help\n"
                    "Ctrl + H         Detailed offline reference\n"
                    "Ctrl + Alt + E   Emergency exit (cancel & quit now)\n"
                    "q / Esc          Close modal or quit cleanly",
                    id="modal-body",
                )
                with Horizontal(id="modal-actions"):
                    yield Button("Detailed Help (Ctrl+H)", id="btn-detailed")
                    yield Button("Close (Esc)", id="btn-close", variant="primary")

        def action_dismiss_modal(self) -> None:
            self.dismiss(None)

        def action_open_detailed(self) -> None:
            self.dismiss(None)
            self.app.push_screen(DetailedHelpScreen())

        @on(Button.Pressed, "#btn-close")
        def _close(self) -> None:
            self.dismiss(None)

        @on(Button.Pressed, "#btn-detailed")
        def _detailed(self) -> None:
            self.action_open_detailed()

    # Scrollable offline reference popup opened with Ctrl+H.
    class DetailedHelpScreen(ModalScreen[None]):
        BINDINGS = [Binding("escape,q,h,ctrl+h", "dismiss_modal", "Close")]

        def compose(self) -> ComposeResult:
            with Vertical(id="modal-card-wide"):
                yield Label(f"clCLEANER v{VERSION} — Complete Offline Reference", id="modal-title")
                with VerticalScroll(id="detail-scroll"):
                    yield Static(
                        "HYBRID BASH + PYTHON (TEXTUAL) ARCHITECTURE\n"
                        "  - Smooth Python Textual UI handles scrolling, mouse input,\n"
                        "    live search, modals, and live theme editing.\n"
                        "  - All actual system operations execute safely inside\n"
                        "    clcleaner.sh via subprocess(..., shell=False).\n\n"
                        "FREE, OFFLINE & SECURITY GUARANTEES\n"
                        "  - 100% free Apache 2.0 license, zero telemetry, zero paid APIs.\n"
                        "  - Fully offline. net-diag is local unless --online is passed.\n"
                        "  - Zero eval, zero dynamic source, strict -- guards.\n"
                        "  - Log Parser masks secrets & caps large/binary files.\n"
                        "  - File Manager handles unreadable folders gracefully.\n"
                        "  - Archive extractor blocks ../ zip-slip & symlink escapes.\n"
                        "  - export-env-report auto-redacts tokens, keys & secrets.\n"
                        "  - DRY-RUN is default. Actions requiring TTY confirmation\n"
                        "    (fix-git-defaults, clean-pkg-cache) refuse to mutate\n"
                        "    without an interactive terminal (use --tui bash).\n\n"
                        "PLATFORM NOTES\n"
                        "  - Linux   : apt-get, dnf, pacman, apk & ss/lsof.\n"
                        "  - Windows : Git Bash, MSYS2, Cygwin & WSL paths.\n"
                        "  - Termux  : ~/storage, locale, pkg clean, fix-shebang.\n\n"
                        "SWITCHING TUIs & EMERGENCY EXIT\n"
                        "  - Default Bash TUI : clcleaner --tui bash\n"
                        "  - Python Textual   : clcleaner --tui python\n"
                        "  - Emergency Exit   : Ctrl + Alt + E (cancels workers & exits)\n",
                        id="modal-body",
                    )
                with Horizontal(id="modal-actions"):
                    yield Button("Close (Esc)", id="btn-close", variant="primary")

        def action_dismiss_modal(self) -> None:
            self.dismiss(None)

        @on(Button.Pressed, "#btn-close")
        def _close(self) -> None:
            self.dismiss(None)

    # Input dialog used when an action needs a file path or a validated TCP port (1-65535).
    class InputPromptScreen(ModalScreen[Optional[str]]):
        BINDINGS = [Binding("escape", "cancel", "Cancel")]

        def __init__(self, title: str, placeholder: str, kind: str) -> None:
            super().__init__()
            self._title = title
            self._placeholder = placeholder
            self._kind = kind

        def compose(self) -> ComposeResult:
            with Vertical(id="modal-card"):
                yield Label(self._title, id="modal-title")
                yield Input(placeholder=self._placeholder, id="prompt-input")
                yield Static("", id="prompt-error")
                with Horizontal(id="modal-actions"):
                    yield Button("Cancel", id="btn-cancel")
                    yield Button("Run", id="btn-ok", variant="primary")

        def on_mount(self) -> None:
            self.query_one("#prompt-input", Input).focus()

        def action_cancel(self) -> None:
            self.dismiss(None)

        def _submit(self) -> None:
            val = self.query_one("#prompt-input", Input).value.strip()
            err = self.query_one("#prompt-error", Static)
            if not val and self._kind != "error":
                err.update("Value cannot be empty.")
                return
            if self._kind == "port" and not is_valid_port(val):
                err.update("Port must be an integer between 1 and 65535.")
                return
            self.dismiss(val)

        @on(Button.Pressed, "#btn-cancel")
        def _cancel(self) -> None:
            self.dismiss(None)

        @on(Button.Pressed, "#btn-ok")
        def _ok(self) -> None:
            self._submit()

        @on(Input.Submitted, "#prompt-input")
        def _enter(self) -> None:
            self._submit()

    # Interactive cross-platform File Manager modal (pure stdlib, safe on unreadable dirs).
    class FileManagerScreen(ModalScreen[Optional[str]]):
        BINDINGS = [
            Binding("escape,q", "cancel", "Cancel"),
            Binding("period", "toggle_hidden", "Hidden"),
            Binding("backspace", "go_parent", "Up"),
        ]

        def __init__(self, mode: str = "file", title: str = "File Manager", start_dir: Optional[Path] = None) -> None:
            super().__init__()
            self._mode = mode  # "file" | "dir" | "any"
            self._title = title
            try:
                self._cur_dir = (start_dir or Path.cwd()).resolve()
            except OSError:
                self._cur_dir = Path.home()
            self._show_hidden = False
            self._filter_q = ""
            self._entries: List[Dict[str, str]] = []
            self._entry_map: Dict[str, Dict[str, str]] = {}

        def compose(self) -> ComposeResult:
            with Vertical(id="modal-card-wide"):
                yield Label(f"{self._title}  (Mode: {self._mode})", id="modal-title")
                yield Static("", id="fm-path")
                yield Input(placeholder="Filter filenames...", id="fm-filter")
                yield OptionList(id="fm-list")
                yield Static("", id="fm-status")
                with Horizontal(id="modal-actions"):
                    yield Button("Up (..)", id="btn-fm-up")
                    yield Button("Toggle Hidden (.)", id="btn-fm-hidden")
                    if self._mode in ("dir", "any"):
                        yield Button("Select Current Folder", id="btn-fm-pick-dir")
                    yield Button("Cancel", id="btn-fm-cancel")

        def on_mount(self) -> None:
            self._reload()
            self.query_one("#fm-list", OptionList).focus()

        def _reload(self) -> None:
            self.query_one("#fm-path", Static).update(f"Path: {self._cur_dir}")
            entries, err = list_directory_entries(self._cur_dir, self._show_hidden, self._filter_q)
            self._entries = []
            self._entry_map = {}
            olist = self.query_one("#fm-list", OptionList)
            olist.clear_options()
            if self._cur_dir.parent != self._cur_dir:
                up_item = {
                    "name": "..",
                    "display": ".. (parent folder)",
                    "path": str(self._cur_dir.parent),
                    "kind": "up",
                    "tag": "[up]",
                    "size": "",
                }
                self._entries.append(up_item)
                self._entry_map["__up__"] = up_item
                olist.add_option(Option("  [up]   .. (parent folder)", id="__up__"))
            for i, item in enumerate(entries):
                opt_id = f"entry-{i}"
                self._entries.append(item)
                self._entry_map[opt_id] = item
                suffix = "/" if item["kind"] == "dir" else f"  ({item['size']})"
                olist.add_option(Option(f"  {item['tag']:<6} {item['display']}{suffix}", id=opt_id))
            if self._entries:
                olist.highlighted = 0
            status = self.query_one("#fm-status", Static)
            if err:
                status.update(err)
            elif not entries:
                status.update("Folder is empty or no items match filter.")
            else:
                h = "shown" if self._show_hidden else "hidden"
                status.update(f"{len(entries)} item(s)  |  Dotfiles: {h}")

        def action_cancel(self) -> None:
            self.dismiss(None)

        def action_toggle_hidden(self) -> None:
            self._show_hidden = not self._show_hidden
            self._reload()

        def action_go_parent(self) -> None:
            if self.focused and getattr(self.focused, "id", "") == "fm-filter":
                return
            if self._cur_dir.parent != self._cur_dir:
                self._cur_dir = self._cur_dir.parent
                self._filter_q = ""
                self.query_one("#fm-filter", Input).value = ""
                self._reload()

        @on(Input.Changed, "#fm-filter")
        def _on_filter(self, event: Input.Changed) -> None:
            self._filter_q = event.value
            self._reload()

        @on(Button.Pressed, "#btn-fm-up")
        def _btn_up(self) -> None:
            if self._cur_dir.parent != self._cur_dir:
                self._cur_dir = self._cur_dir.parent
                self._filter_q = ""
                self.query_one("#fm-filter", Input).value = ""
                self._reload()

        @on(Button.Pressed, "#btn-fm-hidden")
        def _btn_hidden(self) -> None:
            self.action_toggle_hidden()

        @on(Button.Pressed, "#btn-fm-pick-dir")
        def _btn_pick_dir(self) -> None:
            self.dismiss(str(self._cur_dir))

        @on(Button.Pressed, "#btn-fm-cancel")
        def _btn_cancel(self) -> None:
            self.dismiss(None)

        @on(OptionList.OptionSelected, "#fm-list")
        def _on_select(self, event: OptionList.OptionSelected) -> None:
            opt_id = event.option.id
            if not opt_id or opt_id not in self._entry_map:
                return
            chosen = self._entry_map[opt_id]
            target = Path(chosen["path"])
            if chosen["kind"] == "up":
                self._cur_dir = target
                self._filter_q = ""
                self.query_one("#fm-filter", Input).value = ""
                self._reload()
            elif chosen["kind"] == "dir":
                _, err = list_directory_entries(target, self._show_hidden)
                if err:
                    self.query_one("#fm-status", Static).update(err)
                else:
                    self._cur_dir = target
                    self._filter_q = ""
                    self.query_one("#fm-filter", Input).value = ""
                    self._reload()
            else:
                if self._mode == "dir":
                    self.query_one("#fm-status", Static).update("Pick a folder using 'Select Current Folder'.")
                else:
                    self.dismiss(str(target))

    # Action picker shown after choosing a file/folder from the standalone File Manager (f).
    class FileActionScreen(ModalScreen[Optional[str]]):
        BINDINGS = [Binding("escape,q", "cancel", "Cancel")]

        def __init__(self, target_path: str) -> None:
            super().__init__()
            self._target = target_path
            self._is_dir = Path(target_path).is_dir()

        def compose(self) -> ComposeResult:
            choices = (
                [
                    ("disk-usage", "Analyze disk usage"),
                    ("find-large-files", "Find largest files"),
                    ("fix-crlf", "Check CRLF line endings"),
                    ("safe-trash", "Move folder to safe trash"),
                ]
                if self._is_dir
                else [
                    ("log-parser", "Parse with Log Parser (Python / Bash / Git)"),
                    ("safe-extract", "Extract safely (zip-slip guard)"),
                    ("safe-trash", "Move file to safe trash"),
                    ("fix-crlf", "Check CRLF line endings"),
                ]
            )
            with Vertical(id="modal-card"):
                yield Label("Selected Path Actions", id="modal-title")
                yield Static(sanitize_display_name(self._target), id="fm-path")
                yield OptionList(*(Option(lbl, id=aid) for aid, lbl in choices), id="fa-list")
                yield Static("", id="prompt-error")
                with Horizontal(id="modal-actions"):
                    yield Button("Cancel", id="btn-fa-cancel")

        def on_mount(self) -> None:
            self.query_one("#fa-list", OptionList).focus()

        def action_cancel(self) -> None:
            self.dismiss(None)

        @on(Button.Pressed, "#btn-fa-cancel")
        def _cancel(self) -> None:
            self.dismiss(None)

        @on(OptionList.OptionSelected, "#fa-list")
        def _picked(self, event: OptionList.OptionSelected) -> None:
            target = Path(self._target)
            try:
                if not target.exists():
                    self.query_one("#prompt-error", Static).update("Path no longer exists. Press Cancel to refresh.")
                    return
                now_dir = target.is_dir()
            except OSError as exc:
                self.query_one("#prompt-error", Static).update(f"Cannot access path: {exc}")
                return
            if now_dir != self._is_dir:
                self.query_one("#prompt-error", Static).update("Path type changed on disk. Press Cancel and re-select.")
                return
            self.dismiss(event.option.id)

    # Modal for Log Parser: lets user browse via File Manager OR paste raw logs.
    class LogInputScreen(ModalScreen[Optional[str]]):
        BINDINGS = [Binding("escape", "cancel", "Cancel")]

        def compose(self) -> ComposeResult:
            with Vertical(id="modal-card-wide"):
                yield Label("Log Parser — Python, Bash & Git (Offline)", id="modal-title")
                yield Static(
                    "Browse for a log file using the File Manager, or paste raw logs below:",
                    id="fm-path",
                )
                yield TextArea("", id="log-textarea")
                yield Static("", id="prompt-error")
                with Horizontal(id="modal-actions"):
                    yield Button("Browse File Manager...", id="btn-log-browse")
                    yield Button("Cancel", id="btn-log-cancel")
                    yield Button("Parse Logs", id="btn-log-parse", variant="primary")

        def on_mount(self) -> None:
            self.query_one("#log-textarea", TextArea).focus()

        def action_cancel(self) -> None:
            self.dismiss(None)

        @on(Button.Pressed, "#btn-log-browse")
        def _browse(self) -> None:
            def _picked(path: Optional[str]) -> None:
                if path:
                    self.dismiss(path)
            self.app.push_screen(FileManagerScreen("file", "Select Log File to Parse"), _picked)

        @on(Button.Pressed, "#btn-log-cancel")
        def _cancel(self) -> None:
            self.dismiss(None)

        @on(Button.Pressed, "#btn-log-parse")
        def _parse(self) -> None:
            text = self.query_one("#log-textarea", TextArea).text.strip()
            if not text:
                self.query_one("#prompt-error", Static).update("Paste log text or click Browse File Manager.")
                return
            if len(text) > MAX_LOG_PASTE_CHARS:
                self.query_one("#prompt-error", Static).update(
                    f"Pasted log exceeds {MAX_LOG_PASTE_CHARS:,} chars. Use 'Browse File Manager...' for large files."
                )
                return
            self.dismiss(text)

    # Modal theme editor opened with 'e'; validates hex/slugs and saves via save_theme_file().
    class ThemeEditorScreen(ModalScreen[Optional[Dict[str, str]]]):
        BINDINGS = [Binding("escape", "cancel", "Cancel")]

        def __init__(self, current: Dict[str, str]) -> None:
            super().__init__()
            self._draft = dict(current)

        def compose(self) -> ComposeResult:
            with Vertical(id="modal-card-wide"):
                yield Label("Theme Editor — Safe key=value (.conf)", id="modal-title")
                with VerticalScroll(id="editor-scroll"):
                    with Horizontal(classes="ed-row"):
                        yield Label("Theme Name", classes="ed-label")
                        yield Input(value=self._draft.get("name", "custom"), id="ed-name")
                    with Horizontal(classes="ed-row"):
                        yield Label("Box Style", classes="ed-label")
                        yield Select(
                            [(s, s) for s in BOX_STYLES],
                            value=self._draft.get("box_style", "rounded"),
                            id="ed-box-style",
                        )
                    for key in THEME_COLOR_KEYS:
                        with Horizontal(classes="ed-row"):
                            yield Label(key, classes="ed-label")
                            yield Input(value=self._draft.get(key, "#2e3440"), id=f"ed-{key}")
                yield Static("", id="ed-status")
                with Horizontal(id="modal-actions"):
                    yield Button("Cycle Preset", id="btn-preset")
                    yield Button("Save to ~/.config", id="btn-save")
                    yield Button("Cancel", id="btn-cancel")
                    yield Button("Apply", id="btn-apply", variant="primary")

        def _collect(self) -> Optional[Dict[str, str]]:
            out = dict(self._draft)
            name = self.query_one("#ed-name", Input).value.strip().lower()
            status = self.query_one("#ed-status", Static)
            if not is_safe_theme_slug(name):
                status.update("Invalid name: use 1-32 chars (a-z, 0-9, -, _).")
                return None
            out["name"] = name
            sel = self.query_one("#ed-box-style", Select).value
            if isinstance(sel, str) and sel in BOX_STYLES:
                out["box_style"] = sel
            for key in THEME_COLOR_KEYS:
                val = self.query_one(f"#ed-{key}", Input).value.strip().lower()
                if not is_hex_color(val):
                    status.update(f"Invalid hex for '{key}': {val} (expected #RRGGBB)")
                    return None
                out[key] = val
            return out

        def action_cancel(self) -> None:
            self.dismiss(None)

        @on(Button.Pressed, "#btn-cancel")
        def _cancel(self) -> None:
            self.dismiss(None)

        @on(Button.Pressed, "#btn-preset")
        def _preset(self) -> None:
            keys = list(BUILTIN_THEMES.keys())
            cur_name = self._draft.get("name", "nord")
            idx = (keys.index(cur_name) + 1) % len(keys) if cur_name in keys else 0
            self._draft = dict(BUILTIN_THEMES[keys[idx]])
            self.query_one("#ed-name", Input).value = self._draft["name"]
            self.query_one("#ed-box-style", Select).value = self._draft["box_style"]
            for key in THEME_COLOR_KEYS:
                self.query_one(f"#ed-{key}", Input).value = self._draft[key]
            self.query_one("#ed-status", Static).update(f"Loaded preset: {self._draft['name']}")

        @on(Button.Pressed, "#btn-save")
        def _save(self) -> None:
            data = self._collect()
            if not data:
                return
            try:
                saved = save_theme_file(data["name"], data)
                self._draft = data
                self.query_one("#ed-status", Static).update(f"Saved: {saved}")
            except (ValueError, PermissionError, OSError) as exc:
                self.query_one("#ed-status", Static).update(f"Save failed: {exc}")

        @on(Button.Pressed, "#btn-apply")
        def _apply(self) -> None:
            data = self._collect()
            if data:
                self.dismiss(data)

    # Main Textual app: connects the menu list, filter box, output log, modals, and run_core_action().
    class ClCleanerApp(App[None]):
        TITLE = "clCLEANER"
        CSS = """
        Screen {
            padding: 1 2;
        }
        #topbar {
            height: 3;
            content-align: left middle;
            padding: 0 2;
            border: solid $accent;
            margin-bottom: 1;
        }
        #filter-input {
            margin-bottom: 1;
        }
        #workspace {
            height: 1fr;
        }
        #menu-pane {
            width: 52%;
            border: solid $panel-lighten-1;
            margin-right: 1;
        }
        #output-pane {
            width: 48%;
            border: solid $panel-lighten-1;
            padding: 0 1;
        }
        #modal-card, #modal-card-wide {
            width: 68;
            max-width: 92%;
            height: auto;
            max-height: 85%;
            padding: 1 2;
            border: solid $accent;
            background: $surface;
        }
        #modal-card-wide {
            width: 82;
        }
        #modal-title {
            text-style: bold;
            margin-bottom: 1;
        }
        #modal-actions {
            margin-top: 1;
            height: auto;
            align-horizontal: right;
        }
        #modal-actions Button {
            margin-left: 1;
        }
        #detail-scroll, #editor-scroll {
            height: 18;
        }
        #fm-list {
            height: 14;
            border: solid $panel-lighten-1;
            margin: 1 0;
        }
        #fm-path, #fm-status {
            color: $text-muted;
        }
        #fa-list {
            height: 6;
            border: solid $panel-lighten-1;
            margin: 1 0;
        }
        #log-textarea {
            height: 12;
            margin: 1 0;
        }
        .ed-row {
            height: 3;
            align-vertical: middle;
        }
        .ed-label {
            width: 16;
        }
        .ed-row Input, .ed-row Select {
            width: 1fr;
        }
        """

        BINDINGS = [
            Binding("j", "move_down", "Down", show=False),
            Binding("k", "move_up", "Up", show=False),
            Binding("g", "jump_top", "Top", show=False),
            Binding("G", "jump_bottom", "Bottom", show=False),
            Binding("slash", "focus_filter", "Filter"),
            Binding("space", "toggle_queue", "Queue"),
            Binding("b", "run_batch", "Run Batch"),
            Binding("d", "toggle_mode", "Mode"),
            Binding("t", "cycle_theme", "Theme"),
            Binding("e", "open_editor", "Editor"),
            Binding("x", "open_error_fixer", "Fix Err"),
            Binding("l", "open_log_parser", "Logs"),
            Binding("f", "open_file_manager", "Files"),
            Binding("h,question_mark", "open_help", "Help"),
            Binding("ctrl+h", "open_detailed_help", "Detail"),
            Binding("ctrl+alt+e", "emergency_exit", "Panic Exit", priority=True, show=False),
            Binding("escape", "clear_filter", "Clear", show=False),
            Binding("q", "quit", "Quit"),
        ]

        _INPUT_GUARDED_ACTIONS = {
            "move_down", "move_up", "jump_top", "jump_bottom", "focus_filter",
            "toggle_queue", "run_batch", "toggle_mode", "cycle_theme",
            "open_editor", "open_error_fixer", "open_log_parser",
            "open_file_manager", "open_help", "quit",
        }

        def __init__(self) -> None:
            super().__init__()
            self._theme_data = dict(initial_theme)
            self._dry_run = initial_dry_run
            self._filtered: List[ActionItem] = list(ACTION_CATALOG)
            self._queued: List[str] = []
            self._busy = False

        def check_action(self, action: str, parameters: tuple[object, ...]) -> Optional[bool]:
            # Never hijack printable single-letter keys while the user is typing in an Input.
            if action in self._INPUT_GUARDED_ACTIONS and isinstance(self.focused, Input):
                return False
            return True

        def compose(self) -> ComposeResult:
            yield Static("", id="topbar")
            yield Input(
                placeholder=f"Filter {len(ACTION_CATALOG)} CLI tools (press / to focus, Esc to clear)...",
                id="filter-input",
            )
            with Horizontal(id="workspace"):
                yield OptionList(id="menu-pane")
                yield RichLog(id="output-pane", wrap=True, markup=False)
            yield Footer()

        def on_mount(self) -> None:
            self._apply_theme_colors()
            self._rebuild_menu()
            log = self.query_one("#output-pane", RichLog)
            log.write(f"clCLEANER v{VERSION} (Python Textual UI)")
            log.write(f"Platform: {plat_label}")
            log.write("Offline-first · DRY-RUN enabled by default")
            log.write("Press Enter to run, Space to queue (*), h for Help, Ctrl+H for Reference.")
            self.query_one("#menu-pane", OptionList).focus()

        def _apply_theme_colors(self) -> None:
            self.screen.styles.background = self._theme_data["bg"]
            self.screen.styles.color = self._theme_data["fg"]
            topbar = self.query_one("#topbar", Static)
            topbar.styles.background = self._theme_data["surface"]
            topbar.styles.border = ("solid", self._theme_data["border"])
            mode = "DRY-RUN" if self._dry_run else "APPLY"
            q = f"  |  Queue: {len(self._queued)}" if self._queued else ""
            status = "  |  Running..." if self._busy else ""
            topbar.update(
                f"clCLEANER v{VERSION}  |  {plat_label}  |  Theme: {self._theme_data['name']}  |  Mode: {mode}{q}{status}"
            )

        def _rebuild_menu(self) -> None:
            olist = self.query_one("#menu-pane", OptionList)
            prev = olist.highlighted if (olist.highlighted is not None and olist.highlighted >= 0) else 0
            olist.clear_options()
            for item in self._filtered:
                mark = "*" if item.action_id in self._queued else " "
                olist.add_option(Option(f"{mark} {item.label:<40}  {item.scope}", id=item.action_id))
            if self._filtered:
                olist.highlighted = min(prev, len(self._filtered) - 1)
            self._apply_theme_colors()

        def _current_item(self) -> Optional[ActionItem]:
            olist = self.query_one("#menu-pane", OptionList)
            idx = olist.highlighted
            if idx is None or idx < 0 or idx >= len(self._filtered):
                return None
            return self._filtered[idx]

        def _render_output_lines(self, lines: List[str], reset_scroll: bool = True) -> None:
            log = self.query_one("#output-pane", RichLog)
            for line in lines:
                log.write(line)
            if reset_scroll:
                log.scroll_home(animate=False)

        def _finish_worker(self) -> None:
            self._busy = False
            self._apply_theme_colors()

        def _execute_item(self, item: ActionItem, extra_arg: Optional[str] = None) -> None:
            if self._busy:
                self.query_one("#output-pane", RichLog).write("[info] Another action is still running...")
                return
            self._busy = True
            self._apply_theme_colors()
            log = self.query_one("#output-pane", RichLog)
            log.clear()
            mode = "DRY-RUN" if self._dry_run else "APPLY"
            log.write(f"=== {item.label} ({mode}) ===\n")
            log.write("[info] Running...")
            dry_snapshot = self._dry_run

            def _worker() -> None:
                _, output = run_core_action(script_path, item.action_id, dry_snapshot, extra_arg)
                def _apply() -> None:
                    out_log = self.query_one("#output-pane", RichLog)
                    out_log.clear()
                    out_log.write(f"=== {item.label} ({mode}) ===\n")
                    self._render_output_lines(output.splitlines(), reset_scroll=True)
                    self._finish_worker()
                self.call_from_thread(_apply)

            self.run_worker(_worker, thread=True, exclusive=True)

        def action_move_down(self) -> None:
            self.query_one("#menu-pane", OptionList).action_cursor_down()

        def action_move_up(self) -> None:
            self.query_one("#menu-pane", OptionList).action_cursor_up()

        def action_jump_top(self) -> None:
            olist = self.query_one("#menu-pane", OptionList)
            if self._filtered:
                olist.highlighted = 0

        def action_jump_bottom(self) -> None:
            olist = self.query_one("#menu-pane", OptionList)
            if self._filtered:
                olist.highlighted = len(self._filtered) - 1

        def action_focus_filter(self) -> None:
            self.query_one("#filter-input", Input).focus()

        def action_clear_filter(self) -> None:
            inp = self.query_one("#filter-input", Input)
            if inp.value:
                inp.value = ""
                self._filtered = list(ACTION_CATALOG)
                self._rebuild_menu()
            self.query_one("#menu-pane", OptionList).focus()

        def action_toggle_queue(self) -> None:
            item = self._current_item()
            if not item:
                return
            if item.action_id in self._queued:
                self._queued.remove(item.action_id)
            else:
                self._queued.append(item.action_id)
            self._rebuild_menu()

        def action_run_batch(self) -> None:
            if self._busy:
                self.query_one("#output-pane", RichLog).write("[info] Another action is still running...")
                return
            if not self._queued:
                self.query_one("#output-pane", RichLog).write("Queue is empty. Press Space to add items.")
                return
            queue_snapshot = list(self._queued)
            self._queued.clear()
            self._busy = True
            self._rebuild_menu()
            log = self.query_one("#output-pane", RichLog)
            log.clear()
            mode = "DRY-RUN" if self._dry_run else "APPLY"
            log.write(f"=== Running {len(queue_snapshot)} queued action(s) ({mode}) ===")
            dry_snapshot = self._dry_run

            def _worker() -> None:
                results: List[Tuple[str, str]] = []
                for aid in queue_snapshot:
                    _, output = run_core_action(script_path, aid, dry_snapshot)
                    results.append((aid, output))
                def _apply() -> None:
                    out_log = self.query_one("#output-pane", RichLog)
                    for aid, output in results:
                        out_log.write(f"\n--- {aid} ---")
                        for line in output.splitlines():
                            out_log.write(line)
                    out_log.scroll_home(animate=False)
                    self._finish_worker()
                self.call_from_thread(_apply)

            self.run_worker(_worker, thread=True, exclusive=True)

        def action_toggle_mode(self) -> None:
            self._dry_run = not self._dry_run
            self._apply_theme_colors()

        def action_cycle_theme(self) -> None:
            keys = list(BUILTIN_THEMES.keys())
            cur = self._theme_data.get("name", "nord")
            nxt = keys[(keys.index(cur) + 1) % len(keys)] if cur in keys else keys[0]
            self._theme_data = dict(BUILTIN_THEMES[nxt])
            self._apply_theme_colors()

        def action_open_help(self) -> None:
            self.push_screen(QuickHelpScreen())

        def action_open_detailed_help(self) -> None:
            self.push_screen(DetailedHelpScreen())

        def action_emergency_exit(self) -> None:
            # Immediate panic exit: cancels running background workers and exits cleanly with code 130.
            self.workers.cancel_all()
            self.exit(130)

        def action_open_editor(self) -> None:
            def _on_apply(updated: Optional[Dict[str, str]]) -> None:
                if updated:
                    self._theme_data = updated
                    self._apply_theme_colors()
            self.push_screen(ThemeEditorScreen(self._theme_data), _on_apply)

        @on(Input.Changed, "#filter-input")
        def _filter_changed(self, event: Input.Changed) -> None:
            q = event.value.strip().lower()
            if not q:
                self._filtered = list(ACTION_CATALOG)
            else:
                self._filtered = [
                    a for a in ACTION_CATALOG
                    if q in a.action_id or q in a.label.lower() or q in a.scope.lower()
                ]
            self._rebuild_menu()

        @on(Input.Submitted, "#filter-input")
        def _filter_submit(self) -> None:
            self.query_one("#menu-pane", OptionList).focus()

        def action_open_error_fixer(self) -> None:
            item = ACTION_CATALOG[0]
            self.push_screen(
                InputPromptScreen(
                    "Built-in Error Fixer (Offline)",
                    "Paste error message (leave blank for quick scan)",
                    "error",
                ),
                lambda val: self._execute_item(item, val) if val is not None else None,
            )

        def action_open_log_parser(self) -> None:
            item = next((a for a in ACTION_CATALOG if a.action_id == "log-parser"), None)
            if not item:
                return
            self.push_screen(
                LogInputScreen(),
                lambda val: self._execute_item(item, val) if val else None,
            )

        def action_open_file_manager(self) -> None:
            def _after_pick(chosen_path: Optional[str]) -> None:
                if not chosen_path:
                    return
                def _after_action(aid: Optional[str]) -> None:
                    if not aid:
                        return
                    target_item = next((a for a in ACTION_CATALOG if a.action_id == aid), None)
                    if target_item:
                        self._execute_item(target_item, chosen_path)
                self.push_screen(FileActionScreen(chosen_path), _after_action)
            self.push_screen(FileManagerScreen("any", "clCLEANER File Manager"), _after_pick)

        @on(OptionList.OptionSelected, "#menu-pane")
        def _option_selected(self) -> None:
            item = self._current_item()
            if not item:
                return
            if item.prompt_kind == "error":
                self.action_open_error_fixer()
            elif item.prompt_kind == "log":
                self.action_open_log_parser()
            elif item.prompt_kind in ("file", "any"):
                self.push_screen(
                    FileManagerScreen(item.prompt_kind, item.label),
                    lambda val: self._execute_item(item, val) if val else None,
                )
            elif item.prompt_kind == "port":
                self.push_screen(
                    InputPromptScreen("Inspect TCP Port", "Enter port (1-65535)", "port"),
                    lambda val: self._execute_item(item, val) if val else None,
                )
            elif item.prompt_kind == "path":
                self.push_screen(
                    InputPromptScreen(item.label, "Enter file or directory path", "path"),
                    lambda val: self._execute_item(item, val) if val else None,
                )
            else:
                self._execute_item(item)

    ClCleanerApp().run()
    return 0


# Entry point: reads CLI flags (--check-textual, --theme, --apply) and launches Textual or falls back.
def main(argv: List[str]) -> int:
    theme = dict(BUILTIN_THEMES["nord"])
    dry_run = True
    i = 0
    while i < len(argv):
        arg = argv[i]
        if arg in ("-v", "--version"):
            print(f"clCLEANER UI {VERSION}")
            return 0
        if arg == "--check-textual":
            return 0 if textual_available() else 1
        if arg == "--apply":
            dry_run = False
        elif arg == "--dry-run":
            dry_run = True
        elif arg in ("-t", "--theme") and i + 1 < len(argv):
            i += 1
            val = argv[i]
            if val in BUILTIN_THEMES:
                theme = dict(BUILTIN_THEMES[val])
            else:
                theme = load_theme_file(Path(val), theme)
        i += 1

    if not textual_available():
        sys.stderr.write(
            "clCLEANER: Python package 'textual' is not installed.\n"
            "Falling back to the zero-dependency Bash TUI or install Textual with:\n"
            "  python3 -m pip install 'textual>=0.80.0'\n"
        )
        return 2

    return launch_textual_app(theme, dry_run)


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
