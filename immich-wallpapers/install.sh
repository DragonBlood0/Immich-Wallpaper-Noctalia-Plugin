#!/usr/bin/env bash
# Install (or update) the Immich Wallpapers plugin for Noctalia v5.
#
#   ./install.sh                 install into ~/.local/share/noctalia/local-plugins
#   ./install.sh --dir <folder>  install into <folder>/immich-wallpapers instead
#
# What it does:
#   1. copies this plugin folder to <plugins folder>/immich-wallpapers
#   2. registers <plugins folder> with Noctalia as a local "path" plugin source
#      (once; an existing source for the same folder is reused)
#   3. enables the plugin (restarting it when updating, so new text is loaded)
#
# Your plugin settings (server URL, API key, ...) are kept across updates.
set -euo pipefail

PLUGIN_ID="ryuo/immich-wallpapers"
PLUGIN_DIR_NAME="immich-wallpapers"
SOURCE_NAME="local-plugins"
PLUGINS_ROOT="${XDG_DATA_HOME:-$HOME/.local/share}/noctalia/local-plugins"

# Files that make up the plugin (everything else in the folder is ignored).
PLUGIN_FILES=(plugin.toml common.luau panel.luau preview.luau widget.luau service.luau README.md LICENSE install.sh uninstall.sh scripts translations)

bold() { printf '\033[1m%s\033[0m\n' "$*"; }
ok() { printf '  \033[32m✓\033[0m %s\n' "$*"; }
warn() { printf '  \033[33m!\033[0m %s\n' "$*"; }
die() {
  printf '  \033[31m✗\033[0m %s\n' "$*" >&2
  exit 1
}

usage() {
  sed -n '2,13p' "$0" | sed 's/^# \{0,1\}//'
  exit 0
}

while [ $# -gt 0 ]; do
  case "$1" in
    --dir)
      [ $# -ge 2 ] || die "--dir needs a folder"
      PLUGINS_ROOT="$2"
      shift 2
      ;;
    -h | --help) usage ;;
    *) die "unknown option: $1 (see --help)" ;;
  esac
done

SRC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PLUGINS_ROOT="$(mkdir -p "$PLUGINS_ROOT" && cd "$PLUGINS_ROOT" && pwd)"
DEST="$PLUGINS_ROOT/$PLUGIN_DIR_NAME"

bold "Immich Wallpapers for Noctalia"

# ── Checks ────────────────────────────────────────────────────────────────────
[ "$(id -u)" -ne 0 ] || die "run this as your normal user, not root"
[ -f "$SRC_DIR/plugin.toml" ] || die "plugin.toml not found next to install.sh"
command -v noctalia >/dev/null 2>&1 || die "'noctalia' not found. This plugin needs Noctalia v5 (https://noctalia.dev)"
command -v python3 >/dev/null 2>&1 || die "'python3' not found. Install it with your package manager (e.g. 'sudo pacman -S python')"
noctalia msg plugins source list >/dev/null 2>&1 ||
  die "Noctalia is not running (or too old). Start Noctalia, then run this script again"
ok "Noctalia and python3 found"
python3 -c 'import PIL' >/dev/null 2>&1 ||
  warn "Pillow is not installed: everything works except the crop editor (install python-pillow / pip install pillow)"

# ── Copy files ────────────────────────────────────────────────────────────────
updating=false
[ -d "$DEST" ] && updating=true

if [ "$SRC_DIR" != "$DEST" ]; then
  mkdir -p "$DEST"
  for item in "${PLUGIN_FILES[@]}"; do
    [ -e "$SRC_DIR/$item" ] || continue
    rm -rf "${DEST:?}/$item"
    cp -r "$SRC_DIR/$item" "$DEST/$item"
  done
  chmod +x "$DEST/scripts/immich.py"
  find "$DEST" -name '__pycache__' -type d -prune -exec rm -rf {} +
  ok "Copied plugin to $DEST"
else
  ok "Plugin is already in place at $DEST"
fi

# ── Register the plugin folder as a Noctalia plugin source ────────────────────
# `source list` prints: <name> <type> <location>
existing_name="$(noctalia msg plugins source list | awk -v loc="$PLUGINS_ROOT" '$2 == "path" && $3 == loc { print $1; exit }')"
if [ -n "$existing_name" ]; then
  SOURCE_NAME="$existing_name"
  ok "Using existing plugin source '$SOURCE_NAME' ($PLUGINS_ROOT)"
else
  # Pick a free source name.
  base="$SOURCE_NAME"
  n=2
  while noctalia msg plugins source list | awk '{ print $1 }' | grep -qx "$SOURCE_NAME"; do
    SOURCE_NAME="$base-$n"
    n=$((n + 1))
  done
  noctalia msg plugins source add "$SOURCE_NAME" path "$PLUGINS_ROOT" >/dev/null
  ok "Added plugin source '$SOURCE_NAME' ($PLUGINS_ROOT)"
fi

# Wait briefly for Noctalia to pick the plugin up.
listed=""
for _ in 1 2 3 4 5 6 7 8 9 10; do
  listed="$(noctalia msg plugins list | awk -v id="$PLUGIN_ID" '$1 == id')"
  [ -n "$listed" ] && break
  sleep 0.5
done
[ -n "$listed" ] || die "Noctalia did not list $PLUGIN_ID. Try 'noctalia msg config-reload' and run the script again"

# The same id coming from a different source (e.g. an older manual install)?
other_source="$(printf '%s\n' "$listed" | sed -n 's/.*\[\(.*\)\].*/\1/p' | head -n1)"
if [ -n "$other_source" ] && [ "$other_source" != "$SOURCE_NAME" ]; then
  warn "Noctalia loads $PLUGIN_ID from source '$other_source', not '$SOURCE_NAME'."
  warn "Remove the old copy with: noctalia msg plugins source remove $other_source"
fi

# ── Enable ────────────────────────────────────────────────────────────────────
if printf '%s\n' "$listed" | grep -qw enabled; then
  # Restart so updated translations and manifest changes are picked up.
  noctalia msg plugins disable "$PLUGIN_ID" >/dev/null
  sleep 0.5
fi
noctalia msg plugins enable "$PLUGIN_ID" >/dev/null
ok "Enabled $PLUGIN_ID"

echo
if $updating; then
  bold "Updated! Your settings were kept."
else
  bold "Installed! Next steps:"
  cat <<EOF
  1. In Immich: Account Settings → API Keys → New API Key, with at least
     asset.read, asset.view, asset.download and album.read
     (add asset.update for the favorite button, and user.read and
     server.about to show your name and server version).
  2. In Noctalia: Settings → Plugins → Immich Wallpapers → settings (gear),
     then enter your Server URL and API Key.
  3. Add the "Immich Wallpapers" widget to your bar (Settings → Bar → add widget),
     or open the browser with:
       noctalia msg panel-toggle $PLUGIN_ID:browser
EOF
fi
