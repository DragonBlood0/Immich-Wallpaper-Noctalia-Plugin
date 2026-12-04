# Immich Wallpapers for Noctalia

A [Noctalia](https://noctalia.dev) v5 plugin that turns your [Immich](https://immich.app) photo library into a
wallpaper picker: smart search, albums and favorites, color / resolution / aspect filters, a per-monitor crop editor,
optional Upscayl upscaling, and a tab for your local wallpapers.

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

**After installing**, connect it to Immich: create an API key and enter your server URL and key in the plugin's
settings. Step-by-step guide, including the exact API key permissions:
[Setting up](immich-wallpapers/README.md#setting-up).

Full documentation (setup, usage, settings, manual install): [immich-wallpapers/README.md](immich-wallpapers/README.md).
Changes: [immich-wallpapers/CHANGELOG.md](immich-wallpapers/CHANGELOG.md).

## Repository layout

```
catalog.toml             index Noctalia reads to list the plugin (generated: python3 tools/update-catalog.py)
immich-wallpapers/       the plugin (plugin.toml, Luau entries, Python helper, translations, thumbnail)
tools/update-catalog.py  regenerates catalog.toml from the plugin's plugin.toml
```
