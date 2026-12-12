#!/usr/bin/env python3
"""Immich API helper for the Noctalia "Immich Wallpapers" plugin.

Connection settings come from a JSON file passed with --config (written by the
plugin into its private data directory), so the API key never appears in the
process list:
  {"url": "...", "apiKey": "...", "insecure": false, "cacheDir": "..."}

Every command prints a single JSON document on stdout. On failure it prints
{"error": "..."} and exits with a non-zero status.
"""

import argparse
import base64
import colorsys
import json
import os
import re
import ssl
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from concurrent.futures import ThreadPoolExecutor

TIMEOUT = 30
WALLPAPER_MIME = {"image/jpeg", "image/png", "image/webp", "image/bmp"}
EXT_BY_MIME = {
    "image/jpeg": ".jpg",
    "image/png": ".png",
    "image/webp": ".webp",
    "image/bmp": ".bmp",
}
# Live wallpapers (played with mpvpaper): videos and animated GIFs.
LIVE_EXT_BY_MIME = {
    "image/gif": ".gif",
    "video/mp4": ".mp4",
    "video/webm": ".webm",
    "video/quicktime": ".mov",
    "video/x-matroska": ".mkv",
    "video/x-m4v": ".m4v",
    "video/x-msvideo": ".avi",
}
VIDEO_EXTS = {".mp4", ".webm", ".mov", ".mkv", ".m4v", ".avi"}
LIVE_EXTS = VIDEO_EXTS | {".gif"}


def live_kind(path):
    """"video", "gif" or "" (a still image) from the file extension."""
    ext = os.path.splitext(path)[1].lower()
    if ext == ".gif":
        return "gif"
    return "video" if ext in VIDEO_EXTS else ""


class ImmichError(Exception):
    pass


class CancelledError(ImmichError):
    """The plugin asked to stop (a <progress>.cancel file appeared)."""


def check_cancel(progress):
    if progress and os.path.exists(progress + ".cancel"):
        raise CancelledError("Download cancelled")


class OfflineError(ImmichError):
    """The server can't be reached at all (down, wrong address, no network)."""


BASE_URL = ""
API_KEY = ""
INSECURE = False
CACHE_DIR = os.path.expanduser("~/.cache/noctalia/immich-wallpapers")


def load_config(path):
    global BASE_URL, API_KEY, INSECURE, CACHE_DIR
    try:
        with open(path, encoding="utf-8") as fh:
            cfg = json.load(fh)
    except (OSError, ValueError) as e:
        raise ImmichError(f"Cannot read plugin config: {e}") from None
    BASE_URL = str(cfg.get("url") or "").strip().rstrip("/")
    if BASE_URL.endswith("/api"):
        BASE_URL = BASE_URL[:-4]
    if BASE_URL and not BASE_URL.startswith(("http://", "https://")):
        BASE_URL = "http://" + BASE_URL
    API_KEY = str(cfg.get("apiKey") or "").strip()
    INSECURE = bool(cfg.get("insecure"))
    if cfg.get("cacheDir"):
        CACHE_DIR = os.path.expanduser(str(cfg["cacheDir"]))
    if INSECURE:
        SSL_CTX.check_hostname = False
        SSL_CTX.verify_mode = ssl.CERT_NONE


SSL_CTX = ssl.create_default_context()

CONNECT_TIMEOUT = 4  # seconds to wait for the server to accept a connection
_REACHABLE = False


def ensure_reachable():
    """Fail fast (CONNECT_TIMEOUT instead of TIMEOUT) when nothing answers at the
    server address, once per run. Skipped when an HTTP(S) proxy is configured."""
    global _REACHABLE
    if _REACHABLE:
        return
    import socket

    parts = urllib.parse.urlsplit(BASE_URL)
    if urllib.request.getproxies().get(parts.scheme):
        _REACHABLE = True
        return
    host = parts.hostname or ""
    port = parts.port or (443 if parts.scheme == "https" else 80)
    try:
        socket.create_connection((host, port), timeout=CONNECT_TIMEOUT).close()
    except socket.gaierror:
        raise OfflineError(f"No connection to the server: cannot resolve {host}") from None
    except (TimeoutError, socket.timeout):
        raise OfflineError(f"No connection to the server: {host} did not answer") from None
    except OSError as e:
        raise OfflineError(f"No connection to the server: {e.strerror or e}") from None
    _REACHABLE = True


def request(method, path, body=None, params=None, raw=False, extra_headers=None):
    if not BASE_URL:
        raise ImmichError("Immich server URL is not configured")
    if not API_KEY:
        raise ImmichError("Immich API key is not configured")

    ensure_reachable()
    url = BASE_URL + "/api" + path
    if params:
        url += "?" + urllib.parse.urlencode(params)
    headers = {"x-api-key": API_KEY, "Accept": "application/json"}
    headers.update(extra_headers or {})
    data = None
    if body is not None:
        data = json.dumps(body).encode()
        headers["Content-Type"] = "application/json"

    req = urllib.request.Request(url, data=data, headers=headers, method=method)
    try:
        resp = urllib.request.urlopen(req, timeout=TIMEOUT, context=SSL_CTX)
    except urllib.error.HTTPError as e:
        detail = ""
        try:
            payload = json.loads(e.read().decode() or "{}")
            detail = payload.get("message") or ""
            if isinstance(detail, list):
                detail = "; ".join(map(str, detail))
        except Exception:
            pass
        if e.code == 401:
            raise ImmichError("Unauthorized: check the API key") from None
        if e.code == 403:
            raise ImmichError(
                "Forbidden: the API key is missing a required permission"
                + (f" ({detail})" if detail else "")
            ) from None
        raise ImmichError(f"HTTP {e.code} for {path}" + (f": {detail}" if detail else "")) from None
    except urllib.error.URLError as e:
        raise OfflineError(f"No connection to the server: {e.reason}") from None
    except TimeoutError:
        raise OfflineError("No connection to the server: it stopped responding") from None

    if raw:
        return resp
    with resp:
        text = resp.read().decode()
    return json.loads(text) if text else None


# --------------------------------------------------------------------------
# Asset helpers


def dimensions(asset):
    """Return (width, height) as displayed, honouring EXIF rotation."""
    w = asset.get("width")
    h = asset.get("height")
    exif = asset.get("exifInfo") or {}
    if not w or not h:
        w = exif.get("exifImageWidth")
        h = exif.get("exifImageHeight")
        orientation = str(exif.get("orientation") or "")
        # EXIF orientations 5-8 rotate the image by 90 degrees.
        if orientation in {"5", "6", "7", "8"} or "90" in orientation or "270" in orientation:
            w, h = h, w
    return (int(w or 0), int(h or 0))


def fetch_thumbnail(asset_id):
    base = os.path.join(CACHE_DIR, "thumbs", asset_id)
    for ext in (".webp", ".jpg", ".png"):
        if os.path.exists(base + ext) and os.path.getsize(base + ext) > 0:
            return base + ext
    try:
        resp = request(
            "GET", f"/assets/{asset_id}/thumbnail", params={"size": "thumbnail"}, raw=True
        )
        ctype = (resp.headers.get("Content-Type") or "").split(";")[0].strip().lower()
        path = base + EXT_BY_MIME.get(ctype, ".webp")
        tmp = path + ".part"
        with resp, open(tmp, "wb") as fh:
            while chunk := resp.read(65536):
                fh.write(chunk)
        os.replace(tmp, path)
        return path
    except Exception:
        return ""


def thumbhash_color(value):
    """Average color encoded in an Immich thumbhash, as (r, g, b) in 0..1.

    The first three bytes of a ThumbHash hold the DC terms of its L/P/Q channels;
    this mirrors thumbHashToAverageRGBA from the reference implementation.
    """
    try:
        h = base64.b64decode(value)
    except (ValueError, TypeError):
        return None
    if len(h) < 3:
        return None
    header = h[0] | (h[1] << 8) | (h[2] << 16)
    lum = (header & 63) / 63
    p = ((header >> 6) & 63) / 31.5 - 1
    q = ((header >> 12) & 63) / 31.5 - 1
    b = lum - 2 / 3 * p
    r = (3 * lum - b + q) / 2
    g = r - q
    clamp = lambda x: max(0.0, min(1.0, x))
    return clamp(r), clamp(g), clamp(b)


# Average photo colors are muted, so "colorful" is judged by chroma (max - min
# channel) with a low threshold; tuned on a real library so every bucket gets hits.
GREY_CHROMA = 0.05
COLOR_NAMES = [
    "red", "orange", "yellow", "green", "teal", "blue",
    "purple", "pink", "brown", "white", "grey", "black",
]


def color_name(rgb):
    hue, lum, _sat = colorsys.rgb_to_hls(*rgb)
    if max(rgb) - min(rgb) < GREY_CHROMA:
        if lum < 0.18:
            return "black"
        if lum > 0.8:
            return "white"
        return "grey"
    h = hue * 360
    if h >= 345 or h < 15:
        name = "red"
    elif h < 45:
        name = "orange"
    elif h < 70:
        name = "yellow"
    elif h < 160:
        name = "green"
    elif h < 200:
        name = "teal"
    elif h < 255:
        name = "blue"
    elif h < 290:
        name = "purple"
    else:
        name = "pink"
    if name == "orange" and lum < 0.35:
        name = "brown"
    return name


def color_fields(asset):
    rgb = thumbhash_color(asset.get("thumbhash")) if asset.get("thumbhash") else None
    if rgb is None:
        return {"color": "", "colorName": "", "hue": -1, "sat": 0, "lum": 0}
    hue, lum, sat = colorsys.rgb_to_hls(*rgb)
    return {
        "color": "#%02x%02x%02x" % tuple(round(c * 255) for c in rgb),
        "colorName": color_name(rgb),
        "hue": round(hue * 360, 1),
        "sat": round(sat, 3),
        "lum": round(lum, 3),
    }


# ── Hidden albums ─────────────────────────────────────────────────────────────
# Immich search cannot exclude albums, so the asset ids of each hidden album are
# fetched once and cached; the cache entry is refreshed whenever the album's asset
# count or modification time changes.
ALBUM_ID_PAGE = 1000


def album_index():
    albums = request("GET", "/albums") or []
    try:
        albums += request("GET", "/albums", params={"shared": "true"}) or []
    except ImmichError:
        pass
    return {a["id"]: a for a in albums}


def album_asset_ids(album_id):
    ids = []
    page = 1
    while page is not None:
        res = request(
            "POST",
            "/search/metadata",
            {"albumIds": [album_id], "page": page, "size": ALBUM_ID_PAGE, "withExif": False},
        )
        block = (res or {}).get("assets") or {}
        ids.extend(a["id"] for a in block.get("items") or [])
        page = next_page(block.get("nextPage"))
    return ids


def hidden_album_asset_ids(album_ids):
    index = album_index()
    cache_dir = os.path.join(CACHE_DIR, "albums")
    os.makedirs(cache_dir, exist_ok=True)
    excluded = set()
    for album_id in album_ids:
        album = index.get(album_id)
        if album is None:
            continue  # deleted or no longer shared
        key = "|".join(
            str(album.get(k) or "") for k in ("assetCount", "updatedAt", "lastModifiedAssetTimestamp")
        )
        path = os.path.join(cache_dir, album_id + ".json")
        cached = None
        try:
            with open(path, encoding="utf-8") as fh:
                cached = json.load(fh)
        except (OSError, ValueError):
            pass
        if isinstance(cached, dict) and cached.get("key") == key:
            ids = cached.get("ids") or []
        else:
            ids = album_asset_ids(album_id)
            tmp = f"{path}.{os.getpid()}.part"
            with open(tmp, "w", encoding="utf-8") as fh:
                json.dump({"key": key, "ids": ids}, fh)
            os.replace(tmp, path)
        excluded.update(ids)
    return excluded


class Filters:
    """Client-side filters; Immich's search API has none of these."""

    def __init__(self, args):
        self.landscape = args.landscape
        self.min_width = max(0, args.min_width)
        self.color = (args.color or "").lower()
        self.aspect = args.aspect if args.aspect and args.aspect > 0 else 0
        self.aspect_tol = args.aspect_tol if args.aspect_tol > 0 else 0.04
        self.min_res_w = max(0, args.min_res_w)
        self.min_res_h = max(0, args.min_res_h)
        self.res_mode = getattr(args, "res_mode", "min") or "min"
        if self.color and self.color not in COLOR_NAMES:
            raise ImmichError(f"Unknown color filter: {self.color}")
        album_ids = [a for a in (args.exclude_albums or "").split(",") if a.strip()]
        # Browsing a hidden album directly still shows it; every other mode hides it.
        if args.mode == "album":
            album_ids = [a for a in album_ids if a != (args.album or "")]
        self.excluded = hidden_album_asset_ids(album_ids) if album_ids else set()

    @property
    def selective(self):
        return bool(self.color or self.aspect or self.min_res_w or self.min_res_h or self.excluded)

    @property
    def active(self):
        return bool(
            self.landscape or self.min_width or self.color or self.aspect
            or self.min_res_w or self.min_res_h or self.excluded
        )

    def accepts(self, item):
        if item["id"] in self.excluded:
            return False
        w, h = item["width"], item["height"]
        # An explicit aspect ratio (which may be portrait) wins over "landscape only".
        if self.landscape and not self.aspect and w and h and w < h:
            return False
        if self.min_width and w and w < self.min_width:
            return False
        if self.min_res_w or self.min_res_h:
            if not (w and h):
                return False
            if self.res_mode == "exact":
                if w != self.min_res_w or h != self.min_res_h:
                    return False
            elif self.res_mode == "max":
                if w > self.min_res_w or h > self.min_res_h:
                    return False
            elif w < self.min_res_w or h < self.min_res_h:
                return False
        if self.aspect:
            if not (w and h) or abs(w / h - self.aspect) > self.aspect * self.aspect_tol:
                return False
        if self.color and item.get("colorName") != self.color:
            return False
        return True


def to_item(a):
    w, h = dimensions(a)
    item = {
        "id": a["id"],
        "name": a.get("originalFileName") or a["id"],
        "width": w,
        "height": h,
        "ratio": round(w / h, 4) if w and h else 0,
        "pixels": w * h,
        "favorite": bool(a.get("isFavorite")),
        "thumb": "",
        "kind": asset_kind(a),
    }
    if item["kind"] == "video":
        secs = duration_seconds(a.get("duration"))
        if secs:
            item["duration"] = secs
    item.update(color_fields(a))
    return item


def duration_seconds(value):
    """Video length in seconds: Immich 3 sends milliseconds, older servers "H:MM:SS.ffffff"."""
    if isinstance(value, (int, float)):
        return round(value / 1000, 1) if value > 0 else 0
    if isinstance(value, str) and ":" in value:
        try:
            h, m, sec = value.split(":")
            return round(int(h) * 3600 + int(m) * 60 + float(sec), 1)
        except ValueError:
            return 0
    return 0


