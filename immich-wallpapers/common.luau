--!nonstrict
-- Shared helpers for the Immich Wallpapers entries (panel, bar widget, service).
--
-- All Immich traffic goes through scripts/immich.py. The connection settings are
-- written to a JSON file in the plugin's private data directory and passed to the
-- helper with --config, so the API key never shows up in a process argv.

local M = {}

M.ALL_OUTPUTS = "__all__"
M.HELPER_TIMEOUT_MS = 60000

local function tr(key, subst)
  return noctalia.tr(key, subst)
end
M.tr = tr

local function configString(key)
  local value = noctalia.getConfig(key)
  if type(value) == "string" then
    return noctalia.string.trim(value)
  end
  return ""
end

function M.configured()
  return configString("server_url") ~= "" and configString("api_key") ~= ""
end

function M.cacheDir()
  local base = noctalia.getenv("XDG_CACHE_HOME")
  if base == nil or base == "" then
    base = (noctalia.getenv("HOME") or "") .. "/.cache"
  end
  return base .. "/noctalia/immich-wallpapers"
end

M.DEFAULT_DOWNLOAD_DIR = "~/Pictures/Immich-Wallpapers"

function M.downloadDir()
  local dir = configString("download_dir")
  if dir ~= "" then
    return noctalia.expandPath(dir)
  end
  return noctalia.expandPath(M.DEFAULT_DOWNLOAD_DIR)
end

-- Where downloads went by default before 1.21 (an "Immich" folder inside the
-- Noctalia wallpaper folder); the service moves them to the new default once.
-- The download folder is split: Photos/ and Videos/ (videos and animated GIFs), each
-- with hidden .crops/ and .upscaled/ folders.
function M.photosDir()
  return M.downloadDir() .. "/Photos"
end

function M.videosDir()
  return M.downloadDir() .. "/Videos"
end

function M.legacyDownloadDir()
  local wallpaperDir = noctalia.wallpaperDirectory()
  if type(wallpaperDir) == "string" and wallpaperDir ~= "" then
    return noctalia.expandPath(wallpaperDir) .. "/Immich"
  end
  return noctalia.expandPath("~/Pictures/Wallpapers/Immich")
end

-- "My wallpapers": the user's own images. Defaults to Noctalia's wallpaper folder
-- (the Immich download folder inside it is left out of the tab).
function M.myDir()
  local dir = configString("my_wallpapers_dir")
  if dir ~= "" then
    return noctalia.expandPath(dir)
  end
  local wallpaperDir = noctalia.wallpaperDirectory()
  if type(wallpaperDir) == "string" and wallpaperDir ~= "" then
    return noctalia.expandPath(wallpaperDir)
  end
  return noctalia.expandPath("~/Pictures/Wallpapers")
end

local function writeConnectionFile()
  local dataDir, err = noctalia.pluginDataDir()
  if dataDir == nil then
    return nil, err or "no plugin data directory"
  end
  local body = noctalia.json.encode({
    url = configString("server_url"),
    apiKey = configString("api_key"),
    insecure = noctalia.getConfig("insecure_tls") == true,
    cacheDir = M.cacheDir(),
  })
  local path = dataDir .. "/connection.json"
  local ok, werr = noctalia.writeFile(path, body)
  if not ok then
    return nil, werr
  end
  return path
end

-- Runs the helper with `args` and calls onDone(data). data is the decoded JSON
-- object; on any failure it carries an `error` string.
function M.runHelper(args, onDone, timeoutMs)
  local configPath, err = writeConnectionFile()
  if configPath == nil then
    onDone({ error = tostring(err) })
    return
  end
  local argv = { "python3", noctalia.pluginDir() .. "/scripts/immich.py", "--config", configPath }
  for _, a in ipairs(args) do
    table.insert(argv, tostring(a))
  end
  local started = noctalia.runAsync(argv, function(res)
    if res.timedOut then
      onDone({ error = tr("errors.timeout") })
      return
    end
    local data = noctalia.json.decode(res.stdout or "")
    if type(data) ~= "table" then
      local detail = noctalia.string.trim(res.stderr or "")
      if detail == "" then
        detail = tr("errors.helper_output")
      end
      onDone({ error = string.sub(detail, 1, 300) })
      return
    end
    if res.exitCode ~= 0 and data.error == nil then
      data.error = tr("errors.helper_exit", { code = res.exitCode })
    end
    onDone(data)
  end, timeoutMs or M.HELPER_TIMEOUT_MS)
  if not started then
    onDone({ error = tr("errors.helper_start") })
  end
