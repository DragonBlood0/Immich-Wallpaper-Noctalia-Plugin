# Changelog

## 1.26.0

### Changed
- The **API key** setting is marked as a credential (`secret = true`): `noctalia config export
  --credentials omit` leaves it out and `--credentials blank` empties it, so a shared config no longer
  carries your key. (Plain `noctalia config export` still includes it, as Noctalia's default is `keep`.)
- **Requires Noctalia 5.5 or newer** (plugin API 47). Noctalia 5.4.x shows the plugin as incompatible;
  stay on 1.25.0 there or update Noctalia.

## 1.25.0

### Added
- **About** section at the bottom of the panel's settings page (⚙): the plugin version and the
  Immich server version ("Not connected" when offline). The plugin version is read from the
  installed `plugin.toml`, so it always shows the build that is actually running.

## 1.24.3

### Changed
- Preview and crop editor: the view buttons now read **Photo** and **On monitor**, and the editor's
  centre button reads **Center**. Noctalia shows no hover tooltips on plugin overlay layers (the
  preview is one), so these icon-only buttons gave no hint of what they do. Their tooltips are kept
  for when Noctalia supports them there.

### Fixed
- The panel's close (✕) button now has a "Close" tooltip; it was the only icon-only button without one.

## 1.24.2

### Fixed
- The panel was still disabled ("exceeded its CPU budget") on slow CPUs such as the Intel N150.
  Each panel rebuild is now about 3x cheaper (11 ms -> 3.4 ms with 55 wallpapers on a desktop CPU):
  - Two file-name helpers used Lua patterns that backtracked over the whole path. They ran for
    every wallpaper tile on every rebuild and took most of each tile's time. They now use plain
    searches, and the results are cached.
  - Which monitors show which photo is worked out once per rebuild instead of once per tile.
  - Filter checks and sort keys are computed once per wallpaper instead of on every comparison.
- The Favorites tooltip now matches the 1.24.1 behaviour of **Show system wallpapers**.

### Changed
- My wallpapers builds 48 tiles at first and loads more as you scroll, with a **Load more**
  button at the end, like the Immich library. Sorting, filters and counts still cover every file.

## 1.24.1

### Fixed
- **Show system wallpapers** is no longer greyed out while **Favorites** is on. In Favorites it now chooses
  whether your starred system wallpapers are listed along with the starred downloaded ones.

## 1.24.0

### Fixed
- The panel getting disabled ("disabled after repeated timeouts") on slower CPUs (seen on an Intel N150).
  Noctalia gives each plugin callback a small CPU budget; the panel used to rebuild its whole layout several
  times inside one callback (e.g. 3-4 times while starting the loads on open). Now a change only marks the panel
  dirty and it is rebuilt once, on the next frame, in its own callback. Opening is spread over frames too: the
  first frame only draws, the next starts the loads.
- The loading spinner turns at 10 frames per second and shows a still icon instead if rebuilding the panel is
  slow on this machine, so the animation can't push a slow CPU over the budget.

## 1.23.0

### Changed
- The loading indicator now spins. Noctalia's plugin UI can't rotate an icon, so the helper draws the `loader-2`
  icon in the theme's text colour at 12 angles (cached) and the panel steps through them while something is
  loading: searching, connecting, loading My wallpapers / Downloaded, and the connection test on the settings
  page. Without Pillow or Noctalia's icon font it falls back to the still icon.

## 1.22.0

### Fixed
- When the Immich server can't be reached, the plugin no longer keeps retrying in the background. Opening the
  panel now checks the connection first; if the server is down, unreachable or the address is wrong, the
  **Immich library** tab shows *No connection to the Immich server* with **Retry**, **My wallpapers** and
  **Open settings** buttons, and no further requests are made until you press Retry.
- An unreachable server is detected in about 4 seconds instead of waiting 30 seconds per request.
- **My wallpapers** keeps working normally while the server is offline.

## 1.21.0

First public release of **Immich Wallpapers**, a plugin for [Noctalia](https://noctalia.dev) v5.4+ (plugin API 40+).
Fully vibe coded with Claude Code; free to use, edit and fork (MIT).

### Immich library
- Smart search, file-name search, albums, recent and random photos, Immich favorites only.
- Filters: colour, minimum resolution (or match monitor), aspect ratio (or match monitor); hidden albums.
- Sort by color, aspect ratio or resolution, ascending or descending.
- Heart button to favorite or unfavorite photos on the Immich server.

### My wallpapers
- Downloaded Immich wallpapers (stored locally in `~/Pictures/Immich-Wallpapers` by default).
- "Show system wallpapers" toggle mixes in your own wallpaper folder; **Add images…** imports more.
- Local favorites (stars), separate from Immich, with a Favorites view; favorites are listed first.
- The same sorting and filters as the library, applied to the local files.
- Delete removes local files only, never anything on the Immich server.

### Preview and editor
- Full-image preview, or preview on a chosen monitor.
- **Edit image**: crop for a specific monitor with mouse drag (pan), wheel (zoom) and sliders, with a live preview.
- **Apply to** a single monitor or all monitors.
- Optional upscaling with [Upscayl](https://upscayl.org) (2×/3×/4×, any installed model).

### Other
- Monitor cards show what each display is showing, with a favorite star.
- Downloads from the old default folder (`<wallpaper folder>/Immich`) are moved to the new default once.