def asset_kind(a):
    if a.get("type") == "VIDEO":
        return "video"
    mime = (a.get("originalMimeType") or "").lower()
    name = (a.get("originalFileName") or "").lower()
    return "gif" if mime == "image/gif" or name.endswith(".gif") else ""


def media_type(media):
    """Immich asset type for --media: "IMAGE", "VIDEO", or None for both."""
    return {"videos": "VIDEO", "all": None}.get(media, "IMAGE")


def filter_assets(assets, filters, asset_type="IMAGE"):
    out = []
    for a in assets:
        kind = a.get("type")
        if kind and (kind != asset_type if asset_type else kind not in ("IMAGE", "VIDEO")):
            continue
        if a.get("isTrashed"):
            continue
        item = to_item(a)
        if filters.accepts(item):
            out.append(item)
    return out


def attach_thumbnails(items):
    os.makedirs(os.path.join(CACHE_DIR, "thumbs"), exist_ok=True)
    with ThreadPoolExecutor(max_workers=8) as pool:
        for item, path in zip(items, pool.map(fetch_thumbnail, [i["id"] for i in items])):
            item["thumb"] = path
    return items


def next_page(value):
    if value in (None, "", "null"):
        return None
    try:
        return int(value)
    except (TypeError, ValueError):
        return None


# --------------------------------------------------------------------------
# Commands


def cmd_ping(args):
    try:
        me = request("GET", "/users/me")
    except ImmichError as e:
        if not str(e).startswith("Forbidden"):
            raise
        # Key lacks user.read; check that it can at least search assets.
        request("POST", "/search/metadata", {"page": 1, "size": 1, "type": "IMAGE"})
        me = {}
    version = ""
    try:
        v = request("GET", "/server/version")
        version = f"{v.get('major')}.{v.get('minor')}.{v.get('patch')}"
    except ImmichError:
        pass
    return {"ok": True, "user": me.get("name") or me.get("email") or "", "version": version}


def cmd_albums(args):
    albums = request("GET", "/albums") or []
    try:
        shared = request("GET", "/albums", params={"shared": "true"}) or []
    except ImmichError:
        shared = []
    seen = {}
    for a in albums + shared:
        seen[a["id"]] = {
            "id": a["id"],
            "name": a.get("albumName") or "(untitled)",
            "count": a.get("assetCount", 0),
        }
    return {"albums": sorted(seen.values(), key=lambda a: a["name"].lower())}


# With filters active a page can match very little (e.g. "green"), so keep
# pulling pages until a page's worth of matches is found, within these limits.
MAX_SCAN_PAGES = 8
RANDOM_OVERSAMPLE = 5
# Selective filters (color / aspect / resolution) scan the library in big server
# pages; only matching photos get a thumbnail download.
SCAN_PAGE_SIZE = 200


def page_fetcher(args, size):
    """Returns fetch(page) -> (assets, next_page) for the requested mode."""
    mode = args.mode
    query = (args.query or "").strip()
    asset_type = media_type(args.media)

    def typed(body):
        if asset_type:
            body["type"] = asset_type
        return body

    def metadata(extra):
        def fetch(page):
            body = typed({"page": page, "size": size, "withExif": True, "order": "desc"})
            body.update(extra)
            if args.favorites:
                body["isFavorite"] = True
            res = request("POST", "/search/metadata", body)
            block = (res or {}).get("assets") or {}
            return block.get("items") or [], next_page(block.get("nextPage"))

        return fetch

    if mode == "smart":
        if not query:
            raise ImmichError("Enter something to search for")

        def fetch(page):
            body = typed({"query": query, "page": page, "size": size, "withExif": True})
            if args.favorites:
                body["isFavorite"] = True
            res = request("POST", "/search/smart", body)
            block = (res or {}).get("assets") or {}
            return block.get("items") or [], next_page(block.get("nextPage"))

        return fetch

    if mode == "filename":
        if not query:
            raise ImmichError("Enter a file name to search for")
        return metadata({"originalFileName": query})

    if mode in ("recent", "favorites"):
        return metadata({"isFavorite": True} if mode == "favorites" else {})

    if mode == "album":
        if not args.album:
            raise ImmichError("Choose an album")
        by_search = metadata({"albumIds": [args.album]})

        def fetch(page):
            # Immich 3 no longer embeds the asset list in GET /albums/{id}; search by
            # album instead. Fall back to the embedded list on servers without albumIds.
            try:
                return by_search(page)
            except ImmichError:
                album = request("GET", f"/albums/{args.album}") or {}
                all_assets = [
                    a
                    for a in (album.get("assets") or [])
                    if (asset_type is None or a.get("type", "IMAGE") == asset_type)
                    and (a.get("isFavorite") or not args.favorites)
                ]
                all_assets.reverse()  # newest additions first
                start = (page - 1) * size
                nxt = page + 1 if start + size < len(all_assets) else None
                return all_assets[start : start + size], nxt

        return fetch

    if mode == "random":

        def fetch(_page):
            body = typed({"size": size, "withExif": True})
            if args.favorites:
                body["isFavorite"] = True
            try:
                assets = request("POST", "/search/random", body) or []
            except ImmichError:
                # Older servers (no favorites filter there; filter client-side)
                assets = request("GET", "/assets/random", params={"count": size}) or []
                if args.favorites:
                    assets = [a for a in assets if a.get("isFavorite")]
            return assets, None

        return fetch

    raise ImmichError(f"Unknown search mode: {mode}")


def cmd_search(args):
    page = max(1, args.page)
    size = max(1, min(args.size, 250))
    filters = Filters(args)

    request_size = size
    if args.mode == "random" and filters.active:
        request_size = min(250, size * RANDOM_OVERSAMPLE)
    elif filters.selective:
        request_size = max(size, SCAN_PAGE_SIZE)
    fetch = page_fetcher(args, request_size)

    items, raw_count, scanned = [], 0, 0
    current = page
    nxt = None
    while True:
        assets, nxt = fetch(current)
        scanned += 1
        raw_count += len(assets)
        items.extend(filter_assets(assets, filters, media_type(args.media)))
        if len(items) >= size or nxt is None or not filters.active or scanned >= MAX_SCAN_PAGES:
            break
        current = nxt

    if args.mode == "random":
        items = items[:size]
    attach_thumbnails(items)
    return {
        "items": items,
        "nextPage": nxt,
        "page": page,
        "rawCount": raw_count,
        "scannedPages": scanned,
    }


def write_progress(path, done, total):
    """{"done": bytes, "total": bytes or 0} for the plugin to show (12.3 / 50.0 MB)."""
    if not path:
        return
    tmp = f"{path}.{os.getpid()}.tmp"
    try:
        with open(tmp, "w", encoding="utf-8") as fh:
            json.dump({"done": done, "total": total}, fh)
        os.replace(tmp, path)
    except OSError:
        pass


def save_stream(resp, dest, progress=None, total_hint=0):
    tmp = f"{dest}.{os.getpid()}.part"  # two downloads of the same file don't share it
    try:
        total = int(resp.headers.get("Content-Length") or 0)
    except ValueError:
        total = 0
    total = total or total_hint
    done, last = 0, 0.0
    write_progress(progress, 0, total)
    try:
        with resp, open(tmp, "wb") as fh:
            while chunk := resp.read(1 << 16):
                fh.write(chunk)
                done += len(chunk)
                now = time.monotonic()
                if progress and now - last >= 0.25:
                    check_cancel(progress)
                    write_progress(progress, done, total)
                    last = now
    except CancelledError:
        try:
            os.remove(tmp)
        except OSError:
            pass
        raise
    write_progress(progress, done, max(total, done))
    if os.path.getsize(tmp) == 0:
        os.remove(tmp)
        raise ImmichError("Server returned an empty file")
    os.replace(tmp, dest)


def prune_dir(folder, keep, keep_path=None):
    """Delete the least recently used immich_* files beyond `keep`."""
    try:
        files = [
            os.path.join(folder, n) for n in os.listdir(folder)
            if n.startswith("immich_") and not n.endswith(".part")
        ]
        files.sort(key=lambda p: os.path.getmtime(p), reverse=True)
    except OSError:
        return
    for path in files[keep:]:
        if path != keep_path:
            try:
                os.remove(path)
            except OSError:
                pass


# Download folder layout: <root>/Photos and <root>/Videos (videos and animated GIFs),
# each with hidden .crops/ and .upscaled/ folders. Files from before the split may
# still sit in <root> itself (and are moved by `migrate --layout`).
# .edited/ holds the last edit per monitor: a crop (<stem>_crop-<monitor>-…) or, for
# an upscale without a crop, a hard link to the upscaled copy (<stem>_up-<monitor>.ext).
# It used to be called .crops (moved over by `migrate`).
PHOTOS_SUB, VIDEOS_SUB, CROPS_DIR, LEGACY_CROPS_DIR = "Photos", "Videos", ".edited", ".crops"


def media_subdir(root, name):
    return os.path.join(root, VIDEOS_SUB if live_kind(name) else PHOTOS_SUB)


def download_folders(root):
    """Every folder a download of ours may be in."""
    photos, videos = os.path.join(root, PHOTOS_SUB), os.path.join(root, VIDEOS_SUB)
    return [photos, videos, os.path.join(photos, CROPS_DIR), os.path.join(videos, CROPS_DIR),
            os.path.join(photos, LEGACY_CROPS_DIR), os.path.join(videos, LEGACY_CROPS_DIR), root]


def ensure_layout(root):
    for sub in (PHOTOS_SUB, VIDEOS_SUB):
        for hidden in ("", CROPS_DIR, UPSCALED_DIR):
            os.makedirs(os.path.join(root, sub, hidden), exist_ok=True)


def cmd_download(args):
    asset_id = args.id
    dest_dir = os.path.expanduser(args.dest_dir)
    os.makedirs(dest_dir, exist_ok=True)
    if args.split:
        ensure_layout(dest_dir)

    # Reuse a previous download of this asset if one exists (in the destination or
    # any --reuse-dir, e.g. the wallpaper folder when fetching a full-size preview).
    prefix = f"immich_{asset_id}"
    folders = download_folders(dest_dir) if args.split else [dest_dir]
    for d in args.reuse_dir or []:
        folders += download_folders(os.path.expanduser(d))
    for folder in folders:
        try:
            names = os.listdir(folder)
        except OSError:
            continue
        for name in names:
            if name.startswith(prefix + ".") and not name.endswith(".part"):
                path = os.path.join(folder, name)
                if folder == dest_dir:
                    os.utime(path)  # most recently used survives pruning
                return {"path": path, "cached": True}

    info = request("GET", f"/assets/{asset_id}") or {}
    mime = (info.get("originalMimeType") or "").lower()
    live = info.get("type") == "VIDEO" or mime == "image/gif"

    attempts = []
    if live:
        # Videos: the original, or Immich's transcoded MP4 (smaller, always plays);
        # "original" quality tries the original first. GIFs: the original only, else
        # a still image as a last resort.
        original = ("original", f"/assets/{asset_id}/original", None)
        playback = ("playback", f"/assets/{asset_id}/video/playback", None)
        if mime == "image/gif":
            attempts.append(original)
        elif args.quality == "original":
            attempts += [original, playback]
        else:
            attempts += [playback, original]
    elif args.quality == "original" and mime in WALLPAPER_MIME:
        attempts.append(("original", f"/assets/{asset_id}/original", None))
    if not live or mime == "image/gif":
        if args.quality in ("original", "fullsize"):
            attempts.append(("fullsize", f"/assets/{asset_id}/thumbnail", {"size": "fullsize"}))
        attempts.append(("preview", f"/assets/{asset_id}/thumbnail", {"size": "preview"}))

    original_ext = os.path.splitext(info.get("originalFileName") or "")[1].lower()
    last_error = None
    progress = getattr(args, "progress", None)
    for kind, path, params in attempts:
        check_cancel(progress)  # also stops the fallbacks
        try:
            resp = request("GET", path, params=params, raw=True)
        except ImmichError as e:
            last_error = e
            continue
        ctype = (resp.headers.get("Content-Type") or "").split(";")[0].strip().lower()
        ext = EXT_BY_MIME.get(ctype) or LIVE_EXT_BY_MIME.get(ctype)
        if ext is None and live and kind == "original" and original_ext in LIVE_EXTS:
            ext = original_ext  # e.g. served as application/octet-stream
        if ext is None:
            resp.close()
            last_error = ImmichError(f"Unsupported media type {ctype or 'unknown'}")
            continue
        dest = os.path.join(media_subdir(dest_dir, prefix + ext) if args.split else dest_dir, prefix + ext)
        # Immich's own size of the original, for servers that send no Content-Length
        size_hint = int(((info.get("exifInfo") or {}).get("fileSizeInByte") or 0)) if kind == "original" else 0
        save_stream(resp, dest, progress, size_hint)
        if args.keep > 0 and not args.split:
            prune_dir(dest_dir, args.keep, keep_path=dest)
        return {"path": dest, "cached": False, "source": kind}

    raise last_error or ImmichError("Could not download asset")


def cmd_info(args):
    """Name, size and a cached thumbnail of one asset (for the "Now showing" strip)."""
    a = request("GET", f"/assets/{args.id}") or {}
    os.makedirs(os.path.join(CACHE_DIR, "thumbs"), exist_ok=True)
    item = to_item(a) if a.get("id") else {"id": args.id, "name": "", "favorite": False}
    item["thumb"] = fetch_thumbnail(args.id)
    return item


def _run_json(argv):
    try:
        out = subprocess.run(argv, capture_output=True, text=True, timeout=3, check=True).stdout
        return json.loads(out)
    except (OSError, subprocess.SubprocessError, ValueError):
        return None


def _rotated(w, h, transform):
    # 90/270-degree transforms (and their flipped variants) swap the axes.
    t = str(transform).lower()
    if t in {"1", "3", "5", "7"} or "90" in t or "270" in t:
        return h, w
    return w, h


def cmd_modes(_args):
    """Real pixel size of every output, asked from the compositor.

    Noctalia only reports logical size and an integer scale, which is wrong with
    fractional scaling (2048x1536 at 1.6 shows as 1280x960 x 2 = 2560x1920).
    """
    modes = {}
    data = _run_json(["hyprctl", "monitors", "-j"])
    if isinstance(data, list):
        for m in data:
            if m.get("name") and m.get("width"):
                modes[m["name"]] = _rotated(m["width"], m["height"], m.get("transform", 0))
    if not modes:
        data = _run_json(["wlr-randr", "--json"])
        if isinstance(data, list):
            for o in data:
                cur = next((m for m in o.get("modes") or [] if m.get("current")), None)
                if o.get("name") and cur:
                    modes[o["name"]] = _rotated(cur["width"], cur["height"], o.get("transform", "normal"))
    if not modes:
        data = _run_json(["niri", "msg", "-j", "outputs"])
        if isinstance(data, dict):
            for name, o in data.items():
                idx = o.get("current_mode")
                all_modes = o.get("modes") or []
                if idx is not None and idx < len(all_modes):
                    m = all_modes[idx]
                    modes[name] = _rotated(m["width"], m["height"], (o.get("logical") or {}).get("transform", "normal"))
    return {"modes": {k: {"width": w, "height": h} for k, (w, h) in modes.items()}}