end

-- Like runHelper, for jobs that can run longer than Noctalia lets runAsync wait
-- (downloads, upscaling, the file chooser, the live crop stream): the helper runs
-- detached and writes its answer to a file, which is checked every `pollMs`;
-- onPoll() runs on each check (e.g. to read a progress file).
local jobSeq = 0
function M.runHelperDetached(args, onDone, pollMs, onPoll)
  local configPath, err = writeConnectionFile()
  local dataDir = noctalia.pluginDataDir()
  if configPath == nil or dataDir == nil then
    onDone({ error = tostring(err or "no data folder") })
    return
  end
  jobSeq += 1
  local resultPath = `{dataDir}/job-{args[1]}-{noctalia.nowMs()}-{jobSeq}.json`
  local argv = {
    "setsid", "-f", "sh", "-c", 'exec "$@" </dev/null >/dev/null 2>&1', "sh",
    "python3", noctalia.pluginDir() .. "/scripts/immich.py", "--config", configPath, "--output", resultPath,
  }
  for _, a in ipairs(args) do
    table.insert(argv, tostring(a))
  end
  local interval = string.format("%.2f", (pollMs or 500) / 1000)
  local function poll()
    if onPoll ~= nil then
      onPoll()
    end
    if noctalia.fileExists(resultPath) then
      local data = noctalia.json.decode(noctalia.readFile(resultPath) or "")
      noctalia.runAsync({ "rm", "-f", resultPath }, function(_res) end, 5000)
      onDone(if type(data) == "table" then data else { error = tr("errors.helper_output") })
      return
    end
    noctalia.runAsync({ "sleep", interval }, function(_res)
      poll()
    end, 10000)
  end
  local started = noctalia.runAsync(argv, function(res)
    if res.exitCode ~= 0 then
      onDone({ error = tr("errors.helper_start") })
      return
    end
    poll()
  end, 10000)
  if not started then
    onDone({ error = tr("errors.helper_start") })
  end
end

