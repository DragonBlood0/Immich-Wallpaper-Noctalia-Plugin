# Immich Wallpapers

Pick wallpapers straight from your [Immich](https://immich.app) photo library. Search with Immich's smart search
("snowy forest at dawn"), by file name, by album, or browse recent and random photos, optionally limited to your
Immich favorites. Sort the results by color, aspect ratio or resolution, then click one to set it on all monitors or
on a specific monitor. Videos and animated GIFs (from Immich or your own folders) can be set as moving wallpapers too,
played with [mpvpaper](https://github.com/GhostNaN/mpvpaper).

> [!CAUTION]
> **Fully vibe coded.** This plugin was written entirely with AI assistance (Claude Code). Everyone is free to use,
> edit, fork, share or do whatever they like with it (MIT licensed, see [LICENSE](LICENSE)).

## Installation

**Requirements:** [Noctalia](https://noctalia.dev) v5.5 or newer (plugin API 47+) (the native shell, not the QML `noctalia-shell` 4.x),
`python3`, and an Immich server (tested with Immich 3.4).

### Install from the plugin source (recommended)

This repository is a Noctalia plugin source, so Noctalia can install the plugin and keep it updated by itself.
With Noctalia running:

```sh
noctalia msg plugins source add immich-wallpapers git https://github.com/DragonBlood0/Immich-Wallpaper-Noctalia-Plugin
noctalia msg plugins enable ryuo/immich-wallpapers
```

**Or from the Settings window:**

1. Open Noctalia **Settings → Plugins** and select **Sources**.
2. Click **+ Add Source**. In the *Add Plugin Source* dialog:
   - **Kind:** Git
   - **Source ID:** `immich-wallpapers`
   - **Location:** `https://github.com/DragonBlood0/Immich-Wallpaper-Noctalia-Plugin`
3. Click **+ Add Source**.
4. Select **Plugins**, find **Immich Wallpapers** and switch it on. If it isn't listed yet, run
   `noctalia msg plugins enable ryuo/immich-wallpapers` once; Noctalia downloads the source when a plugin from it is
   enabled.

Updates arrive automatically: Noctalia checks its git sources on startup and every 6 hours (unless
`[plugins].auto_update` is set to `"none"` or `"official"`). To update right away:

```sh
noctalia msg plugins update immich-wallpapers
```

### Install from a release

If you'd rather not add a source, download `immich-wallpapers-<version>.tar.gz` (or `.zip`) from the
[Releases](https://github.com/DragonBlood0/Immich-Wallpaper-Noctalia-Plugin/releases) page, extract it, and with Noctalia running:

```sh
cd ~/Downloads/immich-wallpapers
./install.sh
```

The script copies the plugin to `~/.local/share/noctalia/local-plugins/immich-wallpapers`, registers that folder with
Noctalia as a local plugin source, and enables the plugin. Nothing is downloaded and no root access is needed. Use
`./install.sh --dir <folder>` to keep it somewhere else. You can delete the extracted folder afterwards; the
installed copy keeps `install.sh` and `uninstall.sh`. This copy does not update by itself.

### Setting up

However you installed it, connect it to your Immich server once:

#### 1. Create an Immich API key

1. Open your Immich server in a browser and sign in.
2. Click your profile picture (top right) → **Account Settings**.
3. Open **API Keys** and click **New API Key**.
4. Give it a name (e.g. `Noctalia wallpapers`) and tick these permissions:

   | Permission | Needed for |
   |---|---|
   | `asset.read` | searching (smart, file name, recent, random) and photo details |
   | `asset.view` | thumbnails and previews |
   | `asset.download` | downloading the full photo to set as wallpaper |
   | `album.read` | the album list and searching inside an album |
   | `user.read` | showing your name in the panel header (optional) |
   | `asset.update` | the heart button that favorites photos in Immich (optional) |

   Nothing else is needed; the plugin never deletes or uploads anything on the server.
5. Click **Create** and **copy the key now**: Immich shows it only once. (Lost it? Delete it and make a new one.)

#### 2. Enter the server and key in Noctalia

1. Open the plugin's settings: Noctalia **Settings → Plugins → Plugins → Immich Wallpapers**, or run
   `noctalia msg settings-open-plugin ryuo/immich-wallpapers`.
2. **Server URL**: the address you open Immich at, for example `https://photos.example.com` or
   `http://192.168.1.20:2283` (with or without a trailing `/api`).
3. **API Key**: paste the key from step 1.
4. Only if your server uses a self-signed HTTPS certificate: switch on **Allow Self-Signed Certificates**.
5. As soon as the URL and key are filled in (and whenever you change them), the plugin tests the connection and shows
   the result as a notification: your name and Immich version on success, or what went wrong, such as a wrong URL
   or a missing permission.

The key is stored only on this computer, in the plugin's settings.

#### 3. Add the bar widget and start

1. Add the **Immich Wallpapers** widget to your bar: **Settings → Bar → add widget**.
2. Click it to open the browser (or run `noctalia msg panel-toggle ryuo/immich-wallpapers:browser`).
3. In **Immich library**, type something like `snowy forest` and press Enter, pick the monitor under **Apply to**,
   and click a photo to set it as your wallpaper. It is downloaded to `~/Pictures/Immich-Wallpapers` and shows up
   under **My wallpapers** from then on.

The other settings (download folder, image quality, landscape only, minimum width, results per page, close after
applying) are optional; see [Settings](#settings).

### Manual install

Everything `install.sh` does can be done by hand. No root access is needed.

1. **Download the release.** Open the [Releases](https://github.com/DragonBlood0/Immich-Wallpaper-Noctalia-Plugin/releases) page, download
   `immich-wallpapers-<version>.tar.gz` (or the `.zip`) from the latest release, and extract it:

   ```sh
   cd ~/Downloads
   tar -xzf immich-wallpapers-<version>.tar.gz     # or: unzip immich-wallpapers-<version>.zip
   ```

   This gives you an `immich-wallpapers` folder. You don't need to clone this repository.

2. **Copy it into a plugins folder.** Any folder works; this is the one the script uses:

   ```sh
   mkdir -p ~/.local/share/noctalia/local-plugins
   cp -r immich-wallpapers ~/.local/share/noctalia/local-plugins/
   chmod +x ~/.local/share/noctalia/local-plugins/immich-wallpapers/scripts/immich.py
   ```

   The folder must contain `plugin.toml` directly, i.e.
   `~/.local/share/noctalia/local-plugins/immich-wallpapers/plugin.toml`.

3. **Tell Noctalia about the plugins folder** (with Noctalia running). The source points at the folder that
   *contains* `immich-wallpapers`, not at the plugin folder itself:

   ```sh
   noctalia msg plugins source add local-plugins path ~/.local/share/noctalia/local-plugins
   ```

   Skip this if `noctalia msg plugins source list` already shows that folder.

4. **Enable the plugin:**

   ```sh
   noctalia msg plugins list | grep immich      # should show ryuo/immich-wallpapers
   noctalia msg plugins enable ryuo/immich-wallpapers
   ```

   If it isn't listed, run `noctalia msg config-reload` and try again.

5. **Set it up** as described in [Setting up](#setting-up).

To update manually, download the new release and replace the files in the plugin folder with it (your settings live elsewhere and
are kept), then run `noctalia msg plugins disable ryuo/immich-wallpapers` and
`noctalia msg plugins enable ryuo/immich-wallpapers` to reload it.

To uninstall manually:

```sh
noctalia msg plugins disable ryuo/immich-wallpapers
rm -rf ~/.local/share/noctalia/local-plugins/immich-wallpapers
noctalia msg plugins source remove local-plugins   # only if nothing else is in that folder
```

### Updating

- **Plugin source:** automatic, or `noctalia msg plugins update immich-wallpapers`.
- **Release:** extract the new version and run `./install.sh` again.

Your settings, hidden albums and other choices are kept either way.

### Uninstalling

Installed from the plugin source:

```sh
noctalia msg plugins disable ryuo/immich-wallpapers
noctalia msg plugins source remove immich-wallpapers
```

Installed from a release:

```sh
cd ~/.local/share/noctalia/local-plugins/immich-wallpapers
./uninstall.sh            # remove the plugin (and its source, if nothing else is in that folder)
./uninstall.sh --purge    # also delete cached thumbnails and saved panel state
```

Wallpapers you already downloaded are never deleted.

## Plugin

| Field | Value |
| --- | --- |
| ID | `ryuo/immich-wallpapers` |
| Panel | `ryuo/immich-wallpapers:browser` |
| Bar widget | `immich` |
| Service | `service` |

## Usage

Click the **Immich Wallpapers** widget in your bar, or open the browser with:

```sh
noctalia msg panel-toggle ryuo/immich-wallpapers:browser
```

Pick a search mode, type a query and press Enter. Choose the monitor under **Apply to**, then click a photo.
The photo on the selected monitor is outlined and labelled *Current wallpaper*.

- **Full-size preview**: click (left or right) the expand icon under a photo. The photo zooms in over the whole
  screen, uncropped, at its real pixel size, or scaled down only as far as needed to fit (the bar under it says
  which). It starts from the thumbnail and sharpens once the full-resolution file has downloaded. **Set as
  wallpaper** applies it to the monitor chosen under **Apply to**; click anywhere else to close and return to the
  browser. (Noctalia's panels can't take right clicks on images, hence the small button.)

- **Preview → On monitor** (monitor button in the preview bar): draws the target monitor in its real aspect ratio
  with the photo filled the way Noctalia's wallpaper fill mode (`crop`, `fit`, `stretch`) will fill it, and says how
  much gets cropped and whether it will be upscaled. When applying to all monitors, tabs above it switch monitors.
  The preview button always opens the whole photo; double-click opens the crop editor.
- **Click a photo** (either tab) to set it as wallpaper; **double-click** it to open the full-size preview in the
  crop editor instead (nothing is applied until you press **Set as wallpaper** there).
  A photo you edited before is set **as edited**: on each monitor its last edit there (a crop, or the upscaled
  copy if you only upscaled it; other monitors get the original), also from its Immich library tile once
  downloaded. Setting the plain original from the preview clears that monitor's edit. Videos likewise keep their saved fill, crop and
  volume. Editing (the edit button or double-click) always starts from the **original**, with the previous crop
  already set, so you can adjust it instead of starting over.
- **Preview → Edit image**: zoom (100%, where the photo exactly fills the monitor, up to 500%) and pan the photo inside the monitor's aspect
  ratio: **drag the photo with the mouse** to move it and **scroll the wheel** to zoom in and out around the pointer,
  or use the sliders under the monitor; the monitor shows the exact result live as you go. **Set as wallpaper** then
  crops the downloaded original to the monitor's exact resolution (`immich_<id>_crop-<monitor>-….jpg` in
  `Photos/.edited` of the download folder) and uses that file. **Apply to** at the top picks the monitor (or all monitors). Crops are per
  monitor: with all monitors, use the **Crop for** buttons to crop each one (monitors you don't crop get the normal photo).
  Needs Pillow (`python-pillow` on Arch, or `pip install pillow`).
- **Upscale (Upscayl)**: the editor's second row upscales the photo with the [Upscayl](https://upscayl.org) app's
  AI engine before you crop or apply. Click the model name to step through Upscayl's models (right-click goes back),
  pick 2×, 3× or 4× (the scale the monitor needs at the current zoom is suggested), then **Upscale**. The editor then
  works from the upscaled copy, saved in a hidden `.upscaled` folder next to the original and reused next time;
  **Use original** switches back. Finds Upscayl as a Flatpak (`flatpak install flathub org.upscayl.Upscayl`), a
  system package or `/opt/Upscayl`; set `UPSCAYL_BIN` to point at another `upscayl-bin`. Deleting a downloaded photo
  or trashing one of your own also removes its upscaled copies.
- **Tabs**: **My wallpapers** and **Immich library** sit at the very top of the browser. My wallpapers shows
  **Wallpapers** (photos downloaded from Immich, marked **Local**: they live on this computer); the **Show system
  wallpapers** switch adds your own wallpapers folder to the same list (favorites first), together with **Add images**.
  **Favorites** shows the starred wallpapers: downloaded ones, plus your system wallpapers while **Show system wallpapers** is on. The same sorts as the library (Default = newest first,
  Color from each thumbnail's average colour, Aspect ratio, Resolution, plus reverse) order the list, plus three of its
  own: **Favorites** (starred wallpapers first, newest first within each group; before 1.32.0 favorites always came
  first), **Recently added** (when the file was downloaded or added on this computer, not the photo's
  date in Immich; from the file's creation time, falling back to its modification time on filesystems that don't
  record it. For Immich downloads only the original counts, never a crop or upscale, and the first time it was seen
  is remembered, so editing it or re-downloading its original doesn't make it new; one whose original was never on
  this computer sorts last) and **Recently applied** (when it was last put on a monitor, from this plugin, Noctalia's wallpaper panel
  or the command line; a crop or upscale counts for its original, a video for itself; never-applied ones follow).
  The applied history is kept in `applied-history.json` in the plugin's data directory (up to 1000 wallpapers) and
  starts with what is showing when 1.32.0 first runs; the **clear history** button next to the wallpaper count (shown
  with that sort) empties it after a confirmation.
  The library's filters (colour, minimum resolution, aspect ratio, clear) work here too, on the local files.
- **Favorites**: the star under a wallpaper (Wallpapers or System wallpapers, and on the monitor cards at the top)
  marks it as a favorite inside the plugin only, separate from Immich favorites. **Favorites** in My wallpapers
  shows the starred ones from both lists together. Deleting a downloaded wallpaper only removes the local files
  (the original, its crops and upscaled copies), never the photo on the Immich server.
- **System wallpapers** (the Show system wallpapers switch in My wallpapers): your own images (jpg, png, webp, bmp),
  videos and GIFs from your Noctalia wallpaper folder, or the folder set in **My Wallpapers Folder**; the Immich
  download folder and hidden folders are left out, subfolders one level deep are included. **Add images…** opens a
  file chooser (zenity, kdialog or yad) and copies the picked images or videos in. Click to set, double-click for the crop editor (edits go to a hidden `.edited` folder there), trash
  button moves a file to the trash (asks first; not while in use).
- **Wallpapers** (My wallpapers, marked Local): every photo saved in the download folder, newest first, one
  tile per photo. Crops made in the preview are never listed separately: they belong to their photo's tile, which
  always points at the original (re-downloaded if only crops are left). Click one to set the original right away,
  open its full-size preview (crop editing works there too), favorite it, or delete it (asks first; removes the
  original and its crops; photos in use as a wallpaper, or with a crop in use, can't be deleted). Shows the file count, total size and an
  **Open folder** button.
- **Now showing** (top of the panel) shows the current wallpaper of every monitor with the monitor's name and real
  resolution (read from `hyprctl`, `wlr-randr` or `niri`, so fractional scaling is handled). Click a monitor to
  apply new wallpapers to it only; click it again to go back to all monitors. Immich wallpapers get a star there: the
  Downloaded favorite (plugin only), not the Immich heart.
- **Unfavoriting asks first**: clicking a filled heart (library tile or preview) shows "Unfavorite?" with
  confirm / cancel; favoriting is immediate.
- **Favorites** (search row) limits every mode to photos favorited in Immich. The heart under each tile (and in the
  full-size preview) favorites or unfavorites the photo in Immich itself; this needs `asset.update` on the API key.
- **Filters** (row under the monitor picker):
  - **Color**: click a swatch (red, orange, yellow, green, teal, blue, purple, pink, brown, white, grey, black) to show
    only photos whose average color falls in that family; click it again, or the crossed-out palette, for any color.
    The color comes from each photo's Immich thumbhash, so it reflects the overall tone of the photo.
  - **Resolution**: at least 1280×720 (HD), 1366×768, 1600×900 (HD+), 1920×1080, 2560×1440, 3440×1440, 4K, 5K, or at least your monitor's resolution. The button beside it cycles the mode: that size or larger (≥), exactly that size (=), or that size or smaller (≤).
  - **Aspect ratio**: 16:9, 16:10, 21:9, 32:9, 3:2, 4:3, 1:1, 9:16, or the same shape as your monitor. An aspect ratio
    filter overrides *Landscape Photos Only*, so 9:16 works.
  - "My monitor" options follow the monitor chosen under **Apply to** (the largest monitor for *All monitors*).
  - Immich cannot filter by these itself, so the helper scans up to 1,600 photos per batch and keeps the matches;
    **Load more** scans further back.
- **Sort** orders the loaded photos: *Default* (server order), *Color* (rainbow order of each photo's average color,
  greyscale photos last), *Aspect ratio* (widest first) or *Resolution* (largest first). The button next to it
  reverses the order. Sorting applies to the photos loaded so far; loading more re-sorts the list.
- The **gear** opens the plugin's settings page: the connection details with a **Test connection** button
  (✓ / ✗ plus a notification), and an **Albums** list. Turning an album off hides its photos everywhere: search,
  Recent, Random, the bar's random wallpaper and the album picker. A photo that is also in a visible album is hidden
  too. Nothing changes in Immich. The grid refreshes when you go back.
  At the bottom, **About** shows the installed plugin version and your Immich server's version.

- **Type filter** (next to **Apply to**, in both tabs): *All types*, *Images* or *Videos*. The library starts on
  *Images* (as before videos were supported), My wallpapers on *All types*. GIFs count as images, as in Immich, but
  play animated. **Clear filters** resets it.
- **Videos and GIFs (moving wallpapers)**: pick *Videos* in the type filter to see your Immich videos; animated GIFs
  show up among the photos. My wallpapers lists the videos (mp4, webm, mov, mkv, m4v, avi) and GIFs in both folders
  too. Their tiles carry a film or GIF mark, and videos their length. Click one to set it like a photo: it is
  downloaded if needed, then played with **mpvpaper** on that monitor (looping, muted unless **Play Sound of Video
  Wallpapers** is on, filled like Noctalia's wallpaper fill mode). Noctalia's own wallpaper on
  that monitor is set to a still frame of the video, so your theme colours still follow it, and is hidden while the
  video plays. Setting any other wallpaper on that monitor (here, in Noctalia's wallpaper panel, from the command
  line…) stops the video within a couple of seconds. Videos come back after a Noctalia restart or a monitor
  reconnect. The preview **plays** videos and GIFs, looping and without sound, decoded by `ffmpeg`
  (GPU-accelerated where available): from the file when it is on this computer, otherwise **streamed from Immich**
  without downloading (the grid thumbnail shows until the first frames arrive; a server can take a few seconds on
  the first request for a video). Nothing is downloaded until **Set as wallpaper** (or **Download**). The stream
  goes through a small relay on `127.0.0.1` that adds the API key, so the key never appears on a command line. No crop editor or upscaling for videos. Needs `mpvpaper`,
  and `ffmpeg` for thumbnails, still frames and the moving preview.
- **Edit video** (preview bar of a video or GIF; double-clicking its tile opens it directly): a **volume** slider with
  a mute button, and how the video fills the screen: *Default* (Noctalia's fill mode), *Fill* (cover the screen,
  cropping), *Fit* (whole video, with bars), *Stretch* or *Center* (actual size). The monitor view plays the video
  with the chosen fill, so you see the result before applying it. In *Fill* (also *Default* when Noctalia's mode is
  crop) the video can be cropped like a photo: **drag it** to move it, **scroll** to zoom (100–500%) around the
  pointer, or use the zoom and position sliders; **Center** and **Reset** undo. While you move it, the preview shows
  the new crop at once from a still frame and the video catches up a moment later; the wallpaper then uses mpv's
  `video-zoom` / `video-pan` to show exactly that part. **Set as wallpaper** applies both; they are remembered for that video (by Immich id, or by file path) and
  used again whenever it is set, also from a tile click. Saved in `live-prefs.json` in the plugin's data directory.
  **Performance** (third row) sets how that video plays, for low-end laptops (Intel N100 / N150 and similar):
  *Default* (the **Video Wallpaper Performance** setting, *Normal* unless you change it), *Normal* (the original
  file, best scaling), *Smooth* (lighter rendering, safe hardware decoding, late frames dropped instead of stalling)
  or *Low-end* (Smooth, and a video much larger than the screen or in a codec without common hardware decoding
  plays from a lighter copy: scaled to the screen, H.264, **same frame rate**). **Limit to 30 fps** (same row; off
  unless the **Limit Video Wallpapers to 30 fps** setting is on) plays a video above 30 fps from a 30 fps copy; it
  works with any of the modes. Copies are made once in the background (VA-API when available, else x264, at low
  priority); the original plays until the copy is ready, then the player switches within about 30 s. They are cached
  in `~/.cache/noctalia/immich-wallpapers/optimized` and removed after a month unused. Like the fill, these choices
  are remembered for that video.

- **Download** (Immich library): the download button under every photo or video, and in the preview bar, saves it
  to the download folder without setting it as wallpaper; it then shows a check mark and appears in My wallpapers.
  Previews of already downloaded items use the local file.
  While a photo or video downloads (Download, Set as wallpaper, or the preview's full-size load), its tile and
  the preview show the progress, e.g. **12.3 / 50.0 MB**. Large files have no time limit; only a connection
  that stops sending data for 30 seconds fails.
  Downloads run in the plugin's background service, so **several can run at once** and they keep going after the
  panel or preview closes. **Download** or **Set as wallpaper** in the preview shows a notification that it is
  downloading; with Set as wallpaper the preview closes right away and the wallpaper is set when the download
  finishes. Running downloads appear **first in My wallpapers** with their thumbnail, progress and a **×** to
  **cancel** (the preview's Download button has one too); a cancelled download leaves no partial file.

Right-clicking the bar widget sets a random photo on every monitor.

## Requirements

- `python3` (standard library only), which runs `scripts/immich.py` to talk to the Immich API.
- For video and GIF wallpapers (optional): [`mpvpaper`](https://github.com/GhostNaN/mpvpaper) (it uses `mpv`) and
  `ffmpeg`. On Arch, `mpvpaper` is in the AUR (e.g. `yay -S mpvpaper`) and `ffmpeg` in the official repos
  (`sudo pacman -S ffmpeg`).

## Settings

| Setting | Description |
| --- | --- |
| Server URL | Immich address, e.g. `https://photos.example.com` |
| API Key | Immich API key. Marked as a credential: `noctalia config export --credentials omit` leaves it out and `--credentials blank` empties it, so you can share your config without it |
| Allow Self-Signed Certificates | Skip TLS verification |
| Download Directory | Where chosen photos and videos are saved, in `Photos/` and `Videos/` (each with hidden `.edited/` and `.upscaled/`); empty = `~/Pictures/Immich-Wallpapers` (downloads from the old default, `<wallpaper folder>/Immich`, are moved there once on update) |
| Image Quality | Original file, converted full-size JPEG, or preview (~1440 px) |
| Landscape Photos Only | Hide portrait photos (off by default) |
| Minimum Width | Hide photos narrower than this (pixels, 0 = off) |
| Results Per Page | Photos fetched per page |
| Close Panel After Applying | Close the browser after setting a wallpaper |
| Layout | How the panel and the preview's editor fit the screen: Automatic (compact below 1700 px wide), Compact (narrower controls and icon-only buttons in the panel, editor rows split) or Wide |
| Play Sound of Video Wallpapers | Video wallpapers play muted unless this is on |
| Pause Video Wallpapers When Hidden | Pause a video while windows cover the whole screen (mpvpaper's auto-pause), to save CPU and battery |
| Video Wallpaper Performance | Default for videos without their own choice (see **Edit video**): *Normal* (default), *Smooth* or *Low-end* |
| Limit Video Wallpapers to 30 fps | Play videos above 30 fps from a 30 fps copy (off by default; each video can override it in **Edit video**) |

## IPC

```sh
noctalia msg plugin ryuo/immich-wallpapers:service all random              # same random photo on all monitors
noctalia msg plugin ryuo/immich-wallpapers:service all random-per-monitor  # a different photo per monitor
noctalia msg plugin ryuo/immich-wallpapers:service all test-connection     # test the server connection
noctalia msg plugin ryuo/immich-wallpapers:service all toggle              # open/close the browser
noctalia msg plugin ryuo/immich-wallpapers:service all set-live "DP-1 /path/to/video.mp4"  # play a video / GIF ("all" = every monitor)
noctalia msg plugin ryuo/immich-wallpapers:service all stop-live           # stop every video wallpaper
```

## Notes

- Network: only your Immich server is contacted.
- Random photos (bar right-click, IPC) honor the panel's Favorites toggle and hidden albums.
- Hidden albums: Immich search cannot exclude albums, so the helper fetches each hidden album's photo list once and
  caches it in `~/.cache/noctalia/immich-wallpapers/albums`; it is fetched again only when the album changes.
- Panel choices (mode, query, album, monitor, Favorites, filters, sort, hidden albums) are kept in `ui-state.json` in the
  plugin's data directory.
- Files: chosen photos and videos are saved as `immich_<asset-id>.<ext>` and reused afterwards, sorted like this:

  ```
  ~/Pictures/Immich-Wallpapers/
  ├── Photos/        photos
  │   ├── .edited/     the last edit per monitor (crops; upscaled copies as hard links)
  │   └── .upscaled/   Upscayl copies
  └── Videos/        videos and animated GIFs
      ├── .edited/
      └── .upscaled/
  ```

  Downloads from before 1.28 (all in one folder) are sorted into this layout automatically when the plugin starts;
  a wallpaper or video wallpaper that used one of them is pointed at its new place.
  Thumbnails are cached in `~/.cache/noctalia/immich-wallpapers/thumbs`; full-size previews in `…/full` (the 30 most
  recently viewed are kept; photos already in your download folder are reused, not downloaded again).
- Video wallpapers: the plugin only ever stops mpvpaper processes it started itself (they carry the mpv title
  `immich-wallpapers-live`). The playing videos are remembered in `live-wallpapers.json` in the plugin's data
  directory; still frames are cached in `~/.cache/noctalia/immich-wallpapers/live/posters`, and mpvpaper's output in
  `…/live/<monitor>.log`. Turning the plugin off leaves a playing video running (Noctalia can't show its own
  wallpaper again from a plugin that is being turned off, so stopping it would leave that monitor blank); the
  plugin takes it over again when turned back on, or after a Noctalia restart Noctalia's own wallpaper (the still
  frame) covers it.
- The connection settings are written to `connection.json` in the plugin's data directory
  (`~/.local/state/noctalia/plugins/data/…`) so the API key is never passed on a command line.