# ── Crop editor ───────────────────────────────────────────────────────────────
# The crop is described relative to the monitor aspect ratio, so the same numbers
# work on the small editing copy and on the full-size original:
#   zoom 1   = the largest crop of that ratio that fits in the photo ("cover")
#   zoom < 1 = zoomed out past the photo's edges (the rest is filled with a color)
#   px, py   = where the crop sits within its free travel, 0..1 (0.5 = centered)
WORK_MAX_SIDE = 2400  # editing copy, so each live preview renders quickly


def open_image(path):
    try:
        from PIL import Image, ImageOps
    except ImportError:
        raise ImmichError("The crop editor needs Pillow (python-pillow / pip install pillow)") from None
    try:
        img = Image.open(path)
        img = ImageOps.exif_transpose(img)
    except (OSError, ValueError) as e:
        raise ImmichError(f"Cannot open image: {e}") from None
    if img.mode not in ("RGB", "L"):
        img = img.convert("RGB")
    return img


def work_copy(src):
    """Downscaled copy of `src` for live previews (cached next to the thumbnails)."""
    from PIL import Image

    folder = os.path.join(CACHE_DIR, "work")
    os.makedirs(folder, exist_ok=True)
    st = os.stat(src)
    name = f"{os.path.basename(src)}.{int(st.st_mtime)}.{st.st_size}.jpg"
    path = os.path.join(folder, name)
    if os.path.exists(path):
        return open_image(path)
    img = open_image(src)
    img.thumbnail((WORK_MAX_SIDE, WORK_MAX_SIDE), Image.LANCZOS)
    tmp = f"{path}.{os.getpid()}.part"
    img.save(tmp, "JPEG", quality=90)
    os.replace(tmp, path)
    prune_dir_any(folder, 12)
    return img


def prune_dir_any(folder, keep):
    try:
        files = sorted(
            (os.path.join(folder, n) for n in os.listdir(folder) if not n.endswith(".part")),
            key=os.path.getmtime,
            reverse=True,
        )
    except OSError:
        return
    for path in files[keep:]:
        try:
            os.remove(path)
        except OSError:
            pass


def crop_box(sw, sh, ratio, zoom, px, py):
    base_w = min(sw, sh * ratio)
    cw = base_w / max(zoom, 0.01)
    ch = cw / ratio

    def place(size, crop, t):
        lo, hi = sorted((crop / 2, size - crop / 2))
        return lo + (hi - lo) * min(1.0, max(0.0, t))

    cx = place(sw, cw, px)
    cy = place(sh, ch, py)
    return cx - cw / 2, cy - ch / 2, cx + cw / 2, cy + ch / 2


def render_crop(img, ratio, zoom, px, py, out_w, out_h, fill, fast=False):
    from PIL import Image

    sw, sh = img.size
    x0, y0, x1, y1 = crop_box(sw, sh, ratio, zoom, px, py)
    scale = out_w / (x1 - x0)
    canvas = Image.new("RGB", (out_w, out_h), fill)
    ix0, iy0 = max(0.0, x0), max(0.0, y0)
    ix1, iy1 = min(float(sw), x1), min(float(sh), y1)
    if ix1 - ix0 >= 1 and iy1 - iy0 >= 1:
        dx = round((ix0 - x0) * scale)
        dy = round((iy0 - y0) * scale)
        w = max(1, min(out_w - dx, round((ix1 - ix0) * scale)))
        h = max(1, min(out_h - dy, round((iy1 - iy0) * scale)))
        src = img if img.mode == "RGB" else img.convert("RGB")
        if fast:
            part = src.resize((w, h), Image.BILINEAR, box=(ix0, iy0, ix1, iy1), reducing_gap=2.0)
        else:
            part = src.resize((w, h), Image.LANCZOS, box=(ix0, iy0, ix1, iy1), reducing_gap=3.0)
        canvas.paste(part, (dx, dy))
    return canvas


def cmd_crop(args):
    if args.ratio <= 0 or args.width <= 0 or args.height <= 0:
        raise ImmichError("Invalid crop size")
    img = work_copy(args.src) if args.work else open_image(args.src)
    out = render_crop(img, args.ratio, args.zoom, args.px, args.py, args.width, args.height, args.fill or "#000000")
    dest = os.path.expanduser(args.out)
    os.makedirs(os.path.dirname(dest), exist_ok=True)
    tmp = f"{dest}.{os.getpid()}.part"
    out.save(tmp, "JPEG", quality=args.quality, subsampling=0 if args.quality >= 90 else 2)
    os.replace(tmp, dest)
    # Drop older files of the same family (previous preview frame / previous crop).
    if args.replace_prefix:
        folder = os.path.dirname(dest)
        prefix = os.path.basename(args.replace_prefix)
        # "<stem>_crop-<monitor>-": also drop that monitor's upscale-only edit
        up_prefix = prefix.replace("_crop-", "_up-", 1)[:-1] + "." if "_crop-" in prefix else None
        for name in os.listdir(folder):
            path = os.path.join(folder, name)
            if (name.startswith(prefix) or (up_prefix and name.startswith(up_prefix))) and path != dest and not name.endswith(".part"):
                try:
                    os.remove(path)
                except OSError:
                    pass
    if args.work:
        prune_dir_any(os.path.dirname(dest), 30)  # live-preview frames
    return {"path": dest, "sourceWidth": img.size[0], "sourceHeight": img.size[1]}


# ── Downloaded wallpapers ─────────────────────────────────────────────────────
LOCAL_THUMB_W = 480
LOCAL_RE = None


def parse_crop_name(name):
    """A crop made in the editor: <stem>_crop-<monitor>-<zoom>-<px>-<py>.jpg (each
    ×1000). Returns {stem, monitor, zoom, px, py} or None."""
    import re

    m = re.match(r"^(.+)_crop-(.+)-(\d+)-(\d+)-(\d+)\.\w+$", name)
    if m:
        return {"stem": m.group(1), "monitor": m.group(2), "zoom": int(m.group(3)) / 1000,
                "px": int(m.group(4)) / 1000, "py": int(m.group(5)) / 1000, "kind": "crop"}
    m = re.match(r"^(.+)_up-(.+)\.\w+$", name)
    if m:
        return {"stem": m.group(1), "monitor": m.group(2), "kind": "up"}
    return None


def crop_entry(path):
    c = parse_crop_name(os.path.basename(path)) or {}
    return {"path": path, "monitor": c.get("monitor", ""), "kind": c.get("kind", "crop"),
            "zoom": c.get("zoom", 1), "px": c.get("px", 0.5), "py": c.get("py", 0.5)}


def parse_local_name(name):
    """immich_<id>.<ext> or immich_<id>_crop-<monitor>-<zoom>-<px>-<py>.jpg"""
    import re

    global LOCAL_RE
    if LOCAL_RE is None:
        LOCAL_RE = re.compile(r"^immich_([0-9a-fA-F-]{36})(?:_crop-(.+)-\d+-\d+-\d+|_up-(.+))?\.(\w+)$")
    m = LOCAL_RE.match(name)
    if not m:
        return None
    return m.group(1), m.group(2) or m.group(3) or ""


def local_thumb(path, st):
    """Small JPEG for the grid (Pillow); falls back to the Immich thumbnail."""
    folder = os.path.join(CACHE_DIR, "local-thumbs")
    thumb = os.path.join(folder, f"{os.path.basename(path)}.{int(st.st_mtime)}.jpg")
    if os.path.exists(thumb):
        return thumb, None
    if live_kind(path) == "video":
        return (thumb if video_frame(path, thumb, LOCAL_THUMB_W) else ""), None
    try:
        from PIL import Image, ImageOps
    except ImportError:
        return "", None
    try:
        with Image.open(path) as img:
            if img.format == "JPEG":
                img.draft("RGB", (LOCAL_THUMB_W * 2, LOCAL_THUMB_W * 2))  # decode at reduced size
            img = ImageOps.exif_transpose(img)
            size = None  # draft() changed the size; callers use cached_size()
            img.thumbnail((LOCAL_THUMB_W, LOCAL_THUMB_W), Image.LANCZOS, reducing_gap=2.0)
            os.makedirs(folder, exist_ok=True)
            tmp = f"{thumb}.{os.getpid()}.part"
            img.convert("RGB").save(tmp, "JPEG", quality=85)
            os.replace(tmp, thumb)
            return thumb, size
    except (OSError, ValueError):
        return "", None


SIZE_CACHE = None


def cached_size(path, st):
    """image_size() remembered across runs (keyed by path, mtime and size)."""
    global SIZE_CACHE
    cache_path = os.path.join(CACHE_DIR, "local-thumbs", "sizes.json")
    if SIZE_CACHE is None:
        try:
            with open(cache_path, encoding="utf-8") as fh:
                SIZE_CACHE = json.load(fh)
        except (OSError, ValueError):
            SIZE_CACHE = {}
    key = f"{path}|{int(st.st_mtime)}|{st.st_size}"
    if key not in SIZE_CACHE:
        SIZE_CACHE[key] = list(image_size(path))
    return tuple(SIZE_CACHE[key])


def cached_color(thumb):
    """Average colour of a grid thumbnail (for sorting by colour), remembered with
    the sizes. Same fields as the Immich results' thumbhash colour."""
    global SIZE_CACHE
    blank = {"color": "", "colorName": "", "hue": -1, "sat": 0, "lum": 0}
    if not thumb or not os.path.exists(thumb):
        return blank
    if SIZE_CACHE is None:
        cached_size_load()
    key = f"color|{thumb}"
    if key not in SIZE_CACHE:
        try:
            from PIL import Image

            with Image.open(thumb) as img:
                r, g, b = img.convert("RGB").resize((1, 1), Image.BOX).getpixel((0, 0))
            SIZE_CACHE[key] = [r / 255, g / 255, b / 255]
        except (ImportError, OSError, ValueError):
            return blank
    rgb = tuple(SIZE_CACHE[key])
    hue, lum, sat = colorsys.rgb_to_hls(*rgb)
    return {
        "color": "#%02x%02x%02x" % tuple(round(c * 255) for c in rgb),
        "colorName": color_name(rgb),
        "hue": round(hue * 360, 1),
        "sat": round(sat, 3),
        "lum": round(lum, 3),
    }


def cached_size_load():
    global SIZE_CACHE
    cache_path = os.path.join(CACHE_DIR, "local-thumbs", "sizes.json")
    try:
        with open(cache_path, encoding="utf-8") as fh:
            SIZE_CACHE = json.load(fh)
    except (OSError, ValueError):
        SIZE_CACHE = {}


def save_size_cache():
    if SIZE_CACHE is None:
        return
    cache_path = os.path.join(CACHE_DIR, "local-thumbs", "sizes.json")
    os.makedirs(os.path.dirname(cache_path), exist_ok=True)
    tmp = f"{cache_path}.{os.getpid()}.part"
    with open(tmp, "w", encoding="utf-8") as fh:
        json.dump(SIZE_CACHE, fh)
    os.replace(tmp, cache_path)


def media_duration(path):
    """Length in seconds (ffprobe), 0 if unknown."""
    try:
        res = subprocess.run(["ffprobe", "-v", "error", "-show_entries", "format=duration", "-of", "csv=p=0", path],
                             capture_output=True, text=True, timeout=20, stdin=subprocess.DEVNULL)
        return max(0.0, float((res.stdout or "0").strip() or 0))
    except (OSError, subprocess.SubprocessError, ValueError):
        return 0.0


def birth_times(paths):
    """{path: creation time} (when the file was downloaded / added; kept when the
    plugin moves it), from GNU stat's %W in batches. Missing where the filesystem or
    stat can't tell; callers fall back to the modification time."""
    out = {}
    paths = [p for p in paths if p]
    for i in range(0, len(paths), 400):
        chunk = paths[i:i + 400]
        try:
            res = subprocess.run(["stat", "-c", "%W", "--"] + chunk, capture_output=True, text=True,
                                 timeout=20, stdin=subprocess.DEVNULL)
        except (OSError, subprocess.SubprocessError):
            return out
        lines = res.stdout.splitlines()
        if res.returncode != 0 or len(lines) != len(chunk):
            continue  # a file vanished meanwhile: the batch can't be matched up
        for path, line in zip(chunk, lines):
            try:
                t = int(line.strip())
            except ValueError:
                continue
            if t > 0:
                out[path] = t
    return out


def video_size(path):
    """Display width/height of a video's first video stream (ffprobe), rotation applied."""
    try:
        res = subprocess.run(
            ["ffprobe", "-v", "error", "-select_streams", "v:0", "-show_entries",
             "stream=width,height:stream_side_data=rotation:stream_tags=rotate", "-of", "json", path],
            capture_output=True, text=True, timeout=20, stdin=subprocess.DEVNULL,
        )
        stream = (json.loads(res.stdout or "{}").get("streams") or [{}])[0]
    except (OSError, subprocess.SubprocessError, ValueError):
        return 0, 0
    w, h = int(stream.get("width") or 0), int(stream.get("height") or 0)
    rotation = 0
    for side in stream.get("side_data_list") or []:
        if "rotation" in side:
            rotation = int(side["rotation"] or 0)
    rotation = rotation or int((stream.get("tags") or {}).get("rotate") or 0)
    return (h, w) if abs(rotation) % 180 == 90 else (w, h)


def video_frame(src, dest, width=0):
    """One frame of a video as a JPEG (ffmpeg): 1 s in, or the first frame of a
    shorter clip. width > 0 scales it down. Returns True on success."""
    os.makedirs(os.path.dirname(dest), exist_ok=True)
    tmp = f"{dest}.{os.getpid()}.part.jpg"
    for at in ("1", "0"):
        # -nostdin / DEVNULL: Noctalia's stdin is a terminal, and ffmpeg would block
        # waiting to read keyboard commands from it.
        cmd = ["ffmpeg", "-nostdin", "-v", "error", "-y", "-ss", at, "-i", src, "-frames:v", "1"]
        if width > 0:
            cmd += ["-vf", f"scale='min({width},iw)':-2"]
        cmd += ["-q:v", "3", tmp]
        try:
            subprocess.run(cmd, capture_output=True, timeout=60, stdin=subprocess.DEVNULL)
        except (OSError, subprocess.SubprocessError):
            return False
        if os.path.exists(tmp) and os.path.getsize(tmp) > 0:
            os.replace(tmp, dest)
            return True
    try:
        os.remove(tmp)
    except OSError:
        pass
    return False


def image_size(path):
    if live_kind(path) == "video":
        return video_size(path)
    try:
        from PIL import Image, ImageOps
    except ImportError:
        return 0, 0
    try:
        with Image.open(path) as img:  # reads the header only
            w, h = img.size
            exif = img.getexif()
            if exif.get(0x0112) in (5, 6, 7, 8):
                w, h = h, w
            return w, h
    except (OSError, ValueError):
        return 0, 0


