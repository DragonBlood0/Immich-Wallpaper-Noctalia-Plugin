# Immich Wallpapers for Noctalia

A [Noctalia](https://noctalia.dev) v5 plugin that turns your [Immich](https://immich.app) photo library into a
wallpaper picker: smart search, albums and favorites, color / resolution / aspect filters, a per-monitor crop editor,
optional Upscayl upscaling, a tab for your local wallpapers, and video / GIF wallpapers played with mpvpaper.

![Immich Wallpapers](immich-wallpapers/thumbnail.webp)

> [!CAUTION]
> **Fully vibe coded.** This plugin was written entirely with AI assistance (Claude Code). Everyone is free to use,
> edit, fork, share or do whatever they like with it (MIT licensed, see [LICENSE](LICENSE)).

## Install

This repository is a Noctalia plugin source. With Noctalia running:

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

Noctalia then keeps the plugin up to date by itself. Prefer a one-off install? Download the latest
[release](https://github.com/DragonBlood0/Immich-Wallpaper-Noctalia-Plugin/releases), extract it and run
`./install.sh`.

After installing, follow [First setup](#first-setup) below to connect it to Immich.

Full documentation (setup, usage, settings, manual install): [immich-wallpapers/README.md](immich-wallpapers/README.md).
Changes: [immich-wallpapers/CHANGELOG.md](immich-wallpapers/CHANGELOG.md).

## Repository layout

```
catalog.toml             index Noctalia reads to list the plugin (generated: python3 tools/update-catalog.py)
immich-wallpapers/       the plugin (plugin.toml, Luau entries, Python helper, translations, thumbnail)
tools/update-catalog.py  regenerates catalog.toml from the plugin's plugin.toml
```

## First setup

However you installed it, connect it to your Immich server once:

### 1. Create an Immich API key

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

### 2. Enter the server and key in Noctalia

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

### 3. Add the bar widget and start

1. Add the **Immich Wallpapers** widget to your bar: **Settings → Bar → add widget**.
2. Click it to open the browser (or run `noctalia msg panel-toggle ryuo/immich-wallpapers:browser`).
3. In **Immich library**, type something like `snowy forest` and press Enter, pick the monitor under **Apply to**,
   and click a photo to set it as your wallpaper. It is downloaded to `~/Pictures/Immich-Wallpapers` and shows up
   under **My wallpapers** from then on.

The other settings (download folder, image quality, landscape only, minimum width, results per page, close after
applying) are optional; see [Settings](immich-wallpapers/README.md#settings).
