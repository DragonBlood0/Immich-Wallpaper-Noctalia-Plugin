#!/usr/bin/env bash
# Remove the Immich Wallpapers plugin installed by install.sh.
#
#   ./uninstall.sh                 remove from ~/.local/share/noctalia/local-plugins
#   ./uninstall.sh --dir <folder>  remove from <folder>/immich-wallpapers
#   ./uninstall.sh --purge         also delete cached thumbnails and the plugin's
#                                  saved panel state / connection file
#
# Downloaded wallpapers (the Immich folder in your wallpaper directory) are never
# deleted. Plugin settings stay in Noctalia's settings.toml.
set -euo pipefail

PLUGIN_ID="ryuo/immich-wallpapers"
PLUGIN_DIR_NAME="immich-wallpapers"
PLUGINS_ROOT="${XDG_DATA_HOME:-$HOME/.local/share}/noctalia/local-plugins"
PURGE=false

ok() { printf '  \033[32m✓\033[0m %s\n' "$*"; }
die() {
  printf '  \033[31m✗\033[0m %s\n' "$*" >&2
  exit 1
}

while [ $# -gt 0 ]; do
  case "$1" in
    --dir)
      [ $# -ge 2 ] || die "--dir needs a folder"
      PLUGINS_ROOT="$2"
      shift 2
      ;;
    --purge)
      PURGE=true
      shift
      ;;
    -h | --help)
      sed -n '2,11p' "$0" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *) die "unknown option: $1 (see --help)" ;;
  esac
done

[ -d "$PLUGINS_ROOT" ] && PLUGINS_ROOT="$(cd "$PLUGINS_ROOT" && pwd)"
DEST="$PLUGINS_ROOT/$PLUGIN_DIR_NAME"
running=false
noctalia msg plugins source list >/dev/null 2>&1 && running=true

if $running; then
  noctalia msg plugins disable "$PLUGIN_ID" >/dev/null 2>&1 || true
  ok "Disabled $PLUGIN_ID"
fi

if [ -f "$DEST/plugin.toml" ] && grep -q "\"$PLUGIN_ID\"" "$DEST/plugin.toml"; then
  rm -rf "$DEST"
  ok "Removed $DEST"
else
  echo "  - No plugin found at $DEST"
fi

# Drop the source if this was the only plugin in that folder.
if $running && [ -d "$PLUGINS_ROOT" ] && [ -z "$(ls -A "$PLUGINS_ROOT")" ]; then
  name="$(noctalia msg plugins source list | awk -v loc="$PLUGINS_ROOT" '$2 == "path" && $3 == loc { print $1; exit }')"
  if [ -n "$name" ]; then
    noctalia msg plugins source remove "$name" >/dev/null
    ok "Removed plugin source '$name'"
  fi
  rmdir "$PLUGINS_ROOT" 2>/dev/null || true
fi

if $PURGE; then
  rm -rf "${XDG_CACHE_HOME:-$HOME/.cache}/noctalia/immich-wallpapers"
  rm -rf "${NOCTALIA_STATE_HOME:-${XDG_STATE_HOME:-$HOME/.local/state}/noctalia}/plugins/data/ryuo/immich-wallpapers"
  ok "Deleted cached thumbnails and saved plugin state"
fi

echo "Done. Remove the widget from your bar if it is still listed there."