def cmd_local(args):
    """Downloaded wallpapers, one entry per Immich photo.

    Crops made in the preview are folded into their photo's entry (never listed on
    their own), so the grid has no duplicates and always points at the original.
    """
    folder = os.path.expanduser(args.dir)
    if not os.path.isdir(folder):
        return {"items": [], "dir": folder, "bytes": 0}
    entries = []
    for sub in download_folders(folder):
        try:
            entries += [(sub, n) for n in os.listdir(sub)]
        except FileNotFoundError:
            continue
        except OSError as e:
            raise ImmichError(f"Cannot read {sub}: {e.strerror}") from None
    groups = {}
    for sub, name in entries:
        parsed = parse_local_name(name)
        if parsed is None:
            continue
        path = os.path.join(sub, name)
        try:
            st = os.stat(path)
        except OSError:
            continue
        asset_id, crop = parsed
        g = groups.setdefault(asset_id, {"original": None, "crops": [], "bytes": 0, "mtime": 0})
        g["bytes"] += st.st_size
        g["mtime"] = max(g["mtime"], st.st_mtime)
        if crop:
            g["crops"].append((path, crop, st))
        else:
            g["original"] = (path, st)

    def build(item):
        asset_id, g = item
        orig = g["original"]
        # Thumbnail from the original; a crop only stands in when the original is gone.
        src, st = orig if orig else (g["crops"][0][0], g["crops"][0][2])
        thumb, _ = local_thumb(src, st)
        w, h = cached_size(src, st) if orig else (0, 0)
        if not thumb:
            cached = os.path.join(CACHE_DIR, "thumbs", asset_id)
            thumb = next((cached + e for e in (".webp", ".jpg", ".png") if os.path.exists(cached + e)), src)
        return {
            "id": asset_id,
            "path": orig[0] if orig else "",  # "" = original not on disk (re-downloaded on use)
            "file": os.path.basename(orig[0]) if orig else "",
            "crops": [crop_entry(p) for p, _, _ in g["crops"]],
            "width": w,
            "height": h,
            "bytes": g["bytes"],
            "mtime": int(g["mtime"]),
            "thumb": thumb,
            "kind": live_kind(orig[0]) if orig else "",
            **cached_color(thumb),
        }

    ordered = sorted(groups.items(), key=lambda kv: kv[1]["mtime"], reverse=True)
    with ThreadPoolExecutor(max_workers=6) as pool:
        items = list(pool.map(build, ordered))
    # When each was downloaded (Recently added sort): the ORIGINAL's creation time (its
    # own mtime where the filesystem has none), never an edit's. Remembered per Immich id
    # (the earliest seen), so deleting / re-downloading the original or editing it later
    # doesn't make it "new". No original seen yet: 0 (sorts last).
    added_path = os.path.join(CACHE_DIR, "added-times.json")
    try:
        with open(added_path, encoding="utf-8") as fh:
            known = {k: int(v) for k, v in json.load(fh).items()}
    except (OSError, ValueError, AttributeError, TypeError):
        known = {}
    before = dict(known)
    born = birth_times([i["path"] for i in items])
    for i in items:
        if i["path"]:
            t = born.get(i["path"])
            if t is None:
                try:
                    t = int(os.stat(i["path"]).st_mtime)
                except OSError:
                    t = None
            if t:
                known[i["id"]] = min(known.get(i["id"], t), t)
        i["added"] = known.get(i["id"], 0)
    if known != before:
        try:
            os.makedirs(CACHE_DIR, exist_ok=True)
            tmp = f"{added_path}.{os.getpid()}.part"
            with open(tmp, "w", encoding="utf-8") as fh:
                json.dump(known, fh)
            os.replace(tmp, added_path)
        except OSError:
            pass
    save_size_cache()
    return {"items": items, "dir": folder, "bytes": sum(i["bytes"] for i in items)}


def cmd_delete(args):
    """Delete a downloaded photo: its original and every crop of it (only immich_*
    files directly in --dir)."""
    folder = os.path.realpath(os.path.expanduser(args.dir))
    deleted = []
    entries = []
    for sub in download_folders(folder):
        try:
            entries += [(sub, n) for n in os.listdir(sub)]
        except OSError:
            continue
    for sub, name in entries:
        parsed = parse_local_name(name)
        if parsed is None or parsed[0] != args.id:
            continue
        path = os.path.join(sub, name)
        try:
            os.remove(path)
            deleted.append(path)
        except FileNotFoundError:
            pass
        except OSError as e:
            raise ImmichError(f"Cannot delete {name}: {e.strerror}") from None
    ups = []
    for base in (os.path.join(folder, PHOTOS_SUB), os.path.join(folder, VIDEOS_SUB), folder):
        ups += upscaled_copies(base, f"immich_{args.id}")
    for path in ups:
        try:
            os.remove(path)
            deleted.append(path)
        except OSError:
            pass
    return {"deleted": deleted}


SPINNER_FRAMES = 12


def noctalia_font_dir():
    dirs = [os.path.join(d, "noctalia", "assets", "fonts")
            for d in (os.environ.get("XDG_DATA_DIRS") or "/usr/local/share:/usr/share").split(":") if d]
    dirs += ["/usr/share/noctalia/assets/fonts", "/usr/local/share/noctalia/assets/fonts"]
    return next((d for d in dirs if os.path.exists(os.path.join(d, "noctalia-tabler.ttf"))), None)


def cmd_spinner(args):
    """Frames of Noctalia's loader-2 icon in a given colour, each turned a further
    360/SPINNER_FRAMES degrees, for an animated loading indicator (the plugin UI
    can't rotate a glyph). Cached per colour and size."""
    color = args.color.lstrip("#")
    if len(color) != 6 or any(c not in "0123456789abcdefABCDEF" for c in color):
        raise ImmichError("spinner: colour must be #RRGGBB")
    px = max(8, min(int(args.size), 256))
    folder = os.path.join(CACHE_DIR, "spinner", f"{color.lower()}-{px}")
    frames = [os.path.join(folder, f"frame-{i:02d}.png") for i in range(SPINNER_FRAMES)]
    if all(os.path.exists(f) for f in frames):
        return {"frames": frames}
    fonts = noctalia_font_dir()
    if fonts is None:
        raise ImmichError("spinner: Noctalia's icon font was not found")
    try:
        from PIL import Image, ImageDraw, ImageFont
    except ImportError:
        raise ImmichError("spinner: Pillow is not installed") from None
    with open(os.path.join(fonts, "tabler.json"), encoding="utf-8") as fh:
        codepoint = int(json.load(fh)["loader-2"]["codepoint"][2:], 16)
    font = ImageFont.truetype(os.path.join(fonts, "noctalia-tabler.ttf"), px)
    base = Image.new("RGBA", (px, px), (0, 0, 0, 0))
    draw = ImageDraw.Draw(base)
    left, top, right, bottom = draw.textbbox((0, 0), chr(codepoint), font=font)
    rgb = tuple(int(color[i:i + 2], 16) for i in (0, 2, 4))
    draw.text(((px - (right - left)) / 2 - left, (px - (bottom - top)) / 2 - top), chr(codepoint), font=font,
              fill=rgb + (255,))
    os.makedirs(folder, exist_ok=True)
    for i, path in enumerate(frames):
        frame = base.rotate(-i * 360 / SPINNER_FRAMES, resample=Image.BICUBIC)  # clockwise
        tmp = f"{path}.{os.getpid()}.part"
        frame.save(tmp, "PNG")
        os.replace(tmp, path)
    return {"frames": frames}


def clear_edits(folder, stem, monitor):
    """Drops a monitor's edits of `stem` in folder (and the old .crops beside it)."""
    removed = []
    crop_prefix, up_prefix = f"{stem}_crop-{monitor}-", f"{stem}_up-{monitor}."
    for d in (folder, os.path.join(os.path.dirname(folder), LEGACY_CROPS_DIR)):
        try:
            names = os.listdir(d)
        except OSError:
            continue
        for name in names:
            if name.startswith(crop_prefix) or name.startswith(up_prefix):
                c = parse_crop_name(name)
                if c is not None and c["monitor"] == monitor:
                    try:
                        os.remove(os.path.join(d, name))
                        removed.append(os.path.join(d, name))
                    except OSError:
                        pass
    return removed


def cmd_edit_record(args):
    """The last edit of `stem` for a monitor, set from the preview: --src (an upscaled
    copy, kept as a hard link in --dir) or nothing (the original: no edit)."""
    folder = os.path.expanduser(args.dir)
    removed = clear_edits(folder, args.stem, args.monitor)
    if not args.src:
        return {"path": "", "removed": len(removed)}
    src = os.path.expanduser(args.src)
    if not os.path.isfile(src):
        raise ImmichError(f"File not found: {src}")
    os.makedirs(folder, exist_ok=True)
    dest = os.path.join(folder, f"{args.stem}_up-{args.monitor}{os.path.splitext(src)[1].lower()}")
    try:
        os.link(src, dest)  # no extra space; the upscaled copy stays in .upscaled
    except OSError:
        import shutil

        shutil.copy2(src, dest)
    return {"path": dest, "removed": len(removed)}


def migrate_edited(folder):
    """<folder>/.crops -> <folder>/.edited (the old name)."""
    moved = {}
    old, new = os.path.join(folder, LEGACY_CROPS_DIR), os.path.join(folder, CROPS_DIR)
    if not os.path.isdir(old):
        return moved
    os.makedirs(new, exist_ok=True)
    for name in sorted(os.listdir(old)):
        src, dst = os.path.join(old, name), os.path.join(new, name)
        if os.path.isfile(src) and not os.path.exists(dst):
            try:
                os.replace(src, dst)
                moved[src] = dst
            except OSError:
                pass
    try:
        os.rmdir(old)
    except OSError:
        pass
    return moved


def migrate_layout(root):
    """Sort a flat download folder into Photos/ and Videos/: originals into their
    folder, crops into Photos/.crops, .upscaled copies into Photos/.upscaled. Only
    immich_* files; never overwrites; safe to run again (nothing left to move)."""
    moved, skipped = {}, []
    if not os.path.isdir(root):
        return {"moved": moved, "skipped": skipped}
    for sub in (PHOTOS_SUB, VIDEOS_SUB):
        moved.update(migrate_edited(os.path.join(root, sub)))
    ensure_layout(root)

    def move(old, new):
        if os.path.exists(new):
            skipped.append(old)
            return
        try:
            os.replace(old, new)  # same folder tree: a rename, keeps timestamps
            moved[old] = new
        except OSError:
            skipped.append(old)

    for name in sorted(os.listdir(root)):
        old = os.path.join(root, name)
        parsed = parse_local_name(name)
        if not os.path.isfile(old) or parsed is None:
            continue
        if parsed[1]:  # a crop
            move(old, os.path.join(root, PHOTOS_SUB, CROPS_DIR, name))
        else:
            move(old, os.path.join(media_subdir(root, name), name))
    up_old = os.path.join(root, UPSCALED_DIR)
    if os.path.isdir(up_old):
        for name in sorted(os.listdir(up_old)):
            old = os.path.join(up_old, name)
            if os.path.isfile(old) and name.startswith("immich_"):
                move(old, os.path.join(root, PHOTOS_SUB, UPSCALED_DIR, name))
        try:
            os.rmdir(up_old)  # only if nothing else is left in it
        except OSError:
            pass
    return {"moved": moved, "skipped": skipped}


def cmd_migrate(args):
    """Move the plugin's downloads (immich_* originals and crops, and .upscaled/
    copies) from an old download folder to a new one. Never overwrites; leaves
    anything that isn't ours. Returns {moved: {old: new}, skipped: [...]}."""
    import shutil

    if args.layout:
        return migrate_layout(os.path.realpath(os.path.expanduser(args.src)))
    if args.edited:
        return {"moved": migrate_edited(os.path.realpath(os.path.expanduser(args.src))), "skipped": []}
    src = os.path.realpath(os.path.expanduser(args.src))
    dst = os.path.realpath(os.path.expanduser(args.dst))
    moved, skipped = {}, []
    if not os.path.isdir(src) or src == dst:
        return {"moved": moved, "skipped": skipped}
    os.makedirs(dst, exist_ok=True)

    def move(old, new):
        if os.path.exists(new):
            skipped.append(old)
            return
        try:
            shutil.move(old, new)
            moved[old] = new
        except OSError:
            skipped.append(old)

    for name in sorted(os.listdir(src)):
        old = os.path.join(src, name)
        if os.path.isfile(old) and parse_local_name(name) is not None:
            move(old, os.path.join(dst, name))
    up_src = os.path.join(src, UPSCALED_DIR)
    if os.path.isdir(up_src):
        up_dst = os.path.join(dst, UPSCALED_DIR)
        os.makedirs(up_dst, exist_ok=True)
        for name in sorted(os.listdir(up_src)):
            old = os.path.join(up_src, name)
            if os.path.isfile(old) and name.startswith("immich_"):
                move(old, os.path.join(up_dst, name))
        try:
            os.rmdir(up_src)
        except OSError:
            pass
    try:
        os.rmdir(src)  # only if nothing else is left in it
    except OSError:
        pass
    return {"moved": moved, "skipped": skipped}


def cmd_infos(args):
    """Name / favorite / size of several assets at once (no thumbnails)."""
    ids = [i for i in (args.ids or "").split(",") if i.strip()][:200]

    def one(asset_id):
        try:
            a = request("GET", f"/assets/{asset_id}") or {}
        except ImmichError:
            return None
        if not a.get("id"):
            return None
        item = to_item(a)
        item.pop("thumb", None)
        return item

    with ThreadPoolExecutor(max_workers=8) as pool:
        items = [i for i in pool.map(one, ids) if i]
    return {"items": items}


# ── My wallpapers (the user's own images) ────────────────────────────────────
MY_EXTS = {".jpg", ".jpeg", ".png", ".webp", ".bmp"} | LIVE_EXTS
MY_MAX_DEPTH = 2


def my_files(folder, exclude):
    exclude = {os.path.realpath(e) for e in exclude if e}
    out = []
    base_depth = folder.rstrip(os.sep).count(os.sep)
    for root, dirs, files in os.walk(folder):
        dirs[:] = [
            d for d in dirs
            if not d.startswith(".")
            and os.path.realpath(os.path.join(root, d)) not in exclude
            and root.count(os.sep) - base_depth < MY_MAX_DEPTH - 1
        ]
        for name in files:
            if name.startswith(".") or os.path.splitext(name)[1].lower() not in MY_EXTS:
                continue
            out.append(os.path.join(root, name))
    return out