-- filters (optional): { color = "blue", aspect = 1.7778, aspectTol = 0.04,
--                       minResW = 1920, minResH = 1080, excludeAlbums = { ids } }
function M.searchArgs(mode, query, albumId, page, favoritesOnly, filters)
  local size = noctalia.getConfig("page_size")
  local minWidth = noctalia.getConfig("min_width")
  local args = {
    "search",
    "--mode", mode,
    "--query", query or "",
    "--album", if mode == "album" then (albumId or "") else "",
    "--page", tostring(page or 1),
    "--size", tostring(type(size) == "number" and size or 40),
    "--min-width", tostring(type(minWidth) == "number" and minWidth or 0),
  }
  if noctalia.getConfig("landscape_only") == true then -- off by default: portraits show too
    table.insert(args, "--landscape")
  end
  if favoritesOnly then
    table.insert(args, "--favorites")
  end
  if type(filters) == "table" then
    if type(filters.color) == "string" and filters.color ~= "" then
      table.insert(args, "--color")
      table.insert(args, filters.color)
    end
    if type(filters.aspect) == "number" and filters.aspect > 0 then
      table.insert(args, "--aspect")
      table.insert(args, string.format("%.4f", filters.aspect))
      table.insert(args, "--aspect-tol")
      table.insert(args, string.format("%.3f", filters.aspectTol or 0.04))
    end
    if type(filters.excludeAlbums) == "table" and #filters.excludeAlbums > 0 then
      table.insert(args, "--exclude-albums")
      table.insert(args, table.concat(filters.excludeAlbums, ","))
    end
    -- (no flag = the helper's default, images)
    if filters.media == "videos" or filters.media == "all" then
      table.insert(args, "--media")
      table.insert(args, filters.media)
    end
    if (filters.minResW or 0) > 0 or (filters.minResH or 0) > 0 then
      table.insert(args, "--min-res-w")
      table.insert(args, tostring(math.floor(filters.minResW or 0)))
      table.insert(args, "--min-res-h")
      table.insert(args, tostring(math.floor(filters.minResH or 0)))
      if filters.resMode == "exact" or filters.resMode == "max" then
        table.insert(args, "--res-mode")
        table.insert(args, filters.resMode)
      end
    end
  end
  return args
end

-- Pixel size of an output (post-rotation, scale applied).
-- Real pixel sizes reported by the compositor (helper "modes"), by connector.
-- Noctalia only gives plugins the logical size and an integer scale, which is wrong
-- with fractional scaling (2048×1536 at 1.6 would read as 1280×960 × 2).
M.modes = {}

-- Refreshes M.modes; onDone() runs when done (also when the lookup failed).
function M.loadModes(onDone)
  M.runHelper({ "modes" }, function(data)
    if type(data.modes) == "table" then
      M.modes = data.modes
    end
    if onDone then
      onDone()
    end
  end)
end

function M.outputPixelSize(output)
  local mode = M.modes[output.name]
  if type(mode) == "table" and (tonumber(mode.width) or 0) > 0 and (tonumber(mode.height) or 0) > 0 then
    return tonumber(mode.width), tonumber(mode.height)
  end
  local w = output.pixelWidth
  local h = output.pixelHeight
  if type(w) ~= "number" or w <= 0 or type(h) ~= "number" or h <= 0 then
    local scale = output.scaleFactor or output.scale or 1
    w = math.floor((output.width or 0) * scale + 0.5)
    h = math.floor((output.height or 0) * scale + 0.5)
  end
  return w, h
end

-- The output a "match my monitor" filter refers to: the chosen one, or the
-- largest when applying to all monitors.
function M.referenceOutput(target)
  local best, bestArea = nil, -1
  for _, output in ipairs(M.outputs()) do
    if output.name == target then
      return output
    end
    local w, h = M.outputPixelSize(output)
    if w * h > bestArea then
      best, bestArea = output, w * h
    end
  end
  return best
end

-- ── Connection test ─────────────────────────────────────────────────────────

-- Full-resolution copy for the preview overlay: reuses the wallpaper folder when the
-- photo was applied before, otherwise caches it (the 30 most recently viewed are kept).
function M.previewDir()
  return M.cacheDir() .. "/full"
end

function M.fetchFull(assetId, onDone)
  local quality = noctalia.getConfig("quality")
  if type(quality) ~= "string" or quality == "" then
    quality = "original"
  end
  M.runDownload(assetId, {
    "download", "--id", assetId, "--dest-dir", M.previewDir(), "--quality", quality,
    "--reuse-dir", M.downloadDir(), "--keep", "30",
  }, onDone)
end

-- ── Downloads ────────────────────────────────────────────────────────────────
-- Downloads run detached, so a large original or video is not cut off by a timeout;
-- a stalled connection still fails (the helper's socket timeout). While one runs,
-- shared state "downloadProgress" holds { [assetId] = { done, total, at } } (bytes;
-- at = nowMs of the last update), which the panel and the preview show.
local DOWNLOAD_POLL_MS = 300 -- fast enough to show a few steps even for a short download
local PROGRESS_STALE_MS = 5000 -- an entry not updated for this long is from a dropped job

local function publishProgress(assetId, entry)
  local all = noctalia.state.get("downloadProgress")
  local updated = if type(all) == "table" then table.clone(all) else {}
  updated[assetId] = entry
  noctalia.state.set("downloadProgress", updated)
end

function M.runDownload(assetId, args, onDone)
  local dataDir = noctalia.pluginDataDir()
  local progressPath = if dataDir ~= nil then `{dataDir}/download-{noctalia.nowMs()}-{math.random(100000)}.progress` else nil
  local argv = table.clone(args)
  if progressPath ~= nil then
    table.insert(argv, "--progress")
    table.insert(argv, progressPath)
  end
  local lastDone = -1
  M.runHelperDetached(argv, function(data)
    if progressPath ~= nil then
      noctalia.runAsync({ "rm", "-f", progressPath }, function(_res) end, 5000)
    end
    if lastDone >= 0 then
      publishProgress(assetId, nil)
    end
    onDone(data)
  end, DOWNLOAD_POLL_MS, function()
    if progressPath == nil or not noctalia.fileExists(progressPath) then
      return
    end
    local p = noctalia.json.decode(noctalia.readFile(progressPath) or "")
    if type(p) == "table" and type(p.done) == "number" then
      lastDone = p.done
      publishProgress(assetId, { done = p.done, total = tonumber(p.total) or 0, at = noctalia.nowMs() })
    end
  end)
end

local function megabytes(bytes)
  if bytes >= 1024 * 1024 * 1024 then
    return string.format("%.2f GB", bytes / (1024 * 1024 * 1024))
  end
  return string.format("%.1f MB", bytes / (1024 * 1024))
end

-- "12.3 / 50.0 MB" (or "12.3 MB" when the size is unknown) while the asset is
-- downloading; nil otherwise.
function M.progressText(assetId)
  local all = noctalia.state.get("downloadProgress")
  local p = if type(all) == "table" then all[assetId] else nil
  if type(p) ~= "table" or noctalia.nowMs() - (p.at or 0) > PROGRESS_STALE_MS then
    return nil
  end
  if (p.total or 0) > 0 then
    local total = megabytes(p.total)
    local unit = string.match(total, "%a+$")
    local done = if unit == "GB" then string.format("%.2f", p.done / (1024 * 1024 * 1024)) else string.format("%.1f", p.done / (1024 * 1024))
    return `{done} / {total}`
  end
  return megabytes(p.done)
end

-- This plugin's version, read once from the installed plugin.toml (so it always
-- matches what is actually running); "" if it can't be read.
local pluginVersionCache = nil
function M.pluginVersion()
  if pluginVersionCache == nil then
    local dir = noctalia.pluginDir()
    local text = if dir ~= nil then noctalia.readFile(dir .. "/plugin.toml") else nil
    local version = if type(text) == "string" then string.match("\n" .. text, '\nversion%s*=%s*"([^"\n]+)"') else nil
    pluginVersionCache = version or ""
  end
  return pluginVersionCache
end

-- Panel: is the running service from an older version (kept running across an update)?
-- Then reload the plugin once (turn it off and on, from a detached process so it
-- survives this script being stopped); if that was tried already for this version,
-- tell the user instead. Returns true when a reload was started.
function M.finishUpdateIfStale()
  local mine = M.pluginVersion()
  local running = noctalia.state.get("serviceVersion")
  if mine == "" or running == mine then
    return false
  end
  local dir = noctalia.pluginDataDir()
  local marker = if dir ~= nil then dir .. "/reload-attempt" else nil
  local tried = if marker ~= nil and noctalia.fileExists(marker) then noctalia.readFile(marker) else nil
  if tried == mine then
    noctalia.notifyError(tr("title"), tr("update.stale_service"))
    return false
  end
  if marker ~= nil then
    noctalia.writeFile(marker, mine)
  end
  noctalia.notify(tr("title"), tr("update.reloading", { version = mine }))
  noctalia.runAsync({
    "setsid", "-f", "sh", "-c",
    "sleep 0.5; noctalia msg plugins disable ryuo/immich-wallpapers >/dev/null; sleep 1; noctalia msg plugins enable ryuo/immich-wallpapers >/dev/null",
  })
  return true
end

-- Human-readable status for a successful ping result.
function M.connectedText(data)
  local version = if type(data.version) == "string" and data.version ~= "" then data.version else "?"
  if type(data.user) == "string" and data.user ~= "" then
    return tr("status.connected", { user = data.user, version = version })
  end
  return tr("status.connected_no_user", { version = version })
end

-- Pings the server. onDone(ok, text, offline, data) gets a status line; with notify = true the
-- result is also shown as a notification.
function M.testConnection(notify, onDone)
  if not M.configured() then
    local text = tr("errors.not_configured")
    if notify then
      noctalia.notifyError(tr("test.title"), text)
    end
    if onDone then
      onDone(false, text)
    end
    return
  end
  M.runHelper({ "ping" }, function(data)
    local ok = data.error == nil
    local text = if ok then M.connectedText(data) else data.error
    if notify then
      if ok then
        noctalia.notify(tr("test.title"), tr("test.ok", { status = text }))
      else
        noctalia.notifyError(tr("test.title"), tr("test.failed", { error = text }))
      end
    end
    if onDone then
      onDone(ok, text, data.offline == true, data)
    end
  end)
end

-- ── Outputs / wallpaper ─────────────────────────────────────────────────────

-- Compact layout for the whole plugin (panel rows and the preview's editor): the
-- "editor_layout" setting, where "auto" picks it on screens narrower than 1700
-- logical px (e.g. laptops). output: the screen in question ({ width }), nil = focused.
M.COMPACT_BELOW = 1700
function M.compactLayout(output)
  local layout = noctalia.getConfig("editor_layout")
  if layout == "compact" then
    return true
  elseif layout == "wide" then
    return false
  end
  if output == nil then
    local name = noctalia.focusedOutputName()
    for _, o in ipairs(noctalia.outputs()) do
      if o.name == name then
        output = o
      end
    end
  end
  return ((output and output.width) or 1920) < M.COMPACT_BELOW
end

function M.outputs()
  local list = noctalia.outputs() or {}
  table.sort(list, function(a, b)
    if a.x ~= b.x then
      return a.x < b.x
    end
    return a.name < b.name
  end)
  return list
end

local function assetIdFromPath(path)
  if type(path) ~= "string" then
    return nil
  end
  -- immich_<id>.jpg, or a crop made in the preview: immich_<id>_crop-<monitor>-….jpg
  -- Plain searches only: a single pattern over the whole path backtracked badly
  -- (~0.03 ms a call), and this runs for every tile on every panel rebuild.
  local slash, at = 0, 0
  while true do
    at = string.find(path, "/", slash + 1, true)
    if at == nil then
      break
    end
    slash = at
  end
  local start = string.find(path, "immich_", slash + 1, true)
  if start == nil then
    return nil
  end
  local id = string.match(path, "^[%w%-]+", start + 7)
  if id == nil or string.find(path, "%.%w+$", start + 7 + #id) == nil then
    return nil -- needs a file extension after the id
  end
  return id
end

M.assetIdFromPath = assetIdFromPath

-- Immich asset id shown on `target` (a connector, or ALL_OUTPUTS when every output
-- shows the same Immich photo); nil otherwise. getPath(connector) defaults to
-- noctalia.wallpaperPath.
function M.currentAssetId(target, getPath)
  getPath = getPath or noctalia.wallpaperPath
  if target ~= M.ALL_OUTPUTS then
    return assetIdFromPath(getPath(target))
  end
  local id = nil
  for i, output in ipairs(M.outputs()) do
    local this = assetIdFromPath(getPath(output.name))
    if this == nil or (i > 1 and this ~= id) then
      return nil
    end
    id = this
  end
  return id
end

-- ── Live wallpapers (videos / GIFs, played by mpvpaper) ─────────────────────

local LIVE_EXTS = { mp4 = "video", webm = "video", mov = "video", mkv = "video", m4v = "video", avi = "video", gif = "gif" }

-- "video", "gif", or nil for a still image (by file extension).
function M.liveKind(path)
  if type(path) ~= "string" then
    return nil
  end
  local ext = string.match(path, "%.(%w+)$")
  return if ext ~= nil then LIVE_EXTS[string.lower(ext)] else nil
end

-- What the service is playing: { [connector] = { video, poster } } (shared state,
-- kept up to date by service.luau).
function M.liveState()
  local live = noctalia.state.get("live")
  return if type(live) == "table" then live else {}
end

-- The video playing on `connector`, if Noctalia's own wallpaper there is still the
-- poster frame the service set for it (anything else means it was replaced).
function M.liveVideoFor(connector, noctaliaPath)
  local entry = M.liveState()[connector]
  if type(entry) ~= "table" or entry.poster == nil then
    return nil
  end
  local current = noctaliaPath or noctalia.wallpaperPath(connector)
  return if current == entry.poster then entry.video else nil
end

local liveSeq = 0
-- liveOpts (videos / GIFs only): { volume = 0..100, fill = "crop"|"fit"|"stretch"|"center"|"",
-- zoom = 1..5, px / py = 0..1 (Fill-mode crop) }
-- from the preview's video editor; nil keeps what was chosen for this video before.
function M.setWallpaper(path, target, liveOpts)
  if M.liveKind(path) ~= nil then
    -- The service owns the players (panel and preview scripts unload on close).
    liveSeq += 1
    local opts = if type(liveOpts) == "table" then liveOpts else {}
    noctalia.state.set("liveRequest", {
      path = path,
      target = target or M.ALL_OUTPUTS,
      volume = opts.volume,
      fill = opts.fill,
      zoom = opts.zoom,
      px = opts.px,
      py = opts.py,
      seq = `{os.time()}-{os.clock()}-{liveSeq}`,
    })
    return
  end
  if target == nil or target == M.ALL_OUTPUTS then
    noctalia.setWallpaper(path)
  else
    noctalia.setWallpaper(target, path)
  end
end

-- Downloads (or reuses) the asset into the wallpaper folder. onDone(data) gets the
-- helper result ({ path } or { error }).
function M.downloadAsset(assetId, onDone)
  local quality = noctalia.getConfig("quality")
  if type(quality) ~= "string" or quality == "" then
    quality = "original"
  end
  M.runDownload(assetId, { "download", "--id", assetId, "--dest-dir", M.downloadDir(), "--split", "--quality", quality }, onDone)
end

-- Downloads (or reuses) the asset and sets it as wallpaper. onDone(ok, err, path).
function M.applyAsset(assetId, target, onDone, liveOpts)
  M.downloadAsset(assetId, function(data)
    if data.error ~= nil then
      noctalia.notifyError(tr("title"), tr("errors.apply_failed", { error = data.error }))
      if onDone then
        onDone(false, data.error)
      end
      return
    end
    M.setWallpaper(data.path, target, liveOpts)
    if onDone then
      onDone(true, nil, data.path)
    end
  end)
end

-- Favorites / unfavorites the asset in Immich. onDone(ok, favorite) gets the
-- server's resulting state. On success the change is published in shared state
-- "favoriteChanged" so the panel and the preview stay in sync.
function M.setFavorite(assetId, value, onDone)
  M.runHelper({ "favorite", "--id", assetId, "--value", if value then "true" else "false" }, function(data)
    if data.error ~= nil then
      noctalia.notifyError(tr("title"), tr("errors.favorite_failed", { error = data.error }))
      if onDone then
        onDone(false, not value)
      end
      return
    end
    local favorite = data.favorite == true
    noctalia.state.set("favoriteChanged", { id = assetId, favorite = favorite, at = os.clock() })
    if onDone then
      onDone(true, favorite)
    end
  end)
end

-- Random photo(s): one for every output, or a different one per output.
function M.applyRandom(perOutput)
  if not M.configured() then
    noctalia.notifyError(tr("title"), tr("errors.not_configured"))
    return
  end
  local outputs = M.outputs()
  local want = perOutput and math.max(1, #outputs) or 1
  -- Respect the panel's "Favorites only" toggle and hidden albums.
  local saved = M.loadUiState()
  local hidden = if type(saved.hiddenAlbums) == "table" then saved.hiddenAlbums else {}
  local args = M.searchArgs("random", "", "", 1, saved.favoritesOnly == true, { excludeAlbums = hidden })
  -- override the page size: a few spares in case some are filtered out
  for i, a in ipairs(args) do
    if a == "--size" then
      args[i + 1] = tostring(math.max(10, want * 4))
    end
  end
  M.runHelper(args, function(data)
    if data.error ~= nil then
      noctalia.notifyError(tr("title"), data.error)
      return
    end
    local items = data.items or {}
    if #items == 0 then
      noctalia.notifyError(tr("title"), tr("errors.random_empty"))
      return
    end
    if not perOutput or #outputs == 0 then
      M.applyAsset(items[1].id, M.ALL_OUTPUTS)
      return
    end
    for i, output in ipairs(outputs) do
      M.applyAsset(items[((i - 1) % #items) + 1].id, output.name)
    end
  end)
end

-- ── Persisted panel state (mode, query, album, target output) ───────────────

local function uiStatePath()
  local dataDir = noctalia.pluginDataDir()
  if dataDir == nil then
    return nil
  end
  return dataDir .. "/ui-state.json"
end

function M.loadUiState()
  local path = uiStatePath()
  if path == nil or not noctalia.fileExists(path) then
    return {}
  end
  local text = noctalia.readFile(path)
  local data = text and noctalia.json.decode(text)
  if type(data) == "table" then
    return data
  end
  return {}
end

function M.saveUiState(state)
  local path = uiStatePath()
  if path ~= nil then
    noctalia.writeFile(path, noctalia.json.encode(state) or "{}")
  end
end

return M
