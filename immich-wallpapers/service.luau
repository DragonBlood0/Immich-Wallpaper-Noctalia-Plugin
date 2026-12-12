--!nonstrict
-- Headless entry.
--
-- * Tests the Immich connection whenever the server URL, API key or TLS setting is
--   changed in the plugin settings, and reports the result as a notification
--   (the settings page itself cannot host plugin buttons).
-- * IPC for scripting / keybinds:
--     noctalia msg plugin ryuo/immich-wallpapers:service all random
--     noctalia msg plugin ryuo/immich-wallpapers:service all random-per-monitor
--     noctalia msg plugin ryuo/immich-wallpapers:service all test-connection
--     noctalia msg plugin ryuo/immich-wallpapers:service all toggle
--     noctalia msg plugin ryuo/immich-wallpapers:service all set-live "<DP-1|all> /path/video.mp4"
--     noctalia msg plugin ryuo/immich-wallpapers:service all stop-live
-- * Live wallpapers: plays videos / GIFs with mpvpaper (see "Live wallpapers" below).

local common = require("./common.luau")

-- Which plugin version this service script is. After an automatic update Noctalia
-- may keep the old service script running ("reconfigured in place"); the panel
-- compares this with its own version and reloads the plugin once if they differ.
noctalia.state.set("serviceVersion", common.pluginVersion())

local function connectionSignature()
  return table.concat({
    tostring(noctalia.getConfig("server_url") or ""),
    tostring(noctalia.getConfig("api_key") or ""),
    tostring(noctalia.getConfig("insecure_tls") == true),
  }, "\n")
end

local lastSignature = connectionSignature()
local reconcileLive -- defined below
local restartLivePlayers -- defined below
local queueLive -- defined below

local function liveSignature()
  return `{noctalia.getConfig("live_audio") == true}|{noctalia.getConfig("live_pause_hidden") ~= false}|{noctalia.getSetting("wallpaper.fill_mode")}`
end
local lastLiveSignature = liveSignature()

function onConfigChanged()
  reconcileLive(false) -- a monitor's wallpaper may have been replaced
  local signature = liveSignature()
  if signature ~= lastLiveSignature then
    lastLiveSignature = signature
    restartLivePlayers() -- sound / pause / fill mode changed: apply to what is playing
  end
  local connection = connectionSignature()
  if connection == lastSignature then
    return -- some other setting changed
  end
  lastSignature = connection
  if common.configured() then
    common.testConnection(true)
  end
end

-- One-time move of downloads from the old default folder (Noctalia wallpaper
-- folder/Immich) to the new default (~/Pictures/Immich-Wallpapers). Only when the
-- user never chose a download folder. Monitors showing a moved file are re-pointed.
local function migrateDownloads()
  local configured = noctalia.getConfig("download_dir")
  if type(configured) == "string" and configured ~= "" then
    return
  end
  local dataDir = noctalia.pluginDataDir()
  local flag = if dataDir ~= nil then dataDir .. "/migrated-download-dir" else nil
  if flag == nil or noctalia.fileExists(flag) then
    return
  end
  local from, to = common.legacyDownloadDir(), common.downloadDir()
  if from == to then
    noctalia.writeFile(flag, "same\n")
    return
  end
  common.runHelper({ "migrate", "--src", from, "--dst", to }, function(data)
    if data.error ~= nil then
      noctalia.log(`immich-wallpapers: moving downloads failed: {data.error}`)
      return -- try again next start
    end
    local moved = data.moved or {}
    local count = 0
    for _ in pairs(moved) do
      count += 1
    end
    for _, output in ipairs(common.outputs()) do
      local current = noctalia.wallpaperPath(output.name)
      if type(current) == "string" and moved[current] ~= nil then
        common.setWallpaper(moved[current], output.name)
      end
    end
    noctalia.writeFile(flag, `{count} moved from {from}\n`)
    if count > 0 then
      noctalia.notify(common.tr("title"), common.tr("migrated", { count = count, dir = to }))
    end
  end, 120000)