def cmd_mine(args):
    folder = os.path.expanduser(args.dir)
    if not os.path.isdir(folder):
        return {"items": [], "dir": folder, "bytes": 0}
    entries = []
    for path in my_files(folder, args.exclude or []):
        try:
            entries.append((path, os.stat(path)))
        except OSError:
            pass
    entries.sort(key=lambda e: e[1].st_mtime, reverse=True)
    crops_by_stem = {}
    for sub in (CROPS_DIR, LEGACY_CROPS_DIR):
        try:
            for name in os.listdir(os.path.join(folder, sub)):
                c = parse_crop_name(name)
                if c is not None:
                    crops_by_stem.setdefault(c["stem"], []).append(crop_entry(os.path.join(folder, sub, name)))
        except OSError:
            pass

    def build(entry):
        path, st = entry
        thumb, _ = local_thumb(path, st)
        w, h = cached_size(path, st)
        return {
            "path": path,
            "file": os.path.basename(path),
            "rel": os.path.relpath(path, folder),
            "width": w,
            "height": h,
            "bytes": st.st_size,
            "mtime": int(st.st_mtime),
            "thumb": thumb or ("" if live_kind(path) == "video" else path),
            "kind": live_kind(path),
            "crops": crops_by_stem.get(os.path.splitext(os.path.basename(path))[0], []),
            **cached_color(thumb),
        }

    with ThreadPoolExecutor(max_workers=6) as pool:
        items = list(pool.map(build, entries))
    born = birth_times([i["path"] for i in items])  # when each was added (Recently downloaded sort)
    for i in items:
        i["added"] = born.get(i["path"], i["mtime"])
    save_size_cache()
    return {"items": items, "dir": folder, "bytes": sum(i["bytes"] for i in items)}


def pick_images():
    """Native file chooser (zenity / kdialog / yad). Returns a list of paths, [] if
    cancelled, or None when no chooser is installed."""
    import shutil

    home = os.path.expanduser("~")
    exts = sorted(e.lstrip(".") for e in MY_EXTS)
    pattern = " ".join(f"*.{e} *.{e.upper()}" for e in exts)
    choosers = []
    if shutil.which("zenity"):
        choosers.append(["zenity", "--file-selection", "--multiple", "--separator=\n",
                         "--title=Add wallpapers", f"--file-filter=Images and videos | {pattern}", f"--filename={home}/"])
    if shutil.which("kdialog"):
        choosers.append(["kdialog", "--title", "Add wallpapers", "--getopenfilename", home,
                         "image/jpeg image/png image/webp image/bmp image/gif video/mp4 video/webm "
                         "video/quicktime video/x-matroska video/x-m4v video/x-msvideo",
                         "--multiple", "--separate-output"])
    if shutil.which("yad"):
        choosers.append(["yad", "--file", "--multiple", "--separator=\n", "--title=Add wallpapers",
                         f"--file-filter=Images and videos | {pattern}", f"--filename={home}/"])
    if not choosers:
        return None
    try:
        res = subprocess.run(choosers[0], capture_output=True, text=True, timeout=1800)
    except (OSError, subprocess.SubprocessError):
        return []
    if res.returncode != 0:
        return []  # cancelled
    return [p for p in res.stdout.splitlines() if p.strip()]


def cmd_import(args):
    import shutil

    dest_dir = os.path.expanduser(args.dir)
    files = args.files or []
    if not files:
        picked = pick_images()
        if picked is None:
            raise ImmichError("No file chooser found: install zenity, kdialog or yad, or copy images into the folder")
        files = picked
    os.makedirs(dest_dir, exist_ok=True)
    added, skipped = [], []
    for src in files:
        src = os.path.expanduser(src)
        if not os.path.isfile(src) or os.path.splitext(src)[1].lower() not in MY_EXTS:
            skipped.append(src)
            continue
        if os.path.realpath(os.path.dirname(src)) == os.path.realpath(dest_dir):
            skipped.append(src)  # already there
            continue
        stem, ext = os.path.splitext(os.path.basename(src))
        dest = os.path.join(dest_dir, stem + ext)
        n = 2
        while os.path.exists(dest):
            dest = os.path.join(dest_dir, f"{stem} ({n}){ext}")
            n += 1
        shutil.copy2(src, dest)
        os.utime(dest)  # newest first in the grid
        added.append(dest)
    return {"added": added, "skipped": skipped}


def cmd_trash(args):
    """Move one of the user's own wallpapers to the trash (never a hard delete)."""
    import shutil

    folder = os.path.realpath(os.path.expanduser(args.dir))
    path = os.path.realpath(os.path.expanduser(args.path))
    if not path.startswith(folder + os.sep) or os.path.splitext(path)[1].lower() not in MY_EXTS:
        raise ImmichError("Refusing to remove a file outside My wallpapers")
    for cmd in (["gio", "trash", path], ["trash-put", path], ["kioclient", "move", path, "trash:/"]):
        if shutil.which(cmd[0]):
            res = subprocess.run(cmd, capture_output=True, text=True, timeout=30)
            if res.returncode == 0:
                stem = os.path.splitext(os.path.basename(path))[0]
                for copy in upscaled_copies(folder, stem):  # its upscaled versions go too
                    subprocess.run(cmd[:-1] + [copy] if cmd[0] != "kioclient" else ["kioclient", "move", copy, "trash:/"],
                                   capture_output=True, timeout=30)
                return {"trashed": path}
            raise ImmichError((res.stderr or "trash failed").strip()[:200])
    raise ImmichError("No trash tool found (gio, trash-put or kioclient)")


# ── Upscayl ──────────────────────────────────────────────────────────────────
# Upscaling uses the upscayl-bin engine that ships with the Upscayl app (Flatpak,
# AUR / .deb / .rpm install, or AppImage extracted under /opt), with its models.
UPSCALED_DIR = ".upscaled"
UPSCALE_MAX_PIXELS = 200_000_000  # bigger results are slow, huge, and of no use as a wallpaper
UPSCAYL_INPUT_EXTS = {".jpg", ".jpeg", ".png", ".webp"}


def find_upscayl():
    """(bin, models_dir) of an installed Upscayl, or (None, None)."""
    import shutil

    candidates = []
    env = os.environ.get("UPSCAYL_BIN")
    if env:
        candidates.append(env)
    which = shutil.which("upscayl-bin")
    if which:
        candidates.append(which)
    for app_dir in ("/opt/Upscayl", "/opt/upscayl", "/usr/lib/upscayl", "/usr/share/upscayl", "/usr/lib/Upscayl"):
        candidates.append(os.path.join(app_dir, "resources", "bin", "upscayl-bin"))
    if shutil.which("flatpak"):
        for scope in ("--user", "--system"):
            try:
                res = subprocess.run(["flatpak", "info", scope, "--show-location", "org.upscayl.Upscayl"],
                                     capture_output=True, text=True, timeout=10)
            except (OSError, subprocess.TimeoutExpired):
                continue
            if res.returncode == 0 and res.stdout.strip():
                candidates.append(os.path.join(res.stdout.strip(), "files", "upscayl", "resources", "bin", "upscayl-bin"))
    for binary in candidates:
        binary = os.path.realpath(os.path.expanduser(binary))
        if not (os.path.isfile(binary) and os.access(binary, os.X_OK)):
            continue
        base = os.path.dirname(os.path.dirname(binary))
        for models in (os.path.join(base, "models"), os.path.join(os.path.dirname(binary), "models"),
                       "/usr/share/upscayl/models"):
            if os.path.isdir(models):
                return binary, models
    return None, None


def upscayl_models(models_dir):
    names = set()
    for name in os.listdir(models_dir):
        stem, ext = os.path.splitext(name)
        if ext == ".param" and os.path.exists(os.path.join(models_dir, stem + ".bin")):
            names.add(stem)
    return sorted(names)


def cmd_upscayl_info(_args):
    binary, models = find_upscayl()
    if binary is None:
        return {"available": False, "models": []}
    return {"available": True, "bin": binary, "models": upscayl_models(models)}


def cmd_upscale(args):
    """Upscale --src with Upscayl into --dir/.upscaled/<stem>_upscayl-<n>x-<model>.jpg
    (reused when it already exists and is newer than the source)."""
    import re
    import tempfile

    binary, models_dir = find_upscayl()
    if binary is None:
        raise ImmichError("Upscayl is not installed (flatpak install flathub org.upscayl.Upscayl)")
    model = args.model
    if model not in upscayl_models(models_dir):
        raise ImmichError(f"Upscayl has no model called {model}")
    scale = int(args.scale)
    if scale not in (2, 3, 4):
        raise ImmichError("Scale must be 2, 3 or 4")
    src = os.path.expanduser(args.src)
    w, h = image_size(src)
    if w * h * scale * scale > UPSCALE_MAX_PIXELS:
        raise ImmichError(f"{w * scale} × {h * scale} would be too large; pick a smaller scale")

    folder = os.path.join(os.path.expanduser(args.dir), UPSCALED_DIR)
    os.makedirs(folder, exist_ok=True)
    stem = re.sub(r"[^\w.\-]+", "_", args.stem)[:120]
    dest = os.path.join(folder, f"{stem}_upscayl-{scale}x-{model}.jpg")
    if os.path.exists(dest) and os.path.getmtime(dest) >= os.path.getmtime(src):
        dw, dh = image_size(dest)
        return {"path": dest, "width": dw, "height": dh, "cached": True}

    with tempfile.TemporaryDirectory(prefix="upscayl-", dir=folder) as tmp:
        source = src
        if os.path.splitext(src)[1].lower() not in UPSCAYL_INPUT_EXTS:
            source = os.path.join(tmp, "input.png")  # e.g. BMP: Upscayl only reads jpg/png/webp
            open_image(src).convert("RGB").save(source)
        out = os.path.join(tmp, "output.jpg")
        cmd = [binary, "-i", source, "-o", out, "-s", str(scale), "-m", models_dir, "-n", model, "-f", "jpg"]
        res = subprocess.run(cmd, capture_output=True, text=True, timeout=60 * 60)
        if res.returncode != 0 or not os.path.exists(out):
            lines = [l for l in (res.stderr or res.stdout or "").splitlines() if l.strip() and "%" not in l]
            raise ImmichError("Upscayl failed: " + (lines[-1].strip() if lines else f"exit code {res.returncode}")[:200])
        os.replace(out, dest)
    dw, dh = image_size(dest)
    return {"path": dest, "width": dw, "height": dh, "cached": False}


def upscaled_copies(folder, stem):
    up = os.path.join(folder, UPSCALED_DIR)
    try:
        names = os.listdir(up)
    except OSError:
        return []
    prefix = f"{stem}_upscayl-"
    return [os.path.join(up, n) for n in names if n.startswith(prefix)]


# ── Live crop stream (ui.pixelStream companion) ───────────────────────────────
# Noctalia connects to a SOCK_SEQPACKET socket and asks for frames; we answer with
# RGBA frames in sealed memfd buffers. The panel/preview writes the crop settings to
# a small JSON file (--params) on every drag / wheel / slider change; this loop picks
# them up and renders from an in-memory editing copy, so dragging stays smooth.
# Protocol (all fields little-endian u32):
#   Noctalia -> us: HELLO (1, version 1), REQUEST (2, 0)
#   us -> Noctalia: BUFFER (1, id, width, height) + 1 fd via SCM_RIGHTS, FRAME (2, id)
STREAM_IDLE_EXIT_S = 10  # no connection for this long (after the first one): quit
STREAM_MAX_S = 2 * 60 * 60


class FrameBuffer:
    def __init__(self, width, height):
        import fcntl
        import mmap

        self.width, self.height = width, height
        size = width * height * 4
        self.fd = os.memfd_create("immich-crop", os.MFD_CLOEXEC | os.MFD_ALLOW_SEALING)
        os.ftruncate(self.fd, size)
        fcntl.fcntl(self.fd, fcntl.F_ADD_SEALS, fcntl.F_SEAL_SHRINK)
        self.map = mmap.mmap(self.fd, size)

    def write(self, img):
        self.map.seek(0)
        self.map.write(img.tobytes())

    def write_raw(self, data):
        self.map.seek(0)
        self.map.write(data)

    def close(self):
        self.map.close()
        os.close(self.fd)


def cmd_stream(args):
    import select
    import socket
    import struct
    import time

    def read_params():
        try:
            with open(args.params, encoding="utf-8") as fh:
                return json.load(fh)
        except (OSError, ValueError):
            return None

    sock_path = args.socket
    try:
        os.unlink(sock_path)
    except FileNotFoundError:
        pass
    server = socket.socket(socket.AF_UNIX, socket.SOCK_SEQPACKET)
    server.bind(sock_path)
    server.listen(2)
    server.setblocking(False)

    work = {}  # src path -> editing copy (kept in memory)
    buffers = [None, None]
    conn = None
    outstanding = False  # Noctalia asked for a frame we haven't sent
    locked = None  # buffer id sent in the last FRAME, until the next REQUEST
    ready = None  # buffer id holding a rendered frame not sent yet
    rendered_key = None
    last_rendered = None  # buffer id of the newest rendered frame
    conn_frames = 0  # frames sent on the current connection
    sent_sizes = {}
    started = time.monotonic()
    last_connected = time.monotonic()

    def send_buffer(i):
        b = buffers[i]
        conn.sendmsg(
            [struct.pack("<4I", 1, i, b.width, b.height)],
            [(socket.SOL_SOCKET, socket.SCM_RIGHTS, struct.pack("i", b.fd))],
        )
        sent_sizes[i] = (b.width, b.height)

    def send_frame(i):
        nonlocal locked, ready, outstanding, conn_frames
        if sent_sizes.get(i) != (buffers[i].width, buffers[i].height):
            send_buffer(i)
        conn.send(struct.pack("<2I", 2, i))
        locked, ready, outstanding = i, None, False
        conn_frames += 1

    def render(params):
        nonlocal ready, last_rendered
        src = params.get("src")
        if not src:
            return False
        img = work.get(src)
        if img is None:
            img = work_copy(src)
            work.clear()
            work[src] = img
        w = max(16, min(4096, int(params.get("width") or 800)))
        h = max(16, min(4096, int(params.get("height") or 450)))
        if w * h > 4_000_000:
            scale = (4_000_000 / (w * h)) ** 0.5
            w, h = int(w * scale), int(h * scale)
        target = ready if ready is not None else (1 if locked == 0 else 0)
        if buffers[target] is None or (buffers[target].width, buffers[target].height) != (w, h):
            if buffers[target] is not None:
                buffers[target].close()
            buffers[target] = FrameBuffer(w, h)
            sent_sizes.pop(target, None)
        frame = render_crop(
            img, float(params.get("ratio") or w / h), float(params.get("zoom") or 1),
            float(params.get("px", 0.5)), float(params.get("py", 0.5)), w, h,
            params.get("fill") or "#000000", fast=True,
        ).convert("RGBA")
        buffers[target].write(frame)
        ready = last_rendered = target
        return True

    while True:
        now = time.monotonic()
        if now - started > STREAM_MAX_S:
            break
        params = read_params()
        if params is None or params.get("quit"):
            break
        if conn is None and now - last_connected > STREAM_IDLE_EXIT_S:
            break

        key = json.dumps(params, sort_keys=True)
        if key != rendered_key:
            try:
                if render(params):
                    rendered_key = key
            except Exception as e:  # keep serving; report once on stderr
                print(f"render failed: {e}", file=sys.stderr)
                rendered_key = key
            if conn is not None and outstanding and ready is not None:
                try:
                    send_frame(ready)
                except OSError:
                    conn.close()
                    conn = None

        watch = [server] + ([conn] if conn is not None else [])
        readable, _, _ = select.select(watch, [], [], 0.012)
        for r in readable:
            if r is server:
                try:
                    new_conn, _ = server.accept()
                except OSError:
                    continue
                if conn is not None:
                    conn.close()
                conn = new_conn
                conn.setblocking(True)
                last_connected = time.monotonic()
                outstanding, locked, conn_frames = False, None, 0
                sent_sizes.clear()
                continue
            try:
                msg = conn.recv(64)
            except OSError:
                msg = b""
            if len(msg) < 8:
                conn.close()
                conn = None
                last_connected = time.monotonic()
                continue
            kind, value = struct.unpack("<2I", msg[:8])
            if kind == 1 and value != 1:  # HELLO with a protocol version we don't speak
                conn.close()
                conn = None
                continue
            if kind == 2:  # REQUEST
                locked = None
                outstanding = True
                if ready is None and conn_frames == 0 and last_rendered is not None:
                    ready = last_rendered  # a fresh connection gets the current frame
                if ready is not None:
                    try:
                        send_frame(ready)
                    except OSError:
                        conn.close()
                        conn = None
        if conn is not None:
            last_connected = time.monotonic()

    if conn is not None:
        conn.close()
    server.close()
    try:
        os.unlink(sock_path)
    except OSError:
        pass
    return {"stopped": True}




