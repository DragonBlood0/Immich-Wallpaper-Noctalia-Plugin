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
import ssl
import subprocess
import sys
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


class ImmichError(Exception):
    pass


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


def request(method, path, body=None, params=None, raw=False):
    if not BASE_URL:
        raise ImmichError("Immich server URL is not configured")
    if not API_KEY:
        raise ImmichError("Immich API key is not configured")

    ensure_reachable()
    url = BASE_URL + "/api" + path
    if params:
        url += "?" + urllib.parse.urlencode(params)
    headers = {"x-api-key": API_KEY, "Accept": "application/json"}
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
            if not (w and h) or w < self.min_res_w or h < self.min_res_h:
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
    }
    item.update(color_fields(a))
    return item


def filter_assets(assets, filters):
    out = []
    for a in assets:
        if a.get("type") and a.get("type") != "IMAGE":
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

    def metadata(extra):
        def fetch(page):
            body = {"page": page, "size": size, "type": "IMAGE", "withExif": True, "order": "desc"}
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
            body = {"query": query, "page": page, "size": size, "type": "IMAGE", "withExif": True}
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
                    if a.get("type", "IMAGE") == "IMAGE" and (a.get("isFavorite") or not args.favorites)
                ]
                all_assets.reverse()  # newest additions first
                start = (page - 1) * size
                nxt = page + 1 if start + size < len(all_assets) else None
                return all_assets[start : start + size], nxt

        return fetch

    if mode == "random":

        def fetch(_page):
            body = {"size": size, "type": "IMAGE", "withExif": True}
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
        items.extend(filter_assets(assets, filters))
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


def save_stream(resp, dest):
    tmp = dest + ".part"
    with resp, open(tmp, "wb") as fh:
        while chunk := resp.read(1 << 16):
            fh.write(chunk)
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


def cmd_download(args):
    asset_id = args.id
    dest_dir = os.path.expanduser(args.dest_dir)
    os.makedirs(dest_dir, exist_ok=True)

    # Reuse a previous download of this asset if one exists (in the destination or
    # any --reuse-dir, e.g. the wallpaper folder when fetching a full-size preview).
    prefix = f"immich_{asset_id}"
    for folder in [dest_dir] + [os.path.expanduser(d) for d in (args.reuse_dir or [])]:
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

    attempts = []
    if args.quality == "original" and mime in WALLPAPER_MIME:
        attempts.append(("original", f"/assets/{asset_id}/original", None))
    if args.quality in ("original", "fullsize"):
        attempts.append(("fullsize", f"/assets/{asset_id}/thumbnail", {"size": "fullsize"}))
    attempts.append(("preview", f"/assets/{asset_id}/thumbnail", {"size": "preview"}))

    last_error = None
    for kind, path, params in attempts:
        try:
            resp = request("GET", path, params=params, raw=True)
        except ImmichError as e:
            last_error = e
            continue
        ctype = (resp.headers.get("Content-Type") or "").split(";")[0].strip().lower()
        if ctype not in EXT_BY_MIME:
            resp.close()
            last_error = ImmichError(f"Unsupported image type {ctype or 'unknown'}")
            continue
        dest = os.path.join(dest_dir, prefix + EXT_BY_MIME[ctype])
        save_stream(resp, dest)
        if args.keep > 0:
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
        for name in os.listdir(folder):
            path = os.path.join(folder, name)
            if name.startswith(prefix) and path != dest and not name.endswith(".part"):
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


def parse_local_name(name):
    """immich_<id>.<ext> or immich_<id>_crop-<monitor>-<zoom>-<px>-<py>.jpg"""
    import re

    global LOCAL_RE
    if LOCAL_RE is None:
        LOCAL_RE = re.compile(r"^immich_([0-9a-fA-F-]{36})(?:_crop-(.+)-\d+-\d+-\d+)?\.(\w+)$")
    m = LOCAL_RE.match(name)
    if not m:
        return None
    return m.group(1), m.group(2) or ""


def local_thumb(path, st):
    """Small JPEG for the grid (Pillow); falls back to the Immich thumbnail."""
    folder = os.path.join(CACHE_DIR, "local-thumbs")
    thumb = os.path.join(folder, f"{os.path.basename(path)}.{int(st.st_mtime)}.jpg")
    if os.path.exists(thumb):
        return thumb, None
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