end
migrateDownloads()

-- "Add images…" in the panel's My wallpapers tab: open a file chooser and copy the
-- picked images into the folder, then bring the panel back.
local importing = false
noctalia.state.watch("importRequest", function(request)
  if type(request) ~= "table" or type(request.dir) ~= "string" or importing then
    return
  end
  importing = true
  common.runHelperDetached({ "import", "--dir", request.dir }, function(data)
    importing = false
    if data.error ~= nil then
      noctalia.notifyError(common.tr("title"), common.tr("mine.import_failed", { error = data.error }))
    elseif #(data.added or {}) > 0 then
      noctalia.notify(common.tr("title"), common.tr("mine.imported", { count = #data.added }))
    end
    noctalia.togglePanel("ryuo/immich-wallpapers:browser")
  end, 500)
end)

-- ── Live wallpapers ─────────────────────────────────────────────────────────
-- A video / GIF wallpaper is an mpvpaper process on that output, with Noctalia's own
-- wallpaper surface hidden there. Noctalia's wallpaper is set to a still frame of the
-- video (the "poster"), so the theme colours follow it and Noctalia remembers it.
-- When that output's wallpaper later stops being the poster (changed in this plugin,
-- Noctalia's wallpaper panel, the CLI…), the player is stopped and Noctalia's
-- wallpaper shown again. Hiding the surface lasts only until Noctalia restarts, so
-- the players are re-applied at startup and when outputs change.

local dataDir = noctalia.pluginDataDir()
local LIVE_FILE = if dataDir ~= nil then dataDir .. "/live-wallpapers.json" else nil
local live = {} -- [connector] = { video, poster, volume?, fill?, zoom?, px?, py? }
local PREFS_FILE = if dataDir ~= nil then dataDir .. "/live-prefs.json" else nil
local prefs = {} -- [asset id or path] = { volume, fill }: the preview's video editor choices
local graceUntil = {} -- [connector] = os.time() until which a fresh apply is not second-guessed

if LIVE_FILE ~= nil and noctalia.fileExists(LIVE_FILE) then
  local saved = noctalia.json.decode(noctalia.readFile(LIVE_FILE) or "")
  if type(saved) == "table" then
    for output, entry in pairs(saved) do
      if type(output) == "string" and type(entry) == "table" and type(entry.video) == "string" and type(entry.poster) == "string" then
        live[output] = {
          video = entry.video,
          poster = entry.poster,
          thumb = entry.thumb,
          volume = tonumber(entry.volume),
          fill = entry.fill,
          zoom = tonumber(entry.zoom),
          px = tonumber(entry.px),
          py = tonumber(entry.py),
          perf = entry.perf,
          fps30 = entry.fps30,
        }
      end
    end
  end
end
if PREFS_FILE ~= nil and noctalia.fileExists(PREFS_FILE) then
  local saved = noctalia.json.decode(noctalia.readFile(PREFS_FILE) or "")
  if type(saved) == "table" then
    prefs = saved
  end
end
noctalia.state.set("livePrefs", prefs)

-- Key for a video's remembered settings: its Immich id when it is a download, so the
-- library tile and the downloaded file share them; otherwise its path.
local function prefsKey(path)
  return common.assetIdFromPath(path) or path
end

local function publishLive()
  local copy = {}
  for output, entry in pairs(live) do
    copy[output] = {
      video = entry.video,
      poster = entry.poster,
      thumb = entry.thumb,
      volume = entry.volume,
      fill = entry.fill,
      zoom = entry.zoom,
      px = entry.px,
      py = entry.py,
      perf = entry.perf,
      fps30 = entry.fps30,
    }
  end
  noctalia.state.set("live", copy)
  if LIVE_FILE ~= nil then
    noctalia.writeFile(LIVE_FILE, noctalia.json.encode(copy) or "{}")
  end
end
publishLive()

local function fillMode()
  local mode = noctalia.getSetting("wallpaper.fill_mode")
  return if type(mode) == "string" and mode ~= "" then mode else "crop"
end

local function startPlayer(output, entry, onStarted, onFailed)
  local fill = if type(entry.fill) == "string" and entry.fill ~= "" then entry.fill else fillMode()
  local volume = tonumber(entry.volume)
  if volume == nil then
    volume = if noctalia.getConfig("live_audio") == true then 100 else 0
  end
  local args = { "live-start", "--monitor", output, "--path", entry.video, "--fill", fill, "--volume", tostring(math.floor(volume)) }
  if fill == "crop" and entry.zoom ~= nil then
    -- Where the video sits (the preview's Fill-mode crop); needs the real pixel size.
    for _, o in ipairs(common.outputs()) do
      if o.name == output then
        local w, h = common.outputPixelSize(o)
        table.insert(args, "--zoom")
        table.insert(args, string.format("%.4f", entry.zoom))
        table.insert(args, "--px")
        table.insert(args, string.format("%.4f", entry.px or 0.5))
        table.insert(args, "--py")
        table.insert(args, string.format("%.4f", entry.py or 0.5))
        table.insert(args, "--screen-w")
        table.insert(args, tostring(w))
        table.insert(args, "--screen-h")
        table.insert(args, tostring(h))
      end
    end
  end
  if noctalia.getConfig("live_pause_hidden") ~= false then
    table.insert(args, "--pause-hidden")
  end
  -- Performance mode: this video's own choice, else the setting (see the helper).
  local perf = entry.perf
  if type(perf) ~= "string" or perf == "" then
    perf = noctalia.getConfig("video_performance")
  end
  if perf ~= "smooth" and perf ~= "lowend" then
    perf = "normal"
  end
  table.insert(args, "--performance")
  table.insert(args, perf)
  -- Limit to 30 fps: this video's own choice, else the setting.
  local fps30 = entry.fps30
  if type(fps30) ~= "boolean" then
    fps30 = noctalia.getConfig("video_limit_fps") == true
  end
  if fps30 then
    table.insert(args, "--fps30")
  end
  if not table.find(args, "--screen-w") then
    for _, o in ipairs(common.outputs()) do
      if o.name == output then
        local w, h = common.outputPixelSize(o) -- low-end copies are made for this size
        table.insert(args, "--screen-w")
        table.insert(args, tostring(w))
        table.insert(args, "--screen-h")
        table.insert(args, tostring(h))
      end
    end
  end
  common.runHelper(args, function(data)
    if data.error ~= nil then
      noctalia.notifyError(common.tr("title"), common.tr("live.failed", { error = data.error }))
      if onFailed then
        onFailed()
      end
      return
    end
    noctalia.setWallpaperEnabled(output, false)
    if onStarted then
      onStarted()
    end
  end, 30000)
end

local function stopPlayer(output)
  live[output] = nil
  graceUntil[output] = nil
  publishLive()
  common.runHelper({ "live-stop", "--monitor", output }, function(_data) end)
  noctalia.setWallpaperEnabled(output, true)
end

-- restart = also (re)start players that should be running (startup, outputs changed,
-- the periodic health check); otherwise only stop the ones whose wallpaper changed.
reconcileLive = function(restart)
  local present = {}
  for _, output in ipairs(common.outputs()) do
    present[output.name] = true
  end
  local now = os.time()
  for output, entry in pairs(live) do
    if present[output] and (graceUntil[output] == nil or now >= graceUntil[output]) then
      if noctalia.wallpaperPath(output) ~= entry.poster or not noctalia.fileExists(entry.video) then
        stopPlayer(output)
      elseif restart then
        startPlayer(output, entry)
      end
    end
  end
end

restartLivePlayers = function()
  for output, entry in pairs(live) do
    common.runHelper({ "live-stop", "--monitor", output }, function(_data)
      startPlayer(output, entry)
    end)
  end
end

-- Applies run one at a time per output, and only the newest request counts: switching
-- quickly used to let a slower, older video start finish last and replace the newer
-- choice (or a photo set meanwhile). A job takes the output over only if it is still
-- the latest request and nobody set another wallpaper there while it was starting.
local pendingLive = {} -- [output] = { path, before } waiting to run (newest replaces older)
local runningLive = {} -- [output] = true while a job runs

local function runNextLive(output)
  local job = pendingLive[output]
  if job == nil then
    runningLive[output] = nil
    return
  end
  pendingLive[output] = nil
  runningLive[output] = true
  local function stillWanted()
    return pendingLive[output] == nil and noctalia.wallpaperPath(output) == job.before
  end
  local function giveUp()
    -- No newer video queued: whatever was live there before stays as it was.
    if pendingLive[output] == nil and live[output] ~= nil and noctalia.wallpaperPath(output) == live[output].poster then
      startPlayer(output, live[output])
    end
    runNextLive(output)
  end
  common.runHelper({ "live-poster", "--src", job.path }, function(res)
    if res.error ~= nil then
      noctalia.notifyError(common.tr("title"), common.tr("live.failed", { error = res.error }))
      giveUp()
      return
    end
    if not stillWanted() then
      giveUp()
      return
    end
    local chosen = prefs[prefsKey(job.path)] or {}
    local entry = {
      video = job.path,
      poster = res.path,
      thumb = res.thumb,
      volume = chosen.volume,
      fill = chosen.fill,
      zoom = chosen.zoom,
      px = chosen.px,
      py = chosen.py,
      perf = chosen.perf,
      fps30 = chosen.fps30,
    }
    graceUntil[output] = os.time() + 5
    startPlayer(output, entry, function()
      if stillWanted() then
        live[output] = entry
        publishLive()
        noctalia.setWallpaper(output, entry.poster) -- theme colours + remembered across restarts
      elseif pendingLive[output] == nil then
        -- Another wallpaper was set while this one started: hand the output back.
        live[output] = nil
        publishLive()
        common.runHelper({ "live-stop", "--monitor", output }, function(_data) end)
        noctalia.setWallpaperEnabled(output, true)
      end
      runNextLive(output)
    end, giveUp)
  end, 60000)
end

queueLive = function(output, path)
  pendingLive[output] = { path = path, before = noctalia.wallpaperPath(output) }
  if not runningLive[output] then
    runNextLive(output)
  end
end

-- opts: { volume, fill, zoom, px, py } from the preview's video editor (saved for this
-- video), or nil to use what was saved for it before.
local function applyLive(path, targets, opts)
  local key = prefsKey(path)
  if type(opts) == "table" and (opts.volume ~= nil or opts.fill ~= nil or opts.perf ~= nil or opts.fps30 ~= nil) then
    prefs[key] = {
      perf = if opts.perf == "" then nil else opts.perf, -- this video's performance mode (nil = the setting)
      fps30 = if type(opts.fps30) == "boolean" then opts.fps30 else nil, -- nil = the setting
      volume = tonumber(opts.volume),
      fill = opts.fill,
      zoom = tonumber(opts.zoom),
      px = tonumber(opts.px),
      py = tonumber(opts.py),
    }
    noctalia.state.set("livePrefs", prefs)
    if PREFS_FILE ~= nil then
      noctalia.writeFile(PREFS_FILE, noctalia.json.encode(prefs) or "{}")
    end
  end
  for _, output in ipairs(targets) do
    queueLive(output, path)
  end
end

noctalia.state.watch("liveRequest", function(request)
  if type(request) ~= "table" or type(request.path) ~= "string" or request.seq == nil then
    return
  end
  if noctalia.state.get("liveRequestDone") == request.seq then
    return -- already handled (e.g. before this script was reloaded)
  end
  noctalia.state.set("liveRequestDone", request.seq)
  local targets = {}
  if request.target == nil or request.target == common.ALL_OUTPUTS then
    for _, output in ipairs(common.outputs()) do
      table.insert(targets, output.name)
    end
  else
    targets = { request.target }
  end
  applyLive(request.path, targets, {
    volume = request.volume,
    fill = request.fill,
    zoom = request.zoom,
    px = request.px,
    py = request.py,
    perf = request.perf,
    fps30 = request.fps30,
  })
end)

-- ── Downloads ────────────────────────────────────────────────────────────────
-- Downloads and applies requested by the panel / preview (common.requestDownload).
-- The service runs them because it outlives both: a download keeps going, and Apply
-- still happens, after they close. Several run at once; each can be cancelled
-- (common.cancelDownload).
local downloadsStarted = {}

local function publishDownloadResult(seq, data)
  local all = noctalia.state.get("downloadResults")
  local now = noctalia.nowMs()
  local updated = {}
  if type(all) == "table" then
    for key, value in pairs(all) do
      if type(value) == "table" and now - (value.at or 0) < 120000 then
        updated[key] = value
      end
    end
  end
  updated[seq] = { data = data, at = now }
  noctalia.state.set("downloadResults", updated)
end

local function startDownload(req)
  local meta = if type(req.meta) == "table" then req.meta else {}
  local name = if type(meta.name) == "string" and meta.name ~= "" then meta.name else common.tr("download.this_file")
  local applying = req.target ~= nil
  if req.notify then
    noctalia.notify(common.tr("title"), common.tr(if applying then "download.started_apply" else "download.started", { name = name }))
  end
  local listedMeta = { name = meta.name, thumb = meta.thumb, kind = meta.kind, listed = true }
  common.runDownload(req.id, common.downloadArgs(req.id), function(result)
    local data = table.clone(result)
    if data.cancelled then
      noctalia.notify(common.tr("title"), common.tr("download.cancelled", { name = name }))
      data.notified = true
    elseif data.error ~= nil then
      noctalia.notifyError(common.tr("title"), common.tr(if applying then "errors.apply_failed" else "download.failed", { error = data.error }))
      data.notified = true
    else
      if applying then
        if common.liveKind(data.path) ~= nil then
          local targets = {}
          if req.target == common.ALL_OUTPUTS then
            for _, output in ipairs(common.outputs()) do
              table.insert(targets, output.name)
            end
          else
            targets = { req.target }
          end
          local opts = if type(req.liveOpts) == "table" then req.liveOpts else {}
          applyLive(data.path, targets, { volume = opts.volume, fill = opts.fill, zoom = opts.zoom, px = opts.px, py = opts.py, perf = opts.perf, fps30 = opts.fps30 })
        else
          common.setWallpaper(data.path, req.target)
        end
        if req.publishApplied then
          noctalia.state.set("previewApplied", {
            id = req.id, target = req.target, path = data.path, name = meta.name, thumb = meta.thumb,
            width = meta.width, height = meta.height, at = noctalia.nowMs(),
          })
        end
      elseif req.notifyDone then
        noctalia.notify(common.tr("title"), common.tr("download.saved", { name = name, dir = common.downloadDir() }))
      end
      noctalia.state.set("libraryDownloaded", { id = req.id, path = data.path, at = noctalia.nowMs() })
    end
    publishDownloadResult(req.seq, data)
  end, listedMeta)
end

local function onDownloadRequests(list)
  if type(list) ~= "table" or #list == 0 then
    return
  end
  noctalia.state.set("downloadRequests", {})
  for _, req in ipairs(list) do
    if type(req) == "table" and type(req.id) == "string" and req.seq ~= nil and not downloadsStarted[req.seq] then
      downloadsStarted[req.seq] = true
      startDownload(req)
    end
  end
end
noctalia.state.watch("downloadRequests", onDownloadRequests)
onDownloadRequests(noctalia.state.get("downloadRequests")) -- queued while this script reloaded

function onOutputsChanged()
  reconcileLive(true)
end

-- ── Recently applied ─────────────────────────────────────────────────────────
-- When each wallpaper was last put on a monitor (from this plugin, Noctalia's own
-- wallpaper panel, the command line…), for My wallpapers' "Recently applied" sort:
-- shared state "appliedHistory" ({ [common.historyKey(path)] = nowMs }), saved in
-- applied-history.json. Checked every 2 s; a video counts as the video, not its still.
local HISTORY_FILE = if dataDir ~= nil then dataDir .. "/applied-history.json" else nil
local HISTORY_MAX = 1000
local appliedHistory = {}
local historyShown = {} -- [output] = path last seen there
local historyIsNew = HISTORY_FILE == nil or not noctalia.fileExists(HISTORY_FILE)
if not historyIsNew then
  local saved = noctalia.json.decode(noctalia.readFile(HISTORY_FILE) or "")
  if type(saved) == "table" then
    for key, at in pairs(saved) do
      if type(key) == "string" and type(at) == "number" then
        appliedHistory[key] = at
      end
    end
  end
end

local function saveHistory()
  local count = 0
  for _ in pairs(appliedHistory) do
    count += 1
  end
  if count > HISTORY_MAX then
    local list = {}
    for key, at in pairs(appliedHistory) do
      table.insert(list, { key = key, at = at })
    end
    table.sort(list, function(a, b)
      return a.at > b.at
    end)
    appliedHistory = {}
    for i = 1, HISTORY_MAX do
      appliedHistory[list[i].key] = list[i].at
    end
  end
  noctalia.state.set("appliedHistory", table.clone(appliedHistory))
  if HISTORY_FILE ~= nil then
    noctalia.writeFile(HISTORY_FILE, noctalia.json.encode(appliedHistory) or "{}")
  end
end

-- first: the wallpapers showing when the service starts are only remembered as "seen"
-- (they count as applied only on the very first run, to start the history).
local function trackApplied(first)
  local changed = false
  for _, output in ipairs(common.outputs()) do
    local path = noctalia.wallpaperPath(output.name)
    local entry = live[output.name]
    if entry ~= nil and path == entry.poster then
      path = entry.video
    end
    if type(path) == "string" and path ~= historyShown[output.name] then
      historyShown[output.name] = path
      local key = common.historyKey(path)
      if key ~= nil and (not first or historyIsNew) then
        appliedHistory[key] = noctalia.nowMs()
        changed = true
      end
    end
  end
  if changed or first then
    saveHistory()
  end
end
trackApplied(true)

noctalia.state.watch("appliedHistoryClear", function(seq)
  if seq == nil or seq == noctalia.state.get("appliedHistoryCleared") then
    return
  end
  noctalia.state.set("appliedHistoryCleared", seq)
  appliedHistory = {} -- what is showing now stays "seen", so it does not come straight back
  saveHistory()
end)

local ticks = 0
noctalia.setUpdateInterval(2000)
function update()
  ticks += 1
  reconcileLive(ticks % 15 == 0) -- every 30 s also restart a player that died
  trackApplied(false)
end

-- Startup: players this plugin started but no longer tracks (e.g. left playing when
-- it was turned off, then the wallpaper changed) are stopped, and Noctalia's own
-- wallpaper is shown again on those outputs.
common.runHelper({ "live-status" }, function(data)
  for output in pairs(if type(data.outputs) == "table" then data.outputs else {}) do
    if live[output] == nil then
      common.runHelper({ "live-stop", "--monitor", output }, function(_data) end)
      noctalia.setWallpaperEnabled(output, true)
    end
  end
  reconcileLive(true)
end)

-- The download folder used to be flat; it is now split into Photos/ and Videos/ (with
-- hidden .crops/ and .upscaled/). Sort what is still loose (safe to repeat: nothing
-- left to move afterwards) and re-point monitors and playing videos at moved files.
local function migrateLayout()
  for output in pairs(live) do
    graceUntil[output] = os.time() + 120 -- a video's file moves: don't stop it meanwhile
  end
  -- own wallpapers first (.crops -> .edited), then the download folder; re-pointing
  -- happens once both are done
  common.runHelper({ "migrate", "--src", common.myDir(), "--edited" }, function(_mine)
  common.runHelper({ "migrate", "--src", common.downloadDir(), "--layout" }, function(data)
    local moved = if type(data.moved) == "table" then data.moved else {}
    -- Where a file of the download folder is now. Found by name rather than only from
    -- this run's list: an earlier run may have moved it and been stopped (plugin
    -- reloads) before it could re-point anything.
    local root = common.downloadDir() .. "/"
    local function relocate(path)
      if type(path) ~= "string" then
        return nil
      end
      if moved[path] ~= nil then
        return moved[path]
      end
      if noctalia.fileExists(path) then
        return nil
      end
      -- .crops was renamed .edited (download folder and own wallpapers alike)
      local renamed = string.gsub(path, "/%.crops/", "/.edited/")
      if renamed ~= path and noctalia.fileExists(renamed) then
        return renamed
      end
      if string.sub(path, 1, #root) ~= root then
        return nil
      end
      local name = string.match(path, "([^/]+)$")
      for _, dir in ipairs({ common.photosDir(), common.videosDir(), common.photosDir() .. "/.edited", common.photosDir() .. "/.upscaled" }) do
        if noctalia.fileExists(dir .. "/" .. name) then
          return dir .. "/" .. name
        end
      end
      return nil
    end
    for _, output in ipairs(common.outputs()) do
      local new = relocate(noctalia.wallpaperPath(output.name))
      if new ~= nil then
        noctalia.setWallpaper(output.name, new)
      end
    end
    local changed = false
    for _, entry in pairs(live) do
      local new = relocate(entry.video)
      if new ~= nil then
        entry.video = new
        changed = true
      end
    end
    if changed then
      publishLive()
    end
    for output in pairs(live) do
      graceUntil[output] = nil
    end
    if data.error ~= nil then
      noctalia.log(`immich-wallpapers: sorting the download folder failed: {data.error}`)
    end
    reconcileLive(true)
  end, 120000)
  end, 120000)
end
migrateLayout()

-- Result / progress files of detached jobs whose panel or preview closed before they
-- finished (common.runHelperDetached, common.runDownload).
do
  local dataDir = noctalia.pluginDataDir()
  if dataDir ~= nil then
    noctalia.runAsync({
      "find", dataDir, "-maxdepth", "1", "(", "-name", "job-*.json", "-o", "-name", "download-*.progress", ")",
      "-mmin", "+60", "-delete",
    }, function(_res) end, 10000)
  end
end

-- No onExit cleanup on purpose: Noctalia drops API calls made from onExit, so the
-- hidden wallpaper surface could not be shown again; stopping the player there would
-- leave the output blank until Noctalia restarts. Turning the plugin off therefore
-- leaves a video playing; on the next start the service takes it over again (or
-- stops it when that output's wallpaper changed meanwhile).

function onIpc(event, payload)
  if event == "random" then
    common.applyRandom(false)
  elseif event == "random-per-monitor" then
    common.applyRandom(true)
  elseif event == "test-connection" then
    common.testConnection(true)
  elseif event == "set-live" then
    -- payload: "<connector|all> <path>" (the path may contain spaces)
    local where, path = string.match(tostring(payload or ""), "^%s*(%S+)%s+(.-)%s*$")
    if where == nil or path == nil or path == "" or common.liveKind(path) == nil then
      noctalia.log("immich-wallpapers: set-live expects '<connector|all> <video or GIF path>'")
      return
    end
    local targets = {}
    for _, output in ipairs(common.outputs()) do
      if where == "all" or output.name == where then
        table.insert(targets, output.name)
      end
    end
    if #targets == 0 then
      noctalia.log(`immich-wallpapers: set-live: unknown output '{where}'`)
      return
    end
    applyLive(path, targets)
  elseif event == "stop-live" then
    for output in pairs(live) do
      stopPlayer(output)
    end
  elseif event == "toggle" then
    noctalia.togglePanel("ryuo/immich-wallpapers:browser")
  else
    noctalia.log(`immich-wallpapers: unknown IPC event '{event}'`)
  end
end