# ── Streaming Immich videos for the preview (no download) ─────────────────────
# ffmpeg reads them through a relay on 127.0.0.1 that adds the API key, so the key is
# never on a command line (other users can read those in /proc). The relay only
# answers paths carrying a random token and only these two Immich endpoints.
RELAY = None  # (port, token)


def start_relay():
    global RELAY
    if RELAY is not None:
        return RELAY
    import http.server
    import secrets
    import shutil
    import threading

    token = secrets.token_hex(16)

    class Handler(http.server.BaseHTTPRequestHandler):
        def log_message(self, *_args):
            pass

        def do_GET(self):
            parts = self.path.strip("/").split("/")
            if len(parts) != 3 or parts[0] != token or not all(c.isalnum() or c == "-" for c in parts[1]):
                self.send_error(404)
                return
            path = f"/assets/{parts[1]}/video/playback" if parts[2] == "video" else f"/assets/{parts[1]}/original"
            extra = {"Accept": "*/*"}
            if self.headers.get("Range"):
                extra["Range"] = self.headers["Range"]
            try:
                resp = request("GET", path, raw=True, extra_headers=extra)
            except ImmichError:
                self.send_error(502)
                return
            with resp:
                self.send_response(resp.status)
                for name in ("Content-Type", "Content-Length", "Content-Range", "Accept-Ranges"):
                    if resp.headers.get(name):
                        self.send_header(name, resp.headers[name])
                self.end_headers()
                try:
                    shutil.copyfileobj(resp, self.wfile, 256 * 1024)
                except (BrokenPipeError, ConnectionResetError, OSError):
                    pass  # ffmpeg seeked / looped and dropped this connection

    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    server.daemon_threads = True
    threading.Thread(target=server.serve_forever, daemon=True).start()
    RELAY = (server.server_address[1], token)
    return RELAY


def stream_source(src, hints=None):
    """What the video stream plays: a local file, or "immich:<id>[:gif]" streamed from
    the server. Returns (ffmpeg input, width, height, duration s, still image path).
    hints (from the panel: vw, vh, duration, thumb) spare slow first requests: a
    server can take seconds to answer the first request for a video."""
    if not src.startswith("immich:"):
        vw, vh = video_size(src) if live_kind(src) == "video" else image_size(src)
        return src, vw, vh, media_duration(src), None
    hints = hints or {}
    _, asset_id, *rest = src.split(":")
    kind = "gif" if rest and rest[0] == "gif" else "video"
    vw, vh = int(hints.get("vw") or 0), int(hints.get("vh") or 0)
    duration = float(hints.get("duration") or 0)
    if vw <= 0 or vh <= 0:
        info = request("GET", f"/assets/{asset_id}") or {}
        vw, vh = dimensions(info)
        duration = duration or duration_seconds(info.get("duration"))
    port, token = start_relay()
    sharp = os.path.join(CACHE_DIR, "stills", f"{asset_id}.jpg")
    still = sharp
    if not os.path.exists(sharp):
        # The grid thumbnail now; the sharper preview image is fetched meanwhile and
        # used for the crop stills once it is there.
        def fetch():
            try:
                resp = request("GET", f"/assets/{asset_id}/thumbnail", params={"size": "preview"}, raw=True)
                os.makedirs(os.path.dirname(sharp), exist_ok=True)
                save_stream(resp, sharp)
            except ImmichError:
                pass

        import threading

        threading.Thread(target=fetch, daemon=True).start()
        thumb = hints.get("thumb")
        still = thumb if isinstance(thumb, str) and os.path.exists(thumb) else None
    return f"http://127.0.0.1:{port}/{token}/{asset_id}/{kind}", vw, vh, duration, still


VIDEO_STREAM_MAX_PIXELS = 1_200_000  # frames are scaled up by the UI; keeps the pipe light
VIDEO_STREAM_FPS = 30


