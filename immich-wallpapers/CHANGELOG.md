# Changelog

## 1.32.1

### Fixed
- **Recently added** moved a photo to the front when it was edited (cropped or upscaled), or when its original had
  been deleted and was downloaded again. It now uses only when the original was first downloaded, which the plugin
  remembers (in `added-times.json` in its cache folder). Photos whose original was never on this computer (only
  edits) sort last.

## 1.32.0

### Changed
- Favorites no longer always come first in My wallpapers: each sort now orders everything. To see starred
  wallpapers first, pick the new **Favorites** sort (the Favorites button still shows only the starred ones).

### Added
- New sorts in **My wallpapers**:
  - **Favorites**: starred wallpapers first, newest first within each group.
  - **Recently added**: when each file was downloaded or added on this computer (not the photo's date in Immich).
  - **Recently applied**: when each wallpaper was last put on a monitor, whether from this plugin, Noctalia's own
    wallpaper panel or the command line. Crops and upscales count for their original. The history starts with
    what is showing when this version first runs.
- **Clear history**: with Recently applied selected, a button next to the wallpaper count clears the history
  (asks first).

## 1.31.1

### Changed
- Video performance mode: **Normal** is now the default, and the *Auto* choice is gone (it picked Low-end on
  4-thread machines such as the Intel N150, where playback got choppier). If you had Auto, you get Normal.
- **Low-end no longer lowers the frame rate**: its lighter copy (for 4K or unusual codecs) is scaled to the screen
  and converted to H.264 but keeps the video's own frame rate. Copies made by 1.31.0 (always 30 fps) are deleted
  and remade as needed.

### Added
- **Limit to 30 fps** toggle, separate from the performance mode: in each video's editor (Performance row) and as
  the **Limit Video Wallpapers to 30 fps** setting (off by default). A video above 30 fps then plays from a 30 fps
  copy made once in the background.

## 1.31.0

### Added
- **Background downloads with cancel**: downloads now run in the plugin's service, so several can run at once and
  they continue after the panel or preview closes. **Download** and **Set as wallpaper** in the preview (also while
  editing) show a "Downloading…" notification; Set as wallpaper closes the preview at once and sets the wallpaper
  when the download finishes.
- Running downloads appear **first in My wallpapers** with their thumbnail, progress (e.g. 12.3 / 147.6 MB) and a
  **×** to cancel; the preview's Download button has a cancel button too. Cancelling leaves no partial file.
- **Performance mode for video wallpapers** (low-end laptops such as the Intel N150), **per video** in the video
  editor's new **Performance** row and as a default in the settings (**Video Wallpaper Performance**):
  *Normal*, *Smooth* (lighter rendering, safe hardware decoding, drops late frames instead of stalling) or
  *Low-end* (Smooth, plus a lighter copy of 4K / high-frame-rate / unusual-codec videos: screen size, 30 fps,
  H.264, made once in the background with VA-API when available). The default, *Auto*, uses Low-end on machines
  with 4 CPU threads or fewer and Normal otherwise.

## 1.30.0

### Added
- Download progress in size: while a photo or video downloads (the Download button, Set as wallpaper, or the
  preview's full-size load), its tile caption and the preview show e.g. **12.3 / 50.0 MB** (or GB for very
  large files; just the amount so far if the server sends no size).

### Fixed
- Large files timed out: downloads were cut off after 60 seconds, so a big original or video on a slower
  connection failed. They now run in the background with no time limit; a connection that stops sending data
  for 30 seconds still fails. A download also keeps going if the panel or preview closes meanwhile.

## 1.29.3

### Changed
- **Landscape Photos Only** is now off by default, so portrait photos show in the Immich library unless you
  turn it on. If you set it yourself before, your choice is kept.

## 1.29.2

### Fixed
- **All types** in the Immich library showed only photos: the type was not passed on to the helper, which
  then used its default (images). It now searches photos and videos together; **Images** and **Videos**
  are unchanged.

### Changed
- A help text's example monitor name is now generic.

## 1.29.1

### Changed
- The resolution filter's **≥ / = / ≤** button is always filled with the theme's primary color, so it reads
  as a button in every mode.
- The **Layout** setting (was Editor Layout) now covers the whole plugin. In the compact layout (automatic on
  screens narrower than 1700 px) the panel uses narrower dropdowns, hides the "Sort" label and shows
  **Add images** as an icon button (name in its tooltip), so nothing runs past the panel's edge on laptops.
  The preview's editor keeps its compact layout as before.

### Fixed
- **Add images…** in My wallpapers ran a little past the panel's edge in the normal layout: that row's
  dropdowns are slightly narrower, so it lines up with the rest.

## 1.29.0

### Added
- Resolution filter options below Full HD: **≥ 1280×720 (HD)**, **≥ 1366×768** and **≥ 1600×900 (HD+)**,
  in the Immich library and in My wallpapers. 1920×1080 is now labelled Full HD.
- A mode button beside the resolution filter, clicked to cycle: **≥** the chosen resolution or larger (as
  before), **=** exactly that resolution, **≤** that resolution or smaller (also for your monitor's
  resolution). The dropdown's labels follow the mode, and each tab remembers its choice.

## 1.28.2

### Fixed
- Upscaling a photo in the editor and then pressing **Set as wallpaper** (with or without **Done**) still set
  the non-upscaled look: opening the editor gives each monitor a 100% centred crop, and that untouched crop
  was rendered at screen size instead of using the upscaled file. An untouched crop now counts as no crop
  (when Noctalia's fill mode is crop, which shows it the same way), so the monitor gets the upscaled file
  itself, and a single click on the tile later applies it again.

## 1.28.1

### Fixed
- A photo that was only upscaled (not cropped) was set as the original again on a single click. Every
  **Set as wallpaper** from the preview now records each monitor's last edit, and a click applies it: a
  crop, or the upscaled copy. Setting the plain original clears that monitor's edit.

### Changed
- The hidden `.crops/` folders are now `.edited/` (download folder and your own wallpapers folder). They hold
  the last edit per monitor: crops, and upscaled copies as hard links (no extra space). Existing crops are
  moved over when the plugin starts, and wallpapers using them are re-pointed.

## 1.28.0

### Changed
- The download folder is split: photos go to `Photos/`, videos and animated GIFs to `Videos/`, each with
  hidden `.crops/` and `.upscaled/` folders (crops and upscales of Immich photos used to sit next to the
  originals). Existing downloads are sorted into the new layout when the plugin starts, and monitors or video
  wallpapers using a moved file are pointed at its new place (also after an interrupted run).
- Clicking a photo you cropped before sets the crop (per monitor; monitors without one get the original),
  in My wallpapers and on its library tile once downloaded. Editing still starts from the original, now with
  the previous crop already set (read back from the crop file).

## 1.27.2

### Fixed
- The preview and its editors were cut off on smaller screens: the video editor's rows weren't counted when
  sizing the monitor view, and the bars had fixed minimum widths. The photo and monitor views now leave room
  for every row of the bar or editor below them (plain preview, photo editor and video editor).

### Added
- **Editor Layout** setting: *Automatic* (default: the compact layout on screens narrower than 1700 px),
  *Compact* or *Wide*. Compact puts the position sliders and the photo's buttons on their own rows and never
  makes the editor wider than the screen.

## 1.27.1

### Fixed
- Video wallpapers did nothing after updating from 1.26 (no error either): Noctalia kept the old background
  service running after the update ("reconfigured in place"), and the old service doesn't know video
  requests. The panel now checks the service's version when it opens and, if it is older, reloads the plugin
  once by itself (a playing video keeps playing). If that doesn't help, it asks you to restart Noctalia.

## 1.27.0

### Added
- **Video and GIF wallpapers**, played with [mpvpaper](https://github.com/GhostNaN/mpvpaper):
  - **Type filter** next to Apply to, in both tabs: All types / Images / Videos (library starts on Images,
    My wallpapers on All types). GIFs count as images, as in Immich, but play animated.
  - My wallpapers lists videos (mp4, webm, mov, mkv, m4v, avi) and GIFs from both folders, and **Add images…**
    accepts them.
  - Tiles show a film / GIF mark, and videos their length.
  - The preview plays videos and GIFs, muted and looping, also in the monitor view with the chosen fill (and
    crop): local files directly, Immich library videos streamed without downloading (through a local relay that
    adds the API key, so it is never on a command line). They are downloaded only when set as wallpaper.
  - Clicking one plays it on the chosen monitor(s): looping, muted by default, filled like Noctalia's fill mode.
    Noctalia's own wallpaper there becomes a still frame of the video (so the theme colours follow it) and is
    hidden while the video plays.
  - Setting any other wallpaper on that monitor, from anywhere, stops the video. Videos are restored after a
    Noctalia restart or a monitor reconnect.
  - **Edit video** in the preview (or double-click a video tile): volume with mute, and the fill type
    (Default, Fill, Fit, Stretch, Center), remembered per video.
  - In Fill mode a video can be cropped like a photo: drag to move it, scroll to zoom (100–500%), or use the
    sliders. The wallpaper shows exactly that part (mpv `video-zoom` / `video-pan`).
  - New settings: **Play Sound of Video Wallpapers** (off) and **Pause Video Wallpapers When Hidden** (on).
  - New IPC events: `set-live "<monitor|all> <path>"` and `stop-live`.
  - Needs `mpvpaper` (AUR) and `ffmpeg`; everything else works without them.

- **Download** button in the Immich library (each tile and the preview bar) for photos and videos: saves to the
  download folder without applying; downloaded items get a check mark and their previews use the local file.

### Changed
- Counts in My wallpapers say "wallpapers" (they include videos), and the library says "videos" in video mode.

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