def image_size(path):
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
    try:
        names = os.listdir(folder)
    except FileNotFoundError:
        return {"items": [], "dir": folder, "bytes": 0}
    except OSError as e:
        raise ImmichError(f"Cannot read {folder}: {e.strerror}") from None
    groups = {}
    for name in names:
        parsed = parse_local_name(name)
        if parsed is None:
            continue
        path = os.path.join(folder, name)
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
            "crops": [{"path": p, "monitor": m} for p, m, _ in g["crops"]],
            "width": w,
            "height": h,
            "bytes": g["bytes"],
            "mtime": int(g["mtime"]),
            "thumb": thumb,
            **cached_color(thumb),
        }

    ordered = sorted(groups.items(), key=lambda kv: kv[1]["mtime"], reverse=True)
    with ThreadPoolExecutor(max_workers=6) as pool:
        items = list(pool.map(build, ordered))
    save_size_cache()
    return {"items": items, "dir": folder, "bytes": sum(i["bytes"] for i in items)}


def cmd_delete(args):
    """Delete a downloaded photo: its original and every crop of it (only immich_*
    files directly in --dir)."""
    folder = os.path.realpath(os.path.expanduser(args.dir))
    deleted = []
    for name in os.listdir(folder):
        parsed = parse_local_name(name)
        if parsed is None or parsed[0] != args.id:
            continue
        path = os.path.join(folder, name)
        try:
            os.remove(path)
            deleted.append(path)
        except FileNotFoundError:
            pass
        except OSError as e:
            raise ImmichError(f"Cannot delete {name}: {e.strerror}") from None
    for path in upscaled_copies(folder, f"immich_{args.id}"):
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


def cmd_migrate(args):
    """Move the plugin's downloads (immich_* originals and crops, and .upscaled/
    copies) from an old download folder to a new one. Never overwrites; leaves
    anything that isn't ours. Returns {moved: {old: new}, skipped: [...]}."""
    import shutil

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
MY_EXTS = {".jpg", ".jpeg", ".png", ".webp", ".bmp"}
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
            "thumb": thumb or path,
            **cached_color(thumb),
        }

    with ThreadPoolExecutor(max_workers=6) as pool:
        items = list(pool.map(build, entries))
    save_size_cache()
    return {"items": items, "dir": folder, "bytes": sum(i["bytes"] for i in items)}


def pick_images():
    """Native file chooser (zenity / kdialog / yad). Returns a list of paths, [] if
    cancelled, or None when no chooser is installed."""
    import shutil

    home = os.path.expanduser("~")
    pattern = "*.jpg *.jpeg *.png *.webp *.bmp *.JPG *.JPEG *.PNG *.WEBP *.BMP"
    choosers = []
    if shutil.which("zenity"):
        choosers.append(["zenity", "--file-selection", "--multiple", "--separator=\n",
                         "--title=Add wallpapers", f"--file-filter=Images | {pattern}", f"--filename={home}/"])
    if shutil.which("kdialog"):
        choosers.append(["kdialog", "--title", "Add wallpapers", "--getopenfilename", home,
                         "image/jpeg image/png image/webp image/bmp", "--multiple", "--separate-output"])
    if shutil.which("yad"):
        choosers.append(["yad", "--file", "--multiple", "--separator=\n", "--title=Add wallpapers",
                         f"--file-filter=Images | {pattern}", f"--filename={home}/"])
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


def cmd_favorite(args):
    value = args.value == "true"
    # PUT /assets/{id} needs the asset.update permission on the API key.
    res = request("PUT", f"/assets/{args.id}", {"isFavorite": value}) or {}
    return {"id": args.id, "favorite": bool(res.get("isFavorite", value))}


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
    s.add_argument("--exclude-albums", default="", help="comma-separated album ids to hide")

    d = sub.add_parser("download")
    d.add_argument("--id", required=True)
    d.add_argument("--dest-dir", required=True)
    d.add_argument("--quality", choices=["original", "fullsize", "preview"], default="original")
    d.add_argument("--reuse-dir", action="append", help="also reuse an existing file from this folder")
    d.add_argument("--keep", type=int, default=0, help="prune dest-dir to this many files (0 = never)")

    sub.add_parser("modes")
    sp = sub.add_parser("spinner")
    sp.add_argument("--color", required=True)
    sp.add_argument("--size", type=int, default=80)
    mg = sub.add_parser("migrate")
    mg.add_argument("--src", required=True)
    mg.add_argument("--dst", required=True)
    sub.add_parser("upscayl-info")
    up = sub.add_parser("upscale")
    up.add_argument("--src", required=True)
    up.add_argument("--dir", required=True)
    up.add_argument("--stem", required=True)
    up.add_argument("--model", default="upscayl-standard-4x")
    up.add_argument("--scale", default="2")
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
        "upscayl-info": cmd_upscayl_info,
        "migrate": cmd_migrate,
        "spinner": cmd_spinner,
        "upscale": cmd_upscale,
        "delete": cmd_delete,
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