def crop_window(vw, vh, ratio, zoom, px, py):
    """Fill mode: the part of a vw x vh video a screen of shape `ratio` (w/h) shows at
    `zoom` (1 = just covers it, up to 5), placed at px / py (0 = left / top edge, 1 =
    right / bottom). Returns even (cw, ch, x, y) in video pixels."""
    if vw <= 0 or vh <= 0 or ratio <= 0:
        return None
    cw, ch = (vh * ratio, vh) if vw / vh > ratio else (vw, vw / ratio)
    z = max(1.0, min(5.0, float(zoom or 1)))
    cw, ch = cw / z, ch / z
    px = max(0.0, min(1.0, float(0.5 if px is None else px)))
    py = max(0.0, min(1.0, float(0.5 if py is None else py)))

    def even(v):
        return max(2, int(v) // 2 * 2)

    cw, ch = min(even(cw), even(vw)), min(even(ch), even(vh))
    return cw, ch, int((vw - cw) * px) // 2 * 2, int((vh - ch) * py) // 2 * 2


def video_filter(params, w, h):
    """ffmpeg -vf chain: the video placed in a w x h frame the way the wallpaper would be.
    fast_bilinear: a preview needs no better, and scaling 4K frames dominates the cost."""
    fill = params.get("fill") or "stretch"
    bg = params.get("bg") or "#000000"
    sc = "scale=flags=fast_bilinear"
    pad = f"pad={w}:{h}:(ow-iw)/2:(oh-ih)/2:color={bg}"
    window = params.get("_window")
    if fill == "crop" and window:
        # Cut the visible part out of the full-size frames first, then scale only that;
        # the crop moves / resizes live through ffmpeg commands (see cmd_video_stream).
        cw, ch, x, y = window
        chain = f"crop@pan=w={cw}:h={ch}:x={x}:y={y},{sc}:w={w}:h={h}"
    elif fill == "crop":
        chain = f"{sc}:w={w}:h={h}:force_original_aspect_ratio=increase,crop={w}:{h}"
    elif fill == "fit":
        chain = f"{sc}:w={w}:h={h}:force_original_aspect_ratio=decrease,{pad}"
    elif fill == "center":
        # Actual size: one video pixel per monitor pixel, i.e. `scale` preview pixels each.
        f = max(0.01, float(params.get("scale") or 1))
        chain = (f"{sc}:w='max(2,trunc(iw*{f:.5f}/2)*2)':h='max(2,trunc(ih*{f:.5f}/2)*2)',"
                 f"crop='min(iw,{w})':'min(ih,{h})',{pad}")
    else:  # stretch, or the photo view (frame already has the video's shape)
        chain = f"{sc}:w={w}:h={h}"
    return f"fps={VIDEO_STREAM_FPS},{chain},format=rgba"


def cmd_video_stream(args):
    """Plays a video / GIF into a Noctalia ui.pixelStream (same protocol as `stream`),
    looping, without sound, decoded live by ffmpeg. Driven by the params file:
    {src, width, height, fill, scale, bg} or {"quit": true}."""
    import select
    import socket
    import struct
    import time

    def read_params():
        try:
            with open(args.params, encoding="utf-8") as fh:
                return json.load(fh)
        except (OSError, ValueError):
            return None

    sock_path = args.socket
    try:
        os.unlink(sock_path)
    except FileNotFoundError:
        pass
    server = socket.socket(socket.AF_UNIX, socket.SOCK_SEQPACKET)
    server.bind(sock_path)
    server.listen(2)
    server.setblocking(False)

    buffers = [None, None]
    sent_sizes = {}
    conn = None
    outstanding = False
    locked = None
    ready = None
    conn_frames = 0
    proc = None
    proc_key = None
    pan_state = None  # (video w, h, window) while the crop is driven by commands
    still = None  # full-size still frame (PIL) shown while the crop is being moved
    still_src = None
    hold_until = 0.0  # ffmpeg frames are dropped until then (they lag the crop commands)
    restart_at = None  # zoom changed: restart ffmpeg (new crop size) once the wheel settles
    source = None  # (src, ffmpeg input, width, height, duration, still) for the current src
    move_at = None  # position changed: send ffmpeg the new crop offset once the drag settles
    proc_started = 0.0
    proc_seek = 0.0
    duration = 0.0  # seconds, to resume a restarted stream where it was
    frame_w = frame_h = 0
    pending = bytearray()
    params = None
    params_read = 0.0
    started = last_connected = time.monotonic()

    def stop_ffmpeg():
        nonlocal proc
        if proc is not None:
            try:
                proc.kill()
                proc.wait(timeout=2)
            except (OSError, subprocess.SubprocessError):
                pass
            proc = None

    def window_for(p):
        if pan_state is None or not p.get("ratio"):
            return None
        vw, vh, _ = pan_state
        return crop_window(vw, vh, float(p["ratio"]), p.get("zoom"), p.get("px"), p.get("py"))

    def show_still(window):
        """The new crop at once, from the still frame: ffmpeg's own frames reflect a crop
        change only after ~0.3 s (move) to ~1.5 s (resize)."""
        nonlocal still, still_src, ready
        if still_src != params["src"]:
            still, still_src = None, params["src"]
        if still and params["src"].startswith("immich:") and still.width < 600:
            still = None  # the thumbnail stood in; the preview-size image may be there now
        if still is None:
            try:
                from PIL import Image

                still_path = source[5] if source is not None and source[0] == params["src"] and source[5] else None
                if params["src"].startswith("immich:"):
                    sharper = os.path.join(CACHE_DIR, "stills", params["src"].split(":")[1] + ".jpg")
                    if os.path.exists(sharper):
                        still_path = sharper
                with Image.open(still_path or poster_for(params["src"])) as img:
                    still = img.convert("RGB")
            except Exception:  # no Pillow / no frame: the video catches up on its own
                still = False
        if not still:
            return
        if window is None:
            frame = still  # the whole picture (photo view)
        else:
            cw, ch, x, y = window
            sx, sy = still.width / pan_state[0], still.height / pan_state[1]
            frame = still.crop((int(x * sx), int(y * sy), int((x + cw) * sx), int((y + ch) * sy)))
        frame = frame.resize((frame_w, frame_h), 2).convert("RGBA")  # 2 = bilinear
        target = ready if ready is not None else (1 if locked == 0 else 0)
        b = buffers[target]
        if b is None or (b.width, b.height) != (frame_w, frame_h):
            if b is not None:
                b.close()
            buffers[target] = FrameBuffer(frame_w, frame_h)
            sent_sizes.pop(target, None)
        buffers[target].write(frame)
        ready = target

    def pan_to(p):
        """Moves the running crop live (ffmpeg commands, the video keeps playing). A new
        crop size (zoom) restarts ffmpeg once the wheel settles: resizing live lags too
        unpredictably. Either way the still frame shows the new crop at once."""
        nonlocal pan_state, hold_until, restart_at, move_at
        window = window_for(p)
        if window is None or proc is None or proc.stdin is None or window == pan_state[2]:
            return
        resized = pan_state[2] is None or window[:2] != pan_state[2][:2]
        pan_state = (pan_state[0], pan_state[1], window)
        hold_until = float("inf")  # stale frames: keep the still until the stream has caught up
        if resized:
            restart_at = time.monotonic() + 0.35
        else:
            # ffmpeg handles about one command per frame: commands sent on every drag step
            # would pile up (and replay old positions), so only the settled one is sent.
            move_at = time.monotonic() + 0.25
        show_still(window)

    def send_move():
        """The settled crop offset to the running ffmpeg (x / y only; sizes restart it)."""
        nonlocal hold_until
        if proc is None or proc.stdin is None or pan_state is None or pan_state[2] is None:
            return
        _, _, x, y = pan_state[2]
        try:
            proc.stdin.write(f"ccrop@pan -1 x {x}\nccrop@pan -1 y {y}\n".encode())
            proc.stdin.flush()
        except OSError:
            return
        hold_until = time.monotonic() + 0.6

    def start_ffmpeg(p, seek=0.0):
        nonlocal proc, frame_w, frame_h, pending, pan_state, proc_started, proc_seek, duration, hold_until, move_at, source
        stop_ffmpeg()
        pan_state = None
        hold_until = 0.0
        move_at = None
        if source is None or source[0] != p["src"]:
            source = (p["src"],) + stream_source(p["src"], p)  # local file, or streamed from Immich
            duration = source[4]
        if p.get("fill") == "crop" and p.get("ratio"):
            vw, vh = source[2], source[3]
            if vw > 0 and vh > 0:
                pan_state = (vw, vh, None)
                window = window_for(p)
                pan_state = (vw, vh, window)
                p = dict(p, _window=window)
        w = max(16, min(4096, int(p.get("width") or 800)))
        h = max(16, min(4096, int(p.get("height") or 450)))
        if w * h > VIDEO_STREAM_MAX_PIXELS:
            k = (VIDEO_STREAM_MAX_PIXELS / (w * h)) ** 0.5
            w, h = max(16, int(w * k)), max(16, int(h * k))
            if p.get("fill") == "center":
                p = dict(p, scale=float(p.get("scale") or 1) * k)
        frame_w, frame_h, pending = w, h, bytearray()
        live_pan = pan_state is not None
        # With a movable crop, ffmpeg takes commands on stdin (so no -nostdin then).
        if duration <= 0 and not p["src"].startswith("immich:"):
            duration = media_duration(p["src"])
        seek = seek % duration if duration > 0 else 0.0
        proc_started, proc_seek = time.monotonic(), seek
        cmd = ["ffmpeg"] + ([] if live_pan else ["-nostdin"]) + [
            "-v", "error", "-hwaccel", "auto", "-stream_loop", "-1", "-re"] + (
            ["-ss", f"{seek:.3f}"] if seek > 0.05 else []) + ["-i", source[1],
            "-an", "-vf", video_filter(p, w, h), "-f", "rawvideo", "-"]
        proc = subprocess.Popen(cmd, stdin=subprocess.PIPE if live_pan else subprocess.DEVNULL,
                                stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
        if source[5] and p.get("fill") in ("crop", "stretch"):
            # Streamed from Immich: the server can take seconds to start sending (first
            # request for a video), so the still frame stands in until frames arrive.
            show_still(pan_state[2] if pan_state is not None else None)
        os.set_blocking(proc.stdout.fileno(), False)

    def send_frame(i):
        nonlocal locked, ready, outstanding, conn_frames
        b = buffers[i]
        if sent_sizes.get(i) != (b.width, b.height):
            conn.sendmsg([struct.pack("<4I", 1, i, b.width, b.height)],
                         [(socket.SOL_SOCKET, socket.SCM_RIGHTS, struct.pack("i", b.fd))])
            sent_sizes[i] = (b.width, b.height)
        conn.send(struct.pack("<2I", 2, i))
        locked, ready, outstanding = i, None, False
        conn_frames += 1

    try:
        while True:
            now = time.monotonic()
            if now - started > STREAM_MAX_S:
                break
            if conn is None and now - last_connected > STREAM_IDLE_EXIT_S:
                break
            if now - params_read > 0.04:  # follow the editor (fill, size, crop) closely
                params_read = now
                params = read_params()
                if params is None or params.get("quit"):
                    break
                key = json.dumps({k: params.get(k) for k in ("src", "width", "height", "fill", "scale", "bg", "ratio")}, sort_keys=True)
                if key != proc_key and params.get("src"):
                    proc_key = key
                    start_ffmpeg(params)
                elif restart_at is not None and now >= restart_at:
                    restart_at = move_at = None  # zoom settled: same position in the video, new crop size
                    start_ffmpeg(params, proc_seek + (now - proc_started))
                elif move_at is not None and now >= move_at and window_for(params) == pan_state[2]:
                    move_at = None
                    send_move()
                elif pan_state is not None:
                    pan_to(params)  # zoom / position changed: move the crop live
                # A frame made here (still / new crop) goes out if Noctalia is waiting.
                if conn is not None and outstanding and ready is not None:
                    try:
                        send_frame(ready)
                    except OSError:
                        conn.close()
                        conn = None
            if proc is not None and proc.poll() is not None:
                proc_key = None  # ended (bad file?): try again on the next params read
                proc = None

            watch = [server] + ([conn] if conn is not None else []) + ([proc.stdout] if proc is not None else [])
            readable, _, _ = select.select(watch, [], [], 0.05)
            for r in readable:
                if proc is not None and r is proc.stdout:
                    try:
                        chunk = os.read(proc.stdout.fileno(), 1 << 20)
                    except BlockingIOError:
                        chunk = None
                    if chunk:
                        pending += chunk
                        size = frame_w * frame_h * 4
                        while len(pending) >= size:
                            frame = bytes(pending[:size])
                            del pending[:size]
                            if time.monotonic() < hold_until:
                                continue  # still showing the moved crop; this frame is stale
                            target = ready if ready is not None else (1 if locked == 0 else 0)
                            b = buffers[target]
                            if b is None or (b.width, b.height) != (frame_w, frame_h):
                                if b is not None:
                                    b.close()
                                buffers[target] = FrameBuffer(frame_w, frame_h)
                                sent_sizes.pop(target, None)
                            buffers[target].write_raw(frame)
                            ready = target
                        if conn is not None and outstanding and ready is not None:
                            try:
                                send_frame(ready)
                            except OSError:
                                conn.close()
                                conn = None
                    continue
                if r is server:
                    try:
                        new_conn, _ = server.accept()
                    except OSError:
                        continue
                    if conn is not None:
                        conn.close()
                    conn = new_conn
                    conn.setblocking(True)
                    last_connected = time.monotonic()
                    outstanding, locked, conn_frames = False, None, 0
                    sent_sizes.clear()
                    continue
                try:
                    msg = conn.recv(64)
                except OSError:
                    msg = b""
                if len(msg) < 8:
                    conn.close()
                    conn = None
                    last_connected = time.monotonic()
                    continue
                kind, value = struct.unpack("<2I", msg[:8])
                if kind == 1 and value != 1:
                    conn.close()
                    conn = None
                    continue
                if kind == 2:  # REQUEST: the next frame, as soon as one is decoded
                    locked = None
                    outstanding = True
                    if ready is not None:
                        try:
                            send_frame(ready)
                        except OSError:
                            conn.close()
                            conn = None
            if conn is not None:
                last_connected = time.monotonic()
    finally:
        stop_ffmpeg()
        if conn is not None:
            conn.close()
        server.close()
        for b in buffers:
            if b is not None:
                b.close()
        try:
            os.unlink(sock_path)
        except OSError:
            pass
    return {"stopped": True}


def cmd_favorite(args):
    value = args.value == "true"
    # PUT /assets/{id} needs the asset.update permission on the API key.
    res = request("PUT", f"/assets/{args.id}", {"isFavorite": value}) or {}
    return {"id": args.id, "favorite": bool(res.get("isFavorite", value))}



# ── Live wallpapers (mpvpaper) ─────────────────────────────────────────────────
# Every mpvpaper this plugin starts carries this mpv title, so only those are ever
# stopped; an mpvpaper the user runs themselves is left alone.
LIVE_TAG = "immich-wallpapers-live"
FILL_OPTIONS = {
    "crop": ["panscan=1.0"],  # fill the screen, cut the overflow (Noctalia's "crop")
    "fit": ["panscan=0.0"],  # whole video, bars where the ratio differs
    "stretch": ["keepaspect=no"],
    "center": ["video-unscaled=yes"],  # native size, centred
}


def live_processes():
    """[{pid, output, path}] for the mpvpaper processes this plugin started."""
    out = []
    for entry in os.listdir("/proc"):
        if not entry.isdigit():
            continue
        try:
            with open(f"/proc/{entry}/cmdline", "rb") as fh:
                argv = [a.decode("utf-8", "replace") for a in fh.read().split(b"\0") if a]
        except OSError:
            continue
        if len(argv) < 3 or os.path.basename(argv[0]) != "mpvpaper":
            continue
        if not any(f"title={LIVE_TAG}" in a for a in argv):
            continue
        out.append({"pid": int(entry), "output": argv[-2], "path": argv[-1], "argv": argv[1:]})
    return out


def stop_processes(procs):
    import signal
    import time

    for p in procs:
        try:
            os.kill(p["pid"], signal.SIGTERM)
        except OSError:
            pass
    deadline = time.time() + 2
    for p in procs:
        while time.time() < deadline and os.path.exists(f"/proc/{p['pid']}"):
            time.sleep(0.05)
        if os.path.exists(f"/proc/{p['pid']}"):
            try:
                os.kill(p["pid"], signal.SIGKILL)
            except OSError:
                pass
    return len(procs)


def crop_options(path, zoom, px, py, screen_w, screen_h):
    """mpv options placing a Fill-mode video like the preview's crop: video-zoom is a
    power of two; video-pan-* moves the picture in fractions of its scaled size."""
    import math

    zoom = max(1.0, min(5.0, float(zoom or 1)))
    px = max(0.0, min(1.0, float(0.5 if px is None else px)))
    py = max(0.0, min(1.0, float(0.5 if py is None else py)))
    if zoom <= 1.0001 and abs(px - 0.5) < 1e-4 and abs(py - 0.5) < 1e-4:
        return []
    vw, vh = video_size(path) if live_kind(path) == "video" else image_size(path)
    if vw <= 0 or vh <= 0 or screen_w <= 0 or screen_h <= 0:
        return []
    cover = max(screen_w / vw, screen_h / vh)
    sw, sh = vw * cover * zoom, vh * cover * zoom  # scaled picture, in screen pixels
    pan_x = (0.5 - px) * (1 - screen_w / sw)
    pan_y = (0.5 - py) * (1 - screen_h / sh)
    return [f"video-zoom={math.log2(zoom):.5f}", f"video-pan-x={pan_x:.5f}", f"video-pan-y={pan_y:.5f}"]


# ── Performance mode (video wallpapers) ──────────────────────────────────────
# normal (default): the original file, mpv's defaults. smooth: lighter rendering
# (bilinear scaling, no extra passes), safe hardware decoding, late frames dropped
# instead of stalling. lowend: smooth, and videos much larger than the screen or in a
# codec without common hardware decoding play from a copy made once in the background
# (scaled to the screen, H.264, same frame rate; VA-API when available) and cached; the
# original plays until the copy is ready.
# Separately, --fps30 ("Limit to 30 fps") plays videos above 30 fps from a 30 fps copy.
PERF_MODES = ("normal", "smooth", "lowend")
SMOOTH_OPTIONS = ["hwdec=auto-safe", "profile=fast", "framedrop=vo"]
HW_CODECS = {"h264", "hevc", "vp9", "av1"}
OPTIMIZE_DOWNSCALE = 0.8  # make a copy when the screen needs at most this fraction of the size
FPS_LIMIT = 30
# 1.31.0's copies (always 30 fps, no frame-rate tag in the name): never reused.
OLD_COPY_RE = re.compile(r"^[0-9a-f]{16}-\d+x\d+\.mp4(\.log|\.failed)?$")


def optimized_dir():
    return os.path.join(CACHE_DIR, "optimized")  # CACHE_DIR may come from the config


def resolve_perf_mode(mode):
    return mode if mode in PERF_MODES else "normal"  # also 1.31.0's "auto"


def video_probe(path):
    """{codec, fps} of the first video stream ({} when ffprobe fails)."""
    try:
        res = subprocess.run(
            ["ffprobe", "-v", "error", "-select_streams", "v:0", "-show_entries",
             "stream=codec_name,avg_frame_rate,r_frame_rate", "-of", "json", path],
            capture_output=True, text=True, timeout=20, stdin=subprocess.DEVNULL,
        )
        stream = (json.loads(res.stdout or "{}").get("streams") or [{}])[0]
    except (OSError, subprocess.SubprocessError, ValueError):
        return {}

    def rate(text):
        try:
            num, _, den = str(text or "0/1").partition("/")
            return float(num) / float(den or 1)
        except (ValueError, ZeroDivisionError):
            return 0.0

    fps = rate(stream.get("avg_frame_rate")) or rate(stream.get("r_frame_rate"))
    return {"codec": stream.get("codec_name") or "", "fps": fps}


def optimized_target(path, screen_w, screen_h, zoom=1.0, shrink=True, fps30=False):
    """(dest, width, height, fps30) of the copy this video needs, or None when the
    original is fine. shrink (low-end): smaller than the screen needs / heavy codec;
    fps30: above 30 fps."""
    import hashlib

    if live_kind(path) != "video" or (shrink and (screen_w <= 0 or screen_h <= 0)):
        return None
    vw, vh = video_size(path)
    if vw <= 0 or vh <= 0:
        return None
    probe = video_probe(path)
    # Enough pixels to cover the screen (and the crop's zoom), never more than the original.
    scale = 1.0
    if shrink:
        scale = min(1.0, max(screen_w / vw, screen_h / vh) * max(1.0, min(5.0, float(zoom or 1))))
    too_big = shrink and scale <= OPTIMIZE_DOWNSCALE
    heavy_codec = shrink and probe.get("codec", "h264") not in HW_CODECS
    fps30 = fps30 and probe.get("fps", 0) > FPS_LIMIT + 1
    if not (too_big or heavy_codec or fps30):
        return None
    if not too_big:
        scale = 1.0
    w = max(2, int(vw * scale) // 2 * 2)
    h = max(2, int(vh * scale) // 2 * 2)
    st = os.stat(path)
    key = hashlib.sha1(f"{path}|{st.st_size}|{int(st.st_mtime)}".encode()).hexdigest()[:16]
    rate = "30fps" if fps30 else "srcfps"
    return os.path.join(optimized_dir(), f"{key}-{w}x{h}-{rate}.mp4"), w, h, fps30


def pid_alive(pid):
    try:
        os.kill(int(pid), 0)
        return True
    except (OSError, ValueError):
        return False


def optimized_copy(path, screen_w, screen_h, zoom, config, shrink=True, fps30=False):
    """The file to play: the copy when it is ready, else the original (starting the
    copy in the background, once)."""
    target = optimized_target(path, screen_w, screen_h, zoom, shrink, fps30)
    if target is None:
        return path
    dest, w, h, fps30 = target
    if os.path.isfile(dest):
        try:
            os.utime(dest)  # in use: kept by the cleanup below
        except OSError:
            pass
        return dest
    if os.path.exists(dest + ".failed"):
        return path
    lock = dest + ".lock"
    try:
        with open(lock, encoding="utf-8") as fh:
            if pid_alive(fh.read().strip()):
                return path  # being made
    except OSError:
        pass
    os.makedirs(optimized_dir(), exist_ok=True)
    cmd = [sys.executable, os.path.abspath(__file__), "--config", config, "optimize", "--src", path, "--dest", dest,
           "--width", str(w), "--height", str(h)] + (["--fps30"] if fps30 else [])
    import shutil

    if shutil.which("ionice"):
        cmd = ["ionice", "-c", "3"] + cmd
    if shutil.which("nice"):
        cmd = ["nice", "-n", "15"] + cmd
    proc = subprocess.Popen(cmd, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                            start_new_session=True, close_fds=True)
    with open(lock, "w", encoding="utf-8") as fh:
        fh.write(str(proc.pid))
    return path


def prune_optimized(max_age_days=30):
    """Optimized copies not played for a month (their originals may be gone)."""
    import time

    try:
        names = os.listdir(optimized_dir())
    except OSError:
        return
    now = time.time()
    for name in names:
        p = os.path.join(optimized_dir(), name)
        try:
            if OLD_COPY_RE.match(name) or now - os.path.getmtime(p) > max_age_days * 86400:
                os.remove(p)
        except OSError:
            pass


def cmd_optimize(args):
    """Makes the low-end copy of a video (run detached by live-start): scaled to
    --width x --height (and at most 30 fps with --fps30), H.264 (VA-API when it works,
    else x264)."""
    dest = args.dest
    lock = dest + ".lock"
    tmp = f"{dest}.{os.getpid()}.part.mp4"
    log_path = dest + ".log"
    w, h = args.width, args.height
    fps = f"fps=fps='min({FPS_LIMIT},source_fps)'," if args.fps30 else ""
    common = ["-map", "0:v:0", "-map", "0:a:0?", "-c:a", "aac", "-b:a", "128k", "-movflags", "+faststart", "-y"]
    attempts = []
    if os.path.exists("/dev/dri/renderD128"):
        attempts.append(["ffmpeg", "-hide_banner", "-v", "error", "-hwaccel", "vaapi", "-hwaccel_device", "/dev/dri/renderD128",
                         "-hwaccel_output_format", "vaapi", "-i", args.src,
                         "-vf", f"{fps}scale_vaapi=w={w}:h={h}:format=nv12", "-c:v", "h264_vaapi", "-qp", "23"] + common + [tmp])
    attempts.append(["ffmpeg", "-hide_banner", "-v", "error", "-i", args.src,
                     "-vf", f"{fps}scale={w}:{h}:flags=bicubic,format=yuv420p", "-c:v", "libx264", "-preset", "veryfast",
                     "-crf", "22", "-threads", "2"] + common + [tmp])
    ok = False
    try:
        with open(log_path, "w", encoding="utf-8") as log:
            for cmd in attempts:
                res = subprocess.run(cmd, stdin=subprocess.DEVNULL, stdout=log, stderr=log)
                if res.returncode == 0 and os.path.getsize(tmp) > 0:
                    os.replace(tmp, dest)
                    ok = True
                    break
                log.write(f"-- failed ({res.returncode}): {' '.join(cmd[:12])} …\n")
    except OSError:
        pass
    finally:
        for p in (tmp, lock):
            try:
                os.remove(p)
            except OSError:
                pass
    if not ok:
        with open(dest + ".failed", "w", encoding="utf-8") as fh:
            fh.write("see .log")
        raise ImmichError("Could not make the optimized copy")
    try:
        os.remove(log_path)
    except OSError:
        pass
    prune_optimized()
    return {"path": dest}


def cmd_live_start(args):
    """Play a video / GIF as the wallpaper of one output (replaces what this plugin
    was playing there). Returns at once; mpvpaper keeps running on its own."""
    import shutil
    import time

    if not shutil.which("mpvpaper"):
        raise ImmichError("mpvpaper is not installed (needed for video and GIF wallpapers)")
    path = os.path.abspath(os.path.expanduser(args.path))
    if not os.path.isfile(path):
        raise ImmichError(f"File not found: {path}")
    volume = args.volume if args.volume >= 0 else (100 if args.audio else 0)
    volume = max(0, min(100, volume))
    perf = resolve_perf_mode(args.performance)
    if perf == "lowend" or args.fps30:
        prune_optimized()  # also drops 1.31.0's copies
        path = optimized_copy(path, args.screen_w, args.screen_h, args.zoom if args.fill == "crop" else 1.0, args.config,
                              shrink=perf == "lowend", fps30=args.fps30)
    opts = ["loop", f"title={LIVE_TAG}"]
    opts += SMOOTH_OPTIONS if perf in ("smooth", "lowend") else ["hwdec=auto"]
    opts += FILL_OPTIONS.get(args.fill, FILL_OPTIONS["crop"])
    if args.fill == "crop":
        opts += crop_options(path, args.zoom, args.px, args.py, args.screen_w, args.screen_h)
    opts.append(f"volume={volume}" if volume > 0 else "no-audio")
    cmd = ["mpvpaper"]
    if args.pause_hidden:
        cmd.append("-p")
    cmd += ["-o", " ".join(opts), args.monitor, path]

    # Same file with the same options already playing there: leave it alone.
    current = [p for p in live_processes() if p["output"] == args.monitor]
    if len(current) == 1 and current[0]["argv"] == cmd[1:]:
        return {"pid": current[0]["pid"], "already": True}
    stop_processes(current)

    log_dir = os.path.join(CACHE_DIR, "live")
    os.makedirs(log_dir, exist_ok=True)
    log_path = os.path.join(log_dir, f"{args.monitor}.log")
    with open(log_path, "w", encoding="utf-8") as log:
        # Own session, no inherited pipes: the helper (and Noctalia waiting on its
        # output) must not be tied to the player's lifetime.
        proc = subprocess.Popen(cmd, stdin=subprocess.DEVNULL, stdout=log, stderr=subprocess.STDOUT,
                                start_new_session=True, close_fds=True)
    time.sleep(0.8)
    if proc.poll() is not None:
        try:
            with open(log_path, encoding="utf-8", errors="replace") as fh:
                tail = fh.read().strip().splitlines()[-3:]
        except OSError:
            tail = []
        import re

        tail = [re.sub(r"^\[-\]\s*", "", re.sub(r"\x1b\[[0-9;]*m", "", t)).strip() for t in tail]
        raise ImmichError("mpvpaper stopped: " + (" / ".join(t for t in tail if t) or f"exit code {proc.returncode}"))
    return {"pid": proc.pid}


def cmd_live_stop(args):
    procs = live_processes()
    if not args.all:
        procs = [p for p in procs if p["output"] == args.monitor]
    return {"stopped": stop_processes(procs)}


def cmd_live_status(_args):
    return {"outputs": {p["output"]: {"pid": p["pid"], "path": p["path"]} for p in live_processes()},
            "mpvpaper": __import__("shutil").which("mpvpaper") is not None}


def cmd_live_poster(args):
    """A still frame of a video / GIF at full size, for Noctalia's own wallpaper on
    that output (theme colours, and what shows if the player is not running)."""
    poster = poster_for(args.src)
    return {"path": poster, "thumb": poster_thumb(poster)}


def poster_thumb(poster):
    """A small copy of a poster for the panel ("Now showing"): showing the full-size
    poster there filled Noctalia's texture cache and pushed the grid thumbnails out."""
    thumb = poster[: -len(".jpg")] + ".thumb.jpg"
    if os.path.exists(thumb):
        return thumb
    try:
        from PIL import Image

        with Image.open(poster) as img:
            img.thumbnail((LOCAL_THUMB_W, LOCAL_THUMB_W))
            tmp = f"{thumb}.{os.getpid()}.part"
            img.convert("RGB").save(tmp, "JPEG", quality=85)
        os.replace(tmp, thumb)
        return thumb
    except (ImportError, OSError, ValueError):
        return ""


def poster_for(src):
    import hashlib

    src = os.path.abspath(os.path.expanduser(src))
    try:
        st = os.stat(src)
    except OSError:
        raise ImmichError(f"File not found: {src}") from None
    key = hashlib.sha1(f"{src}|{int(st.st_mtime)}|{st.st_size}".encode()).hexdigest()[:20]
    dest = os.path.join(CACHE_DIR, "live", "posters", f"{key}.jpg")
    if os.path.exists(dest):
        return dest
    if live_kind(src) == "gif":
        try:
            from PIL import Image

            os.makedirs(os.path.dirname(dest), exist_ok=True)
            with Image.open(src) as img:
                img.seek(0)
                tmp = f"{dest}.{os.getpid()}.part"
                img.convert("RGB").save(tmp, "JPEG", quality=92)
            os.replace(tmp, dest)
            return dest
        except (ImportError, OSError, ValueError):
            pass  # ffmpeg below reads GIFs too
    if not video_frame(src, dest):
        raise ImmichError("Could not read a frame from the video (is ffmpeg installed?)")
    return dest


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--config", required=True)
    # Long jobs run detached (Noctalia limits how long runAsync may wait); they
    # write their JSON answer to this file instead of stdout.
    parser.add_argument("--output")
    sub = parser.add_subparsers(dest="cmd", required=True)
    sub.add_parser("ping")
    sub.add_parser("albums")

    s = sub.add_parser("search")
    s.add_argument("--mode", default="smart")
    s.add_argument("--query", default="")
    s.add_argument("--album", default="")
    s.add_argument("--page", type=int, default=1)
    s.add_argument("--size", type=int, default=40)
    s.add_argument("--landscape", action="store_true")
    s.add_argument("--min-width", type=int, default=0)
    s.add_argument("--favorites", action="store_true", help="only favorited photos")
    s.add_argument("--color", default="", help="one of: " + ", ".join(COLOR_NAMES))
    s.add_argument("--aspect", type=float, default=0, help="target width/height ratio")
    s.add_argument("--aspect-tol", type=float, default=0.04, help="relative tolerance")
    s.add_argument("--min-res-w", type=int, default=0)
    s.add_argument("--min-res-h", type=int, default=0)
    s.add_argument("--res-mode", choices=("min", "exact", "max"), default="min",
                   help="--min-res-w x --min-res-h as the minimum (default), the exact size, or the maximum")
    s.add_argument("--exclude-albums", default="", help="comma-separated album ids to hide")
    s.add_argument("--media", choices=["all", "images", "photos", "videos"], default="images")

    d = sub.add_parser("download")
    d.add_argument("--id", required=True)
    d.add_argument("--dest-dir", required=True)
    d.add_argument("--quality", choices=["original", "fullsize", "preview"], default="original")
    d.add_argument("--reuse-dir", action="append", help="also reuse an existing file from this folder")
    d.add_argument("--progress", help="file to keep {done, total} bytes in while downloading")
    d.add_argument("--keep", type=int, default=0, help="prune dest-dir to this many files (0 = never)")
    d.add_argument("--split", action="store_true", help="dest-dir is the download folder: save into Photos/ or Videos/")

    sub.add_parser("modes")
    sp = sub.add_parser("spinner")
    sp.add_argument("--color", required=True)
    sp.add_argument("--size", type=int, default=80)
    mg = sub.add_parser("migrate")
    mg.add_argument("--src", required=True)
    mg.add_argument("--dst", default="")
    mg.add_argument("--layout", action="store_true", help="sort --src into Photos/ and Videos/")
    mg.add_argument("--edited", action="store_true", help="move --src/.crops to --src/.edited")
    er = sub.add_parser("edit-record")
    er.add_argument("--dir", required=True, help="the .edited folder")
    er.add_argument("--stem", required=True)
    er.add_argument("--monitor", required=True)
    er.add_argument("--src", default="", help="upscaled copy now on that monitor; empty = the original")
    sub.add_parser("upscayl-info")
    up = sub.add_parser("upscale")
    up.add_argument("--src", required=True)
    up.add_argument("--dir", required=True)
    up.add_argument("--stem", required=True)
    up.add_argument("--model", default="upscayl-standard-4x")
    up.add_argument("--scale", default="2")
    vs = sub.add_parser("video-stream")
    vs.add_argument("--socket", required=True)
    vs.add_argument("--params", required=True)
    st = sub.add_parser("stream")
    st.add_argument("--socket", required=True)
    st.add_argument("--params", required=True)
    mi = sub.add_parser("mine")
    mi.add_argument("--dir", required=True)
    mi.add_argument("--exclude", action="append", help="folder to leave out (e.g. the Immich downloads)")
    im = sub.add_parser("import")
    im.add_argument("--dir", required=True)
    im.add_argument("files", nargs="*", help="files to copy; none = open a file chooser")
    tr_ = sub.add_parser("trash")
    tr_.add_argument("--dir", required=True)
    tr_.add_argument("--path", required=True)
    ii = sub.add_parser("infos")
    ii.add_argument("--ids", required=True)
    lo = sub.add_parser("local")
    lo.add_argument("--dir", required=True)
    de = sub.add_parser("delete")
    de.add_argument("--dir", required=True)
    de.add_argument("--id", required=True)
    c = sub.add_parser("crop")
    c.add_argument("--src", required=True)
    c.add_argument("--out", required=True)
    c.add_argument("--ratio", type=float, required=True, help="monitor width / height")
    c.add_argument("--zoom", type=float, default=1.0)
    c.add_argument("--px", type=float, default=0.5)
    c.add_argument("--py", type=float, default=0.5)
    c.add_argument("--width", type=int, required=True)
    c.add_argument("--height", type=int, required=True)
    c.add_argument("--fill", default="#000000")
    c.add_argument("--quality", type=int, default=92)
    c.add_argument("--work", action="store_true", help="use a downscaled editing copy")
    c.add_argument("--replace-prefix", default="", help="delete other files with this prefix")
    i = sub.add_parser("info")
    i.add_argument("--id", required=True)

    ls_ = sub.add_parser("live-start")
    ls_.add_argument("--monitor", required=True, help="output connector, e.g. DP-1")
    ls_.add_argument("--path", required=True)
    ls_.add_argument("--fill", default="crop")
    ls_.add_argument("--audio", action="store_true")
    ls_.add_argument("--volume", type=int, default=-1, help="0-100 (0 = no audio); -1 = --audio decides")
    ls_.add_argument("--zoom", type=float, default=1.0, help="Fill mode crop: 1-5")
    ls_.add_argument("--px", type=float, default=0.5)
    ls_.add_argument("--py", type=float, default=0.5)
    ls_.add_argument("--screen-w", type=int, default=0, help="output size in pixels (for the crop)")
    ls_.add_argument("--screen-h", type=int, default=0)
    ls_.add_argument("--pause-hidden", action="store_true")
    ls_.add_argument("--performance", default="normal", help="normal / smooth / lowend")
    ls_.add_argument("--fps30", action="store_true", help="play videos above 30 fps from a 30 fps copy")
    op = sub.add_parser("optimize", help="(internal) low-end copy of a video")
    op.add_argument("--src", required=True)
    op.add_argument("--dest", required=True)
    op.add_argument("--width", type=int, required=True)
    op.add_argument("--height", type=int, required=True)
    op.add_argument("--fps30", action="store_true")
    lx = sub.add_parser("live-stop")
    lx.add_argument("--monitor", default="")
    lx.add_argument("--all", action="store_true")
    sub.add_parser("live-status")
    lp = sub.add_parser("live-poster")
    lp.add_argument("--src", required=True)

    f = sub.add_parser("favorite")
    f.add_argument("--id", required=True)
    f.add_argument("--value", choices=["true", "false"], required=True)

    args = parser.parse_args()
    handlers = {
        "ping": cmd_ping,
        "albums": cmd_albums,
        "search": cmd_search,
        "download": cmd_download,
        "favorite": cmd_favorite,
        "info": cmd_info,
        "modes": cmd_modes,
        "crop": cmd_crop,
        "local": cmd_local,
        "infos": cmd_infos,
        "mine": cmd_mine,
        "import": cmd_import,
        "trash": cmd_trash,
        "stream": cmd_stream,
        "video-stream": cmd_video_stream,
        "upscayl-info": cmd_upscayl_info,
        "migrate": cmd_migrate,
        "spinner": cmd_spinner,
        "upscale": cmd_upscale,
        "delete": cmd_delete,
        "live-start": cmd_live_start,
        "optimize": cmd_optimize,
        "edit-record": cmd_edit_record,
        "live-stop": cmd_live_stop,
        "live-status": cmd_live_status,
        "live-poster": cmd_live_poster,
    }
    def emit(obj):
        text = json.dumps(obj)
        if not args.output:
            print(text)
            return
        # Answers nobody collected (the plugin reloaded meanwhile) don't pile up.
        import glob
        import time

        for stale in glob.glob(os.path.join(os.path.dirname(args.output), "job-*.json")):
            try:
                if time.time() - os.path.getmtime(stale) > 600:
                    os.remove(stale)
            except OSError:
                pass
        tmp = f"{args.output}.{os.getpid()}.part"
        with open(tmp, "w", encoding="utf-8") as fh:
            fh.write(text)
        os.replace(tmp, args.output)

    try:
        load_config(args.config)
        result = handlers[args.cmd](args)
    except OfflineError as e:
        emit({"error": str(e), "offline": True})
        return 1
    except CancelledError as e:
        emit({"error": str(e), "cancelled": True})
        return 1
    except ImmichError as e:
        emit({"error": str(e)})
        return 1
    except Exception as e:  # unexpected; still report as JSON for the UI
        emit({"error": f"{type(e).__name__}: {e}"})
        return 1
    emit(result)
    return 0


if __name__ == "__main__":
    sys.exit(main())
