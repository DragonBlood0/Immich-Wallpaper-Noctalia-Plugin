--!nonstrict
-- Immich wallpaper browser panel.
--
-- Search the Immich library (smart/CLIP search, file name, album, recent, random,
-- optionally favorites only), sort the loaded photos (color, aspect ratio,
-- resolution), pick the target monitor, and click a photo to download it into the
-- wallpaper folder and apply it. The gear opens a settings page with the connection
-- test and the album visibility list.

local common = require("./common.luau")
local tr = common.tr

local PANEL_WIDTH = 900
local PANEL_PADDING = 28 -- Style::panelPadding * 2 on the host surface
local COLUMNS = 4
local COLUMN_GAP = 12
local TILE_RADIUS = 12
local LOAD_MORE_THRESHOLD = 400 -- px from the bottom of the grid
-- My wallpapers tiles built per page: a rebuild builds every shown tile, and with a
-- few hundred files that alone ran past the 25 ms callback budget on slow CPUs.
local WALL_PAGE = 48
local MAX_EMPTY_PAGES = 3 -- stop auto-paging after this many fully filtered batches

local MODES = { "smart", "filename", "album", "recent", "random" }
-- Client-side orderings of the loaded results. "default" keeps the server order
-- (relevance for smart search, newest first otherwise).
local SORTS = { "default", "color", "aspect", "resolution" }
-- My wallpapers' sorts: the library's plus when it was added here (downloaded or imported) and when
-- it was last applied. (A field, not a local: this chunk is at Luau's 200-local limit.)
SORTS.wall = { "default", "favorites", "added", "applied", "color", "aspect", "resolution" }
SORTS.confirmClear = false -- "Clear history?" showing next to the Recently applied sort

-- Filters (applied by the helper while it pages through Immich).
-- Swatch fill colors are fixed so they read the same in every theme.
local COLORS = {
  { key = "red", fill = "#e53935" },
  { key = "orange", fill = "#fb8c00" },
  { key = "yellow", fill = "#fdd835" },
  { key = "green", fill = "#43a047" },
  { key = "teal", fill = "#00acc1" },
  { key = "blue", fill = "#1e88e5" },
  { key = "purple", fill = "#8e24aa" },
  { key = "pink", fill = "#ec407a" },
  { key = "brown", fill = "#795548" },
  { key = "white", fill = "#f5f5f5" },
  { key = "grey", fill = "#9e9e9e" },
  { key = "black", fill = "#212121" },
}

local RESOLUTIONS = {
  { key = "any" },
  { key = "monitor" },
  { key = "hd", w = 1280, h = 720 },
  { key = "wxga", w = 1366, h = 768 },
  { key = "hdplus", w = 1600, h = 900 },
  { key = "fhd", w = 1920, h = 1080 },
  { key = "qhd", w = 2560, h = 1440 },
  { key = "uwqhd", w = 3440, h = 1440 },
  { key = "4k", w = 3840, h = 2160 },
  { key = "5k", w = 5120, h = 2880 },
}

local ASPECTS = {
  { key = "any" },
  { key = "monitor", tol = 0.04 },
  { key = "16:9", ratio = 16 / 9, tol = 0.03 },
  { key = "16:10", ratio = 16 / 10, tol = 0.03 },
  { key = "21:9", ratio = 43 / 18, tol = 0.05 }, -- 2.33 (64:27) - 2.40 (12:5)
  { key = "32:9", ratio = 32 / 9, tol = 0.04 },
  { key = "3:2", ratio = 3 / 2, tol = 0.03 },
  { key = "4:3", ratio = 4 / 3, tol = 0.03 },
  { key = "1:1", ratio = 1, tol = 0.03 },
  { key = "9:16", ratio = 9 / 16, tol = 0.03 },
}

local closeButton = true

-- search state
local modeIndex = 1
local query = ""
local albumId = ""
local results = {}
local nextPage = nil
local loading = false
local loadingMore = false
local errorMessage = ""
local hasSearched = false
local searchSeq = 0
local hiddenCount = 0 -- photos dropped by the landscape / minimum-width filters
local emptyStreak = 0 -- consecutive pages whose photos were all filtered out
local favoritesOnly = false
-- Type filter (library and My wallpapers): all, images (photos and GIFs, as Immich
-- counts them) or videos.
local TYPES = { "all", "images", "videos" }
local LIBRARY_TYPE_DEFAULT = 2 -- images: the library was photos-only before videos came
local WALL_TYPE_DEFAULT = 1 -- all
local libraryTypeIndex = LIBRARY_TYPE_DEFAULT
local wallTypeIndex = WALL_TYPE_DEFAULT
local colorFilter = "" -- "" = any
local resolutionIndex = 1
local aspectIndex = 1
local sortIndex = 1
local sortReversed = false

-- albums
local albums = {}
local albumsLoading = false
local hiddenAlbums = {} -- albumId -> true: hidden from the picker and from all results
local hiddenAlbumsChanged = false -- re-run the search when leaving the settings page
local resultsHiddenKey = "" -- hidden albums the shown results were fetched with

-- connection status line
local connection = nil -- { ok, text, checkedAt }
local checkingConnection = false
-- Set (to the error text) when the server can't be reached. Every Immich request
-- stops until the user presses Retry; My wallpapers keeps working.
local offline = nil

-- "browse" (search grid) or "settings" (connection test + album visibility)
local view = "browse"
-- tab inside the browse view: "library" (Immich search) or "downloaded" (local files)
local tab = "library" -- "library", or inside My wallpapers: "downloaded" / "mine" (system)
local lastMineView = "downloaded" -- (My wallpapers is one view now; kept for old saved state)
local showSystem = false -- My wallpapers also lists the system wallpapers folder
local wallSortIndex = 1 -- My wallpapers sort (same choices as the library; "default" = newest first)
local wallSortReversed = false
-- Resolution filter mode per tab: "min" = the chosen size or larger, "exact" = exactly
-- it, "max" = it or smaller. (One table: the panel chunk is at Luau's 200-local limit.)
local resMode = { library = "min", wall = "min", order = { "min", "exact", "max" } }

function resMode.next(mode)
  for i, m in ipairs(resMode.order) do
    if m == mode then
      return resMode.order[i % #resMode.order + 1]
    end
  end
  return "min"
end

function resMode.read(value)
  -- (true = the earlier on/off "exactly" setting)
  if value == true then
    return "exact"
  end
  return if value == "exact" or value == "max" then value else "min"
end
-- My wallpapers filters (same choices as the library, applied to the local files)
local wallColor = ""
local wallResIndex = 1
local wallAspectIndex = 1
local localItems = {}
local downloadedIds = {} -- Immich id -> path of its original in the download folder
local localById = {} -- Immich id -> its Downloaded entry (crops included)
local downloading = {} -- ids being downloaded with the Download button
local localBytes = 0
local localLoading = false
local localError = ""
local localSeq = 0
local pendingDelete = nil -- path asking "Delete?"
-- Downloaded tab favorites: kept by the plugin only (never sent to Immich).
local localStars = {} -- asset id -> true
local localStarsOnly = false
do
  local dir = noctalia.pluginDataDir()
  local path = if dir ~= nil then dir .. "/downloaded-favorites.json" else nil
  if path ~= nil and noctalia.fileExists(path) then
    local saved = noctalia.json.decode(noctalia.readFile(path) or "")
    if type(saved) == "table" then
      for _, id in ipairs(saved) do
        if type(id) == "string" then
          localStars[id] = true
        end
      end
    end
  end
end

local function saveLocalStars()
  local dir = noctalia.pluginDataDir()
  if dir == nil then
    return
  end
  local ids = {}
  for id, on in pairs(localStars) do
    if on then
      table.insert(ids, id)
    end
  end
  table.sort(ids)
  noctalia.writeFile(dir .. "/downloaded-favorites.json", noctalia.json.encode(ids) or "[]")
end
-- "My wallpapers" tab (the user's own images)
local myItems = {}

-- File name without folder or extension ("/a/b.c.jpg" -> "b.c"). Plain searches and a
-- cache: the pattern version backtracked over the whole path (~0.2 ms a call) and ran
-- for every system wallpaper on every rebuild.
local stemCache = {}
local function stemOf(path)
  local cached = stemCache[path]
  if cached ~= nil then
    return cached
  end
  local slash, at = 0, 0
  while true do
    at = string.find(path, "/", slash + 1, true)
    if at == nil then
      break
    end
    slash = at
  end
  local first = if slash < #path then slash + 1 else 1
  local dot, scan = nil, first
  while true do
    at = string.find(path, ".", scan, true)
    if at == nil then
      break
    end
    dot, scan = at, at + 1
  end
  local stem = if dot ~= nil and dot < #path then string.sub(path, first, dot - 1) else string.sub(path, first)
  stemCache[path] = stem
  return stem
end
-- Lookups over myItems, rebuilt when the list loads (monitor cards used to scan the
-- whole list, building strings per file, on every rebuild).
local myByPath = {} -- path -> true
local myByStem = {} -- file name without extension -> path (first one wins)
local myBytes = 0
local myLoading = false
local myError = ""
local mySeq = 0
local pendingTrash = nil -- path asking "Move to trash?"
local importing = false

-- apply state
local target = common.ALL_OUTPUTS
local applying = {} -- assetId -> true
local currentId = nil
local favoriting = {} -- assetId -> true while the Immich request runs

-- "Now showing" strip. noctalia.wallpaperPath() may lag right after setWallpaper, so
-- paths applied from this panel/preview are remembered until the panel reopens.
local appliedPaths = {} -- connector -> path
local assetInfo = {} -- assetId -> { name, thumb, width, height }
local infoRequested = {} -- assetId -> true
local STRIP_THUMB_H = 60
local pendingUnfav = nil -- assetId whose heart is asking "Unfavorite?"
local previewMode = "photo" -- preview view: "photo" or "monitor"

local needsInitialLoad = false
local render
local renderDirty = false -- see render(): rebuild pending for the next frame
local renderSlow = false -- a rebuild took long: stop animating the spinner

local function mode()
  return MODES[modeIndex]
end

local function modeNeedsQuery()
  return mode() == "smart" or mode() == "filename"
end

local function persist()
  local hidden = {}
  for id, isHidden in pairs(hiddenAlbums) do
    if isHidden then
      table.insert(hidden, id)
    end
  end
  table.sort(hidden)
  common.saveUiState({
    mode = mode(),
    query = query,
    albumId = albumId,
    target = target,
    favoritesOnly = favoritesOnly,
    libraryType = TYPES[libraryTypeIndex],
    wallType = TYPES[wallTypeIndex],
    downloadedFavoritesOnly = localStarsOnly,
    color = colorFilter,
    resolution = RESOLUTIONS[resolutionIndex].key,
    resolutionMode = resMode.library,
    aspect = ASPECTS[aspectIndex].key,
    sort = SORTS[sortIndex],
    sortReversed = sortReversed,
    hiddenAlbums = hidden,
    previewMode = previewMode,
    tab = tab,
    mineView = lastMineView,
    showSystem = showSystem,
    wallSort = SORTS.wall[wallSortIndex],
    wallSortReversed = wallSortReversed,
    wallColor = wallColor,
    wallResolution = RESOLUTIONS[wallResIndex].key,
    wallResolutionMode = resMode.wall,
    wallAspect = ASPECTS[wallAspectIndex].key,
  })
end

local function visibleAlbums()
  local list = {}
  for _, album in ipairs(albums) do
    if not hiddenAlbums[album.id] then
      table.insert(list, album)
    end
  end
  return list
end

-- ── Filters ─────────────────────────────────────────────────────────────────

local function filtersActive()
  return colorFilter ~= "" or resolutionIndex ~= 1 or aspectIndex ~= 1 or libraryTypeIndex ~= LIBRARY_TYPE_DEFAULT
end

local function typeLabels()
  local labels = {}
  for _, key in ipairs(TYPES) do
    table.insert(labels, tr(`filters.type_{key}`))
  end
  return labels
end

local function hiddenAlbumIds()
  local ids = {}
  for id, isHidden in pairs(hiddenAlbums) do
    if isHidden then
      table.insert(ids, id)
    end
  end
  table.sort(ids)
  return ids
end

-- Concrete numbers for the helper; "monitor" options resolve against the
-- target monitor (or the largest one when applying to all).
local function wallFiltersActive()
  return wallColor ~= "" or wallResIndex ~= 1 or wallAspectIndex ~= 1 or wallTypeIndex ~= WALL_TYPE_DEFAULT
end

-- Filter settings and per-item results, worked out once per rebuild (renderNow
-- clears them): the count line and the grid both ask about every file.
local wallParams = nil
local wallAcceptCache = {}

local function resetWallCache()
  wallParams = nil
  wallAcceptCache = {}
end

local function currentWallParams()
  if wallParams ~= nil then
    return wallParams
  end
  local refW, refH = 0, 0
  local ref = common.referenceOutput(target)
  if ref ~= nil then
    refW, refH = common.outputPixelSize(ref)
  end
  local res = RESOLUTIONS[wallResIndex]
  local minW, minH = 0, 0
  if res.key == "monitor" then
    minW, minH = refW, refH
  elseif res.w ~= nil then
    minW, minH = res.w, res.h
  end
  local asp = ASPECTS[wallAspectIndex]
  wallParams = {
    minW = minW,
    minH = minH,
    mode = resMode.wall,
    ratio = if asp.key == "monitor" then (if refH > 0 then refW / refH else nil) else asp.ratio,
    tol = asp.tol or 0.03,
  }
  return wallParams
end

-- Same rules as the helper applies to Immich results (Filters.accepts).
local function wallAccepts(item)
  if not wallFiltersActive() then
    return true
  end
  local cached = wallAcceptCache[item]
  if cached ~= nil then
    return cached
  end
  local p = currentWallParams()
  local w, h = tonumber(item.width) or 0, tonumber(item.height) or 0
  local ok = true
  local wantType = TYPES[wallTypeIndex]
  local isVideo = item.kind == "video" -- GIFs count as images, as in Immich
  if (wantType == "images" and isVideo) or (wantType == "videos" and not isVideo) then
    ok = false
  elseif (p.minW > 0 or p.minH > 0) and (w <= 0 or h <= 0
    or (p.mode == "min" and (w < p.minW or h < p.minH))
    or (p.mode == "exact" and (w ~= p.minW or h ~= p.minH))
    or (p.mode == "max" and (w > p.minW or h > p.minH))) then
    ok = false
  elseif p.ratio ~= nil and (w <= 0 or h <= 0 or math.abs(w / h - p.ratio) > p.ratio * p.tol) then
    ok = false
  elseif wallColor ~= "" and item.colorName ~= wallColor then
    ok = false
  end
  wallAcceptCache[item] = ok
  return ok
end

local function currentFilters()
  local filters = { color = colorFilter, excludeAlbums = hiddenAlbumIds(), media = TYPES[libraryTypeIndex] }
  local ref = common.referenceOutput(target)
  local refW, refH = 0, 0
  if ref ~= nil then
    refW, refH = common.outputPixelSize(ref)
  end

  local res = RESOLUTIONS[resolutionIndex]
  if res.key == "monitor" then
    filters.minResW, filters.minResH = refW, refH
  elseif res.w ~= nil then
    filters.minResW, filters.minResH = res.w, res.h
  end
  filters.resMode = resMode.library

  local aspect = ASPECTS[aspectIndex]
  if aspect.key == "monitor" then
    if refW > 0 and refH > 0 then
      filters.aspect = refW / refH
      filters.aspectTol = aspect.tol
    end
  elseif aspect.ratio ~= nil then
    filters.aspect = aspect.ratio
    filters.aspectTol = aspect.tol
  end
  return filters
end

local function monitorLabel()
  local ref = common.referenceOutput(target)
  if ref == nil then
    return "?"
  end
  local w, h = common.outputPixelSize(ref)
  return `{w}×{h}`
end

-- ── Sorting ─────────────────────────────────────────────────────────────────

-- Colorful photos first, in rainbow (hue) order, then near-greyscale ones from
-- light to dark. Hue comes from the photo's Immich thumbhash average color.
local GREY_SATURATION = 0.12

local function colorKey(item)
  local hue = tonumber(item.hue) or -1
  local sat = tonumber(item.sat) or 0
  local lum = tonumber(item.lum) or 0
  if hue < 0 or sat < GREY_SATURATION then
    return 1, 1 - lum, 0
  end
  return 0, hue, 1 - lum
end

local function lessThan(a, b)
  local sort = SORTS[sortIndex]
  if sort == "color" then
    local a1, a2, a3 = colorKey(a.item)
    local b1, b2, b3 = colorKey(b.item)
    if a1 ~= b1 then
      return a1 < b1
    end
    if a2 ~= b2 then
      return a2 < b2
    end
    if a3 ~= b3 then
      return a3 < b3
    end
  elseif sort == "aspect" then
    local ra, rb = tonumber(a.item.ratio) or 0, tonumber(b.item.ratio) or 0
    if ra ~= rb then
      return ra > rb -- widest first
    end
  elseif sort == "resolution" then
    local pa, pb = tonumber(a.item.pixels) or 0, tonumber(b.item.pixels) or 0
    if pa ~= pb then
      return pa > pb -- largest first
    end
  end
  return a.index < b.index -- stable: keep server order for ties
end

local function displayedResults()
  if SORTS[sortIndex] == "default" and not sortReversed then
    return results
  end
  local decorated = {}
  for i, item in ipairs(results) do
    decorated[i] = { item = item, index = i }
  end
  if SORTS[sortIndex] ~= "default" then
    table.sort(decorated, lessThan)
  end
  local out = {}
  local n = #decorated
  for i = 1, n do
    out[i] = decorated[if sortReversed then n - i + 1 else i].item
  end
  return out
end

-- What a monitor shows: what this panel just applied, else Noctalia's wallpaper, or
-- the video playing there when that wallpaper is the live player's poster frame.
local function wallpaperFor(connector)
  if appliedPaths[connector] ~= nil then
    return appliedPaths[connector]
  end
  local path = noctalia.wallpaperPath(connector)
  return common.liveVideoFor(connector, path) or path
end

local function formatDuration(seconds)
  local total = math.floor((tonumber(seconds) or 0) + 0.5)
  if total >= 3600 then
    return string.format("%d:%02d:%02d", total // 3600, (total // 60) % 60, total % 60)
  end
  return string.format("%d:%02d", total // 60, total % 60)
end

-- Small play / GIF mark for tiles of live wallpapers (videos and animated GIFs).
local function liveBadge(kind)
  if kind ~= "video" and kind ~= "gif" then
    return nil
  end
  return ui.glyph({ name = if kind == "video" then "movie" else "gif", size = 14, color = "primary" })
end

-- Tile caption text: the length of a video in front of its size.
local function liveCaption(kind, duration, text)
  if kind == "video" and (tonumber(duration) or 0) > 0 then
    return if text ~= "" then `{formatDuration(duration)} · {text}` else formatDuration(duration)
  end
  return text
end

local function refreshCurrent()
  currentId = common.currentAssetId(target, wallpaperFor)
end

-- Remember what was just put on `applyTarget` (a connector or ALL_OUTPUTS).
local rememberApplied -- defined below

-- The last edit an item has for `connector` (a crop, or an upscaled copy), if any.
local function cropFor(item, connector)
  for _, crop in ipairs(item.crops or {}) do
    if crop.monitor == connector and type(crop.path) == "string" and crop.path ~= "" then
      return crop.path
    end
  end
  return nil
end

-- A single click uses the edited version: on each monitor the crop made for it, else
-- `original`. Returns false (nothing set) when a monitor needs the original and there
-- is none on disk.
local function applyWithCrops(item, original, applyTarget)
  local names = {}
  if applyTarget == nil or applyTarget == common.ALL_OUTPUTS then
    for _, output in ipairs(common.outputs()) do
      table.insert(names, output.name)
    end
  else
    names = { applyTarget }
  end
  local anyCrop = false
  for _, name in ipairs(names) do
    if cropFor(item, name) ~= nil then
      anyCrop = true
    elseif type(original) ~= "string" or original == "" then
      return false
    end
  end
  if not anyCrop then
    common.setWallpaper(original, applyTarget)
    rememberApplied(applyTarget, original, nil)
    return true
  end
  for _, name in ipairs(names) do
    local path = cropFor(item, name) or original
    common.setWallpaper(path, name)
    rememberApplied(name, path, nil)
  end
  return true
end

rememberApplied = function(applyTarget, path, info)
  if type(path) ~= "string" or path == "" then
    return
  end
  if applyTarget == nil or applyTarget == common.ALL_OUTPUTS then
    for _, output in ipairs(common.outputs()) do
      appliedPaths[output.name] = path
    end
  else
    appliedPaths[applyTarget] = path
  end
  if info ~= nil and type(info.id) == "string" then
    assetInfo[info.id] = {
      name = info.name,
      thumb = info.thumb,
      width = info.width,
      height = info.height,
      favorite = info.favorite == true,
    }
  end
end

-- ── Data ────────────────────────────────────────────────────────────────────

local function fetchPage(page, append)
  if not common.configured() or offline ~= nil then
    render()
    return
  end
  searchSeq += 1
  local seq = searchSeq
  errorMessage = ""
  if append then
    loadingMore = true
  else
    loading = true
    hiddenCount = 0
    emptyStreak = 0
  end
  render()

  common.runHelper(common.searchArgs(mode(), query, albumId, page, favoritesOnly, currentFilters()), function(data)
    if seq ~= searchSeq then
      return -- superseded by a newer search
    end
    loading = false
    loadingMore = false
    if data.error ~= nil then
      errorMessage = data.error
      if data.offline then
        offline = data.error
      end
      render()
      return
    end
    local items = data.items or {}
    if append then
      for _, item in ipairs(items) do
        table.insert(results, item)
      end
    else
      results = items
    end
    nextPage = data.nextPage
    local raw = data.rawCount or #items
    hiddenCount += math.max(0, raw - #items)
    -- A page whose photos were all filtered out (portrait, too small): keep going,
    -- but not forever on a large album of portrait shots.
    if #items == 0 and raw > 0 then
      emptyStreak += 1
      if nextPage ~= nil and emptyStreak < MAX_EMPTY_PAGES then
        fetchPage(nextPage, true)
        return
      end
    else
      emptyStreak = 0
    end
    render()
  end)
end

local function runSearch()
  if not common.configured() then
    render()
    return
  end
  if modeNeedsQuery() and noctalia.string.trim(query) == "" then
    errorMessage = tr("errors.need_query")
    render()
    return
  end
  if mode() == "album" and albumId == "" then
    errorMessage = tr("errors.need_album")
    render()
    return
  end
  hasSearched = true
  results = {}
  nextPage = nil
  resultsHiddenKey = table.concat(hiddenAlbumIds(), ",")
  persist()
  fetchPage(1, false)
end

local function loadMore()
  if nextPage == nil or loading or loadingMore then
    return
  end
  fetchPage(nextPage, true)
end

local function loadAlbums()
  if albumsLoading or not common.configured() or offline ~= nil then
    return
  end
  albumsLoading = true
  render()
  common.runHelper({ "albums" }, function(data)
    albumsLoading = false
    if data.error ~= nil then
      errorMessage = data.error
      if data.offline then
        offline = data.error
      end
    else
      albums = data.albums or {}
    end
    render()
  end)
end

local function checkConnection(notify, onDone)
  if checkingConnection then
    return
  end
  checkingConnection = true
  render()
  common.testConnection(notify, function(ok, text, isOffline, data)
    checkingConnection = false
    local serverVersion = if ok and data ~= nil and type(data.version) == "string" then data.version else nil
    connection = { ok = ok, text = text, checkedAt = os.time(), serverVersion = serverVersion }
    if ok then
      offline = nil
    elseif isOffline then
      offline = text
    end
    if onDone then
      onDone(ok)
    end
    render()
  end)
end

-- Full-screen preview (preview.luau). The photo is published in shared state; the
-- layer zooms in from the thumbnail while the full-resolution file downloads.
local function targetLabel()
  if target == common.ALL_OUTPUTS then
    return tr("all_monitors")
  end
  return target
end

-- Real pixel sizes for the preview's "On monitor" view.
local function monitorSizes()
  local list = {}
  for _, output in ipairs(common.outputs()) do
    local w, h = common.outputPixelSize(output)
    table.insert(list, { name = output.name, width = w, height = h })
  end
  return list
end

local revealId = nil -- tile to scroll back to when the panel reopens after a preview
local wallLimit = WALL_PAGE -- My wallpapers tiles shown; grows as the grid scrolls
local wallHasMore = false -- set by the grid builders: tiles left past wallLimit

local function openPreview(item)
  revealId = item.id or item.key
  if item.localPath == nil and type(downloadedIds[item.id]) == "string" then
    -- Already downloaded (library tile): preview and apply the local file.
    item = table.clone(item)
    item.localPath = downloadedIds[item.id]
    item.crops = localById[item.id] and localById[item.id].crops
  end
  -- Videos / GIFs: shown by their thumbnail (no image to decode, no crop editor).
  local kind = item.kind
  if kind == nil or kind == "" then
    kind = common.liveKind(item.localPath)
  end
  local isLive = kind == "video" or kind == "gif"
  local favorite = item.favorite == true
  if item.fromDownloaded then
    favorite = nil -- Downloaded / My wallpapers: no Immich heart in the preview
  end
  local entry = {
    id = item.id,
    name = item.name,
    width = item.width or 0,
    height = item.height or 0,
    thumb = item.thumb,
    favorite = favorite,
    localPath = item.localPath,
    duration = item.duration,
    downloaded = item.localPath ~= nil or downloadedIds[item.id] ~= nil,
    path = if isLive then nil else item.localPath, -- a downloaded file is already full size
    kind = if isLive then kind else nil,
    key = item.key,
    cropDir = item.cropDir,
    cropStem = item.cropStem,
    crops = item.crops,
    target = target,
    targetLabel = targetLabel(),
    reopenPanel = true,
    viewMode = if item.startEditing then "monitor" else "photo", -- the preview button always shows the whole photo
    startEditing = item.startEditing == true and not isLive,
    startVideoEditing = item.startEditing == true and isLive,
    monitors = monitorSizes(),
  }
  noctalia.state.set("preview", entry)
  noctalia.layer.show("preview")
  -- An open attached panel swallows the first click outside it, which would make the
  -- preview need two clicks to close. Step aside; the preview reopens the panel.
  panel.close()
  if item.localPath ~= nil or isLive then
    return
  end
  common.fetchFull(item.id, function(data)
    local current = noctalia.state.get("preview")
    if current == nil or current.id ~= item.id then
      return -- closed or replaced meanwhile
    end
    local updated = table.clone(current)
    if data.error ~= nil then
      updated.error = data.error
    else
      updated.path = data.path
    end
    noctalia.state.set("preview", updated)
  end)
end

-- Sets `favorite` on every loaded copy of the asset (a photo can only appear once,
-- but be defensive about appended pages).
local function markFavorite(assetId, favorite)
  for _, item in ipairs(results) do
    if item.id == assetId then
      item.favorite = favorite
    end
  end
  if assetInfo[assetId] ~= nil then
    assetInfo[assetId].favorite = favorite
  end
end

-- Heart button: toggles the favorite in Immich. The tile updates right away and
-- reverts if the request fails. With "Favorites only" on, an unfavorited photo stays
-- in the grid until the next search, so a misclick is easy to undo.
local function toggleFavorite(item)
  if favoriting[item.id] then
    return
  end
  pendingUnfav = nil
  local want = not item.favorite
  favoriting[item.id] = true
  markFavorite(item.id, want)
  render()
  common.setFavorite(item.id, want, function(_ok, favorite)
    favoriting[item.id] = nil
    markFavorite(item.id, favorite)
    render()
  end)
end

-- Heart click: favoriting is immediate, unfavoriting asks first (inline ✓ / ✗).
local function onHeart(item)
  if item.favorite then
    pendingUnfav = item.id
    render()
    return
  end
  toggleFavorite(item)
end

local function cancelUnfav()
  pendingUnfav = nil
  render()
end

-- The heart, or the "Unfavorite? ✓ ✗" confirmation while it is pending.
-- `item` needs id and favorite.
local function heartNodes(item, keyPrefix)
  if pendingUnfav == item.id then
    return {
      ui.label({ text = tr("favorite.confirm_short"), fontSize = 11, color = "error", maxLines = 1 }),
      ui.button({
        key = `{keyPrefix}-yes-{item.id}`,
        glyph = "check",
        glyphSize = 13,
        width = 22,
        height = 22,
        variant = "destructive",
        tooltip = tr("favorite.confirm_yes"),
        onClick = function()
          toggleFavorite(item)
        end,
      }),
      ui.button({
        key = `{keyPrefix}-no-{item.id}`,
        glyph = "x",
        glyphSize = 13,
        width = 22,
        height = 22,
        variant = "ghost",
        tooltip = tr("favorite.confirm_no"),
        onClick = cancelUnfav,
      }),
    }
  end
  return {
    ui.button({
      key = `{keyPrefix}-{item.id}`,
      glyph = if item.favorite then "heart-filled" else "heart",
      glyphSize = 13,
      width = 22,
      height = 22,
      variant = "ghost",
      selected = item.favorite == true,
      enabled = not favoriting[item.id],
      tooltip = if item.favorite then tr("favorite.remove") else tr("favorite.add"),
      onClick = function()
        onHeart(item)
      end,
    }),
  }
end

-- Single click = set as wallpaper, double click = open the crop editor. The UI has
-- no double-click event, so a click waits DOUBLE_CLICK_MS for a second one on the
-- same photo before applying (driven by onFrameTick).
local DOUBLE_CLICK_MS = 320
local pendingClick = nil -- { key, at, single }

local function nowMs()
  return if noctalia.nowMs ~= nil then noctalia.nowMs() else os.clock() * 1000
end

local function photoClick(key, single, double)
  local now = nowMs()
  if pendingClick ~= nil and pendingClick.key == key and now - pendingClick.at <= DOUBLE_CLICK_MS then
    pendingClick = nil
    double()
    return
  end
  if pendingClick ~= nil then
    pendingClick.single() -- a click on another photo: finish the previous one now
  end
  pendingClick = { key = key, at = now, single = single }
  panel.setNeedsFrameTick(true)
end

local function applyResult(item)
  if applying[item.id] then
    return
  end
  local downloaded = localById[item.id]
  if downloaded ~= nil and #(downloaded.crops or {}) > 0 and applyWithCrops(downloaded, downloaded.path, target) then
    -- Downloaded and cropped before: the crops, like in My wallpapers.
    refreshCurrent()
    render()
    if noctalia.getConfig("close_on_apply") == true then
      panel.close()
    end
    return
  end
  applying[item.id] = true
  render()
  local applyTarget = target
  local meta = { name = item.name, thumb = item.thumb, kind = item.kind, width = item.width, height = item.height }
  common.applyAsset(item.id, applyTarget, function(ok, _err, path)
    applying[item.id] = nil
    if ok then
      rememberApplied(applyTarget, path, item)
    end
    refreshCurrent()
    -- The wallpaper path may not be updated synchronously; trust the request.
    if ok and applyTarget == target then
      currentId = item.id
    end
    render()
    if ok and noctalia.getConfig("close_on_apply") == true then
      panel.close()
    end
  end, nil, meta)
end

-- ── View helpers ────────────────────────────────────────────────────────────

local function modeLabels()
  local labels = {}
  for _, m in ipairs(MODES) do
    table.insert(labels, tr(`modes.{m}`))
  end
  return labels
end

local function sortLabels()
  local labels = {}
  for _, key in ipairs(SORTS) do
    table.insert(labels, tr(`sort.options.{key}`))
  end
  return labels
end

local function targetOptions()
  local keys = { common.ALL_OUTPUTS }
  local labels = { tr("all_monitors") }
  for _, output in ipairs(common.outputs()) do
    table.insert(keys, output.name)
    local w, h = common.outputPixelSize(output)
    table.insert(labels, `{output.name}  ({w}×{h})`)
  end
  return keys, labels
end

local function albumOptions()
  local labels = {}
  local selected = -1
  for i, album in ipairs(visibleAlbums()) do
    table.insert(labels, `{album.name}  ({album.count})`)
    if album.id == albumId then
      selected = i - 1
    end
  end
  return labels, selected
end

local function statusText()
  if not common.configured() then
    return tr("status.unconfigured"), "on_surface_variant"
  end
  if checkingConnection then
    return tr("status.connecting"), "on_surface_variant"
  end
  if connection == nil then
    return "", "on_surface_variant"
  end
  return connection.text or "", if connection.ok then "on_surface_variant" else "error"
end

local function tileSize()
  local gridWidth = PANEL_WIDTH - PANEL_PADDING
  local width = math.floor((gridWidth - COLUMN_GAP * (COLUMNS - 1)) / COLUMNS)
  return width, math.floor(width * 9 / 16)
end

local loadLocal -- defined below (the Downloaded list); the Download button refreshes it

-- Download button (library): saves the photo / video to the download folder without
-- setting it, like applying would.
local function downloadItem(item)
  if downloading[item.id] or downloadedIds[item.id] ~= nil then
    return
  end
  downloading[item.id] = true
  render()
  common.downloadAsset(item.id, function(data)
    downloading[item.id] = nil
    if data.error ~= nil then
      if not data.notified and not data.cancelled then
        noctalia.notifyError(tr("title"), tr("download.failed", { error = data.error }))
      end
    else
      downloadedIds[item.id] = data.path or true
      loadLocal() -- My wallpapers lists it now
    end
    render()
  end, { name = item.name, thumb = item.thumb, kind = item.kind, width = item.width, height = item.height, notifyDone = true })
end

local function tile(item)
  local width, height = tileSize()
  local busy = applying[item.id] == true
  local isCurrent = currentId == item.id
  local border = if isCurrent then "primary" else "outline_variant"
  local borderWidth = if isCurrent then 3 else 1
  local onClick = function()
    photoClick(`lib-{item.id}`, function()
      applyResult(item)
    end, function()
      local entry = table.clone(item)
      entry.startEditing = true -- photos: crop editor; videos / GIFs: video editor
      openPreview(entry)
    end)
  end
  local dims = if (item.width or 0) > 0 then `{item.width} × {item.height}` else ""
  local tooltip = if dims ~= "" then `{item.name}\n{dims}` else item.name

  local image
  if type(item.thumb) == "string" and item.thumb ~= "" then
    image = ui.image({
      width = width,
      height = height,
      path = item.thumb,
      fit = "cover",
      radius = TILE_RADIUS,
      border = border,
      borderWidth = borderWidth,
      opacity = if busy then 0.45 else 1,
      tooltip = tooltip,
      onClick = onClick,
    })
  else
    image = ui.box({
      width = width,
      height = height,
      fill = "surface_container",
      radius = TILE_RADIUS,
      border = border,
      borderWidth = borderWidth,
      tooltip = tooltip,
      onClick = onClick,
    })
  end

  local caption
  local captionColor = "on_surface_variant"
  local progress = common.progressText(item.id) -- also downloads started from the preview
  if progress ~= nil then
    caption = progress -- "12.3 / 50.0 MB" while it downloads
    captionColor = "primary"
  elseif busy then
    caption = tr("applying")
    captionColor = "primary"
  elseif isCurrent then
    caption = tr("current")
    captionColor = "primary"
  else
    caption = liveCaption(item.kind, item.duration, if dims ~= "" then dims else item.name)
  end

  local captionRow = {}
  -- Favorite toggle (synced to Immich).
  local confirming = pendingUnfav == item.id
  for _, node in ipairs(heartNodes(item, "fav")) do
    table.insert(captionRow, node)
  end
  if confirming then
    -- Only the confirmation fits under the tile.
    return ui.column({ key = item.id, gap = 4, flexGrow = 1, align = "center" }, {
      image,
      ui.row({ gap = 5, align = "center" }, captionRow),
    })
  end
  -- Average color swatch, handy when sorting by color.
  if type(item.color) == "string" and item.color ~= "" then
    table.insert(captionRow, ui.box({ width = 10, height = 10, radius = 5, fill = item.color, border = "outline_variant", borderWidth = 1 }))
  end
  local badge = liveBadge(item.kind)
  if badge ~= nil then
    table.insert(captionRow, badge)
  end
  table.insert(captionRow, ui.label({
    text = caption,
    fontSize = 11,
    color = captionColor,
    maxLines = 1,
    maxWidth = width - 122,
  }))
  local isDownloaded = downloadedIds[item.id] ~= nil
  local isDownloading = downloading[item.id] == true
  table.insert(captionRow, ui.button({
    key = `download-{item.id}`,
    glyph = if isDownloaded then "circle-check" elseif isDownloading then "loader-2" else "download",
    glyphSize = 13,
    width = 22,
    height = 22,
    variant = "ghost",
    enabled = not isDownloaded and not isDownloading,
    tooltip = tr(if isDownloaded then "download.done" elseif isDownloading then "download.busy" else "download.tooltip"),
    onClick = function()
      downloadItem(item)
    end,
  }))
  -- Image nodes cannot take right clicks, so the preview has its own small button
  -- (left or right click).
  local preview = function()
    openPreview(item)
  end
  table.insert(captionRow, ui.button({
    key = `preview-{item.id}`,
    glyph = "arrows-maximize",
    glyphSize = 13,
    width = 22,
    height = 22,
    variant = "ghost",
    tooltip = tr("preview.open"),
    onClick = preview,
    onRightClick = preview,
  }))

  return ui.column({ key = item.id, gap = 4, flexGrow = 1, align = "center" }, {
    image,
    ui.row({ gap = 5, align = "center" }, captionRow),
  })
end

-- ── Now showing ─────────────────────────────────────────────────────────────

local function baseName(path)
  return string.match(path, "([^/]+)$") or path
end

-- Thumbnail + display name for a wallpaper path. Immich photos use the small cached
-- thumbnail (fetched once via the helper if missing); other files are shown as is.
local function wallpaperView(path)
  if type(path) ~= "string" or path == "" then
    return nil, tr("now_showing.none")
  end
  local id = common.assetIdFromPath(path)
  if id == nil then
    if common.liveKind(path) ~= nil then
      -- A video file is no image: show the poster frame the player was started with, as
      -- its small copy (a full-size poster here crowds the grid thumbnails out of
      -- Noctalia's texture cache).
      for _, entry in pairs(common.liveState()) do
        if entry.video == path then
          local small = if type(entry.thumb) == "string" and entry.thumb ~= "" then entry.thumb else entry.poster
          return small, baseName(path)
        end
      end
      -- Just applied (the player is still starting): the tile's own thumbnail.
      for _, list in ipairs({ myItems, localItems }) do
        for _, item in ipairs(list) do
          if item.path == path and type(item.thumb) == "string" and item.thumb ~= "" then
            return item.thumb, baseName(path)
          end
        end
      end
      return nil, baseName(path)
    end
    return path, baseName(path)
  end
  local info = assetInfo[id]
  if info == nil and not infoRequested[id] and common.configured() and offline == nil then
    infoRequested[id] = true -- once per panel session, even on failure (no retry loop)
    common.runHelper({ "info", "--id", id }, function(data)
      if data.error == nil then
        assetInfo[id] = { name = data.name, thumb = data.thumb, width = data.width, height = data.height, favorite = data.favorite == true }
      elseif data.offline then
        offline = data.error
      end
      render()
    end)
  end
  local thumb = info and info.thumb
  if type(thumb) ~= "string" or thumb == "" then
    local base = common.cacheDir() .. "/thumbs/" .. id
    for _, ext in ipairs({ ".webp", ".jpg", ".png" }) do
      if noctalia.fileExists(base .. ext) then
        thumb = base .. ext
        break
      end
    end
  end
  local name = info and info.name
  if type(name) ~= "string" or name == "" then
    name = tr("now_showing.immich_photo")
  end
  return thumb, name, id
end

-- The system wallpaper a file is, or was cropped / upscaled from (.crops/<stem>_crop-…,
-- .upscaled/<stem>_upscayl-…); nil if none.
local function derivedStem(rest, marker)
  -- Shortest stem first, then longest, in case a file name itself contains the marker.
  local short = string.match(rest, "^(.-)" .. marker)
  if short ~= nil and myByStem[short] ~= nil then
    return myByStem[short]
  end
  local long = string.match(rest, "^(.*)" .. marker)
  return if long ~= nil then myByStem[long] else nil
end

local function systemWallpaperFor(current)
  if myByPath[current] then
    return current
  end
  local dir = common.myDir()
  local upscaled = dir .. "/.upscaled/"
  for _, edited in ipairs({ dir .. "/.edited/", dir .. "/.crops/" }) do
    if string.sub(current, 1, #edited) == edited then
      local rest = string.sub(current, #edited + 1)
      return derivedStem(rest, "_crop%-") or derivedStem(rest, "_up%-")
    end
  end
  if string.sub(current, 1, #upscaled) == upscaled then
    return derivedStem(string.sub(current, #upscaled + 1), "_upscayl%-")
  end
  return nil
end

local function monitorCard(output)
  local w, h = common.outputPixelSize(output)
  local ratio = if w > 0 and h > 0 then w / h else 16 / 9
  local thumbW = math.floor(STRIP_THUMB_H * math.min(ratio, 3.6) + 0.5)
  local selected = target == output.name
  local current = wallpaperFor(output.name)
  local thumb, name, assetId = wallpaperView(current)
  -- Star key: the Immich id, or the system wallpaper this file is (or was cropped /
  -- upscaled from).
  local starKey = assetId
  if starKey == nil and type(current) == "string" then
    starKey = systemWallpaperFor(current)
  end

  local image
  if type(thumb) == "string" and thumb ~= "" then
    image = ui.image({ key = `now-img-{output.name}`, width = thumbW, height = STRIP_THUMB_H, path = thumb, fit = "cover", radius = 8 })
  else
    image = ui.box({ key = `now-img-{output.name}`, width = thumbW, height = STRIP_THUMB_H, radius = 8, fill = "on_surface/0.08" })
  end

  return ui.row({
    key = `now-{output.name}`,
    gap = 12,
    align = "center",
    flexGrow = 1,
    padding = 8,
    radius = 12,
    fill = "surface_container",
    border = if selected then "primary" else "outline_variant",
    borderWidth = if selected then 2 else 1,
    tooltip = tr("now_showing.select", { monitor = output.name }),
    onClick = function()
      onTargetChanged(nil, nil, output.name)
    end,
  }, {
    image,
    ui.column({ gap = 2, flexGrow = 1 }, {
      ui.row({ gap = 6, align = "center" }, {
        ui.glyph({ name = "device-desktop", size = 14, color = if selected then "primary" else "on_surface_variant" }),
        ui.label({ text = output.name, fontSize = 13, fontWeight = "semibold", color = if selected then "primary" else "on_surface", maxLines = 1 }),
      }),
      ui.label({ text = `{w} × {h}`, fontSize = 12, color = "on_surface_variant" }),
      ui.label({ text = name, fontSize = 11, color = "on_surface_variant", maxLines = 1, maxWidth = 260 }),
    }),
    -- Star = Downloaded favorite (plugin only, never changes Immich).
    ui.button({
      key = `now-star-{output.name}`,
      visible = starKey ~= nil,
      glyph = if starKey ~= nil and localStars[starKey] then "star-filled" else "star",
      variant = if starKey ~= nil and localStars[starKey] then "secondary" else "ghost",
      selected = starKey ~= nil and localStars[starKey] == true,
      controlSize = "sm",
      tooltip = if starKey ~= nil and localStars[starKey] then tr("downloaded.unstar") else tr("downloaded.star"),
      onClick = function()
        if starKey == nil then
          return
        end
        localStars[starKey] = if localStars[starKey] then nil else true
        saveLocalStars()
        render()
      end,
    }),
  })
end

local function nowShowing()
  local cards = {}
  for _, output in ipairs(common.outputs()) do
    table.insert(cards, monitorCard(output))
  end
  if #cards == 0 then
    return ui.spacer({ visible = false })
  end
  return ui.row({ key = "now-showing", gap = 12, align = "stretch" }, cards)
end

-- Animated loading indicator. The UI can't rotate a glyph, so the helper draws
-- loader-2 in the theme colour at 12 angles and render() steps through them while
-- a spinner is on screen (onFrameTick). Falls back to the static glyph.
local SPINNER_FRAME_MS = 100
local SPINNER_MAX_RENDER_MS = 12 -- slower rebuilds than this: show the still icon instead
local spinnerFrames = nil -- list of PNG paths
local spinnerRequested = false
local spinnerIndex = 1
local spinnerElapsed = 0
local spinnerShown = false -- set while building the tree; drives the frame tick

local function spinner(size)
  if spinnerFrames == nil and not spinnerRequested then
    spinnerRequested = true -- once per panel session, even on failure
    local color = noctalia.getColor("on_surface_variant")
    if type(color) == "string" and string.match(color, "^#%x%x%x%x%x%x$") then
      common.runHelper({ "spinner", "--color", color, "--size", "96" }, function(data)
        if data.error == nil and type(data.frames) == "table" and #data.frames > 0 then
          spinnerFrames = data.frames
          render()
        end
      end)
    end
  end
  if spinnerFrames == nil or renderSlow then
    return ui.glyph({ name = "loader-2", size = size, color = "on_surface_variant" })
  end
  spinnerShown = true
  return ui.image({
    path = spinnerFrames[((spinnerIndex - 1) % #spinnerFrames) + 1],
    width = size,
    height = size,
    fit = "contain",
  })
end

local function message(text, color, glyph)
  return ui.column({ gap = 12, align = "center", paddingV = 60 }, {
    if glyph == "loader-2" then spinner(40) else ui.glyph({ name = glyph, size = 40, color = color }),
    ui.label({ text = text, color = color, textAlign = "center", maxWidth = 560 }),
  })
end

-- ── Downloaded tab ──────────────────────────────────────────────────────────

loadLocal = function()
  localSeq += 1
  local seq = localSeq
  localLoading = true
  render()
  common.runHelper({ "local", "--dir", common.downloadDir() }, function(data)
    if seq ~= localSeq then
      return
    end
    localLoading = false
    if data.error ~= nil then
      localError = data.error
    else
      localError = ""
      localItems = data.items or {}
      localBytes = data.bytes or 0
      downloadedIds = {}
      localById = {}
      for _, item in ipairs(localItems) do
        localById[item.id] = item
        if item.path ~= nil and item.path ~= "" then
          downloadedIds[item.id] = item.path
        end
      end
      -- Original names and favorite state from Immich, for ids not known yet.
      local missing, seen = {}, {}
      for _, item in ipairs(localItems) do
        if assetInfo[item.id] == nil and not seen[item.id] then
          seen[item.id] = true
          table.insert(missing, item.id)
        end
      end
      if #missing > 0 and common.configured() and offline == nil then
        common.runHelper({ "infos", "--ids", table.concat(missing, ",") }, function(res)
          if res.offline then
            offline = res.error
          end
          for _, info in ipairs(res.items or {}) do
            if assetInfo[info.id] == nil then
              assetInfo[info.id] = { name = info.name, width = info.width, height = info.height, favorite = info.favorite == true }
            else
              assetInfo[info.id].favorite = info.favorite == true
            end
          end
          render()
        end)
      end
    end
    render()
  end)
end

-- Connectors currently showing each Immich photo (its original or a crop of it),
-- worked out once per rebuild (renderNow clears it) instead of once per tile.
local showingByAsset = nil
local NO_MONITORS = table.freeze({})

local function monitorsShowing(assetId)
  if showingByAsset == nil then
    showingByAsset = {}
    for _, output in ipairs(common.outputs()) do
      local id = common.assetIdFromPath(wallpaperFor(output.name))
      if id ~= nil then
        showingByAsset[id] = showingByAsset[id] or {}
        table.insert(showingByAsset[id], output.name)
      end
    end
  end
  return showingByAsset[assetId] or NO_MONITORS
end

local function humanSize(bytes)
  if bytes >= 1024 * 1024 * 1024 then
    return string.format("%.1f GB", bytes / 1024 / 1024 / 1024)
  elseif bytes >= 1024 * 1024 then
    return string.format("%.1f MB", bytes / 1024 / 1024)
  end
  return string.format("%d KB", math.floor(bytes / 1024 + 0.5))
end

local function localName(item)
  local info = assetInfo[item.id]
  if info ~= nil and type(info.name) == "string" and info.name ~= "" then
    return info.name
  end
  return if item.file ~= "" then item.file else tr("now_showing.immich_photo")
end

-- Width/height of the original: from the file, or from Immich when only crops are on disk.
local function localSize(item)
  if (item.width or 0) > 0 then
    return item.width, item.height
  end
  local info = assetInfo[item.id]
  if info ~= nil then
    return info.width or 0, info.height or 0
  end
  return 0, 0
end

-- Always the original photo: the file on disk, or a fresh download if only crops remain.
local function applyLocal(item)
  local applyTarget = target
  local function done()
    refreshCurrent()
    render()
    if noctalia.getConfig("close_on_apply") == true then
      panel.close()
    end
  end
  if applyWithCrops(item, item.path, applyTarget) then
    done()
    return
  end
  -- Only crops are left and a monitor needs the original: download it again.
  applying[item.id] = true
  render()
  common.downloadAsset(item.id, function(data)
    applying[item.id] = nil
    if data.error ~= nil then
      if not data.notified and not data.cancelled then
        noctalia.notifyError(tr("title"), tr("errors.apply_failed", { error = data.error }))
      end
    else
      applyWithCrops(item, data.path, applyTarget)
      loadLocal() -- the original is on disk again
    end
    done()
  end)
end

local function deleteLocal(item)
  pendingDelete = nil
  if localStars[item.id] then
    localStars[item.id] = nil
    saveLocalStars()
  end
  common.runHelper({ "delete", "--dir", common.downloadDir(), "--id", item.id }, function(data)
    if data.error ~= nil then
      noctalia.notifyError(tr("title"), tr("downloaded.delete_failed", { error = data.error }))
    end
    loadLocal()
  end)
end

local function localTile(item)
  local width, height = tileSize()
  local showing = monitorsShowing(item.id)
  local inUse = #showing > 0
  local busy = applying[item.id] == true
  local name = localName(item)
  local w, h = localSize(item)
  local dims = if w > 0 then `{w} × {h}` else ""
  local tooltip = table.concat({ name, dims, humanSize(item.bytes or 0) }, "\n")
  local function openLocalPreview(startEditing)
    openPreview({
      id = item.id,
      name = name,
      width = w,
      height = h,
      thumb = item.thumb,
      favorite = nil, -- no Immich heart from the Downloaded tab (avoids accidental changes)
      localPath = if item.path ~= "" then item.path else nil,
      fromDownloaded = true,
      crops = item.crops,
      startEditing = startEditing,
    })
  end
  local onClick = function()
    photoClick(`dl-{item.id}`, function()
      applyLocal(item)
    end, function()
      openLocalPreview(true)
    end)
  end
  local image
  if type(item.thumb) == "string" and item.thumb ~= "" then
    image = ui.image({
      width = width,
      height = height,
      path = item.thumb,
      fit = "cover",
      radius = TILE_RADIUS,
      border = if inUse then "primary" else "outline_variant",
      borderWidth = if inUse then 3 else 1,
      opacity = if busy then 0.45 else 1,
      tooltip = tooltip,
      onClick = onClick,
    })
  else
    image = ui.box({ width = width, height = height, radius = TILE_RADIUS, fill = "surface_container", tooltip = tooltip, onClick = onClick })
  end

  local caption = {}
  if pendingDelete == item.id then
    table.insert(caption, ui.label({ text = tr("downloaded.confirm_delete"), fontSize = 11, color = "error" }))
    table.insert(caption, ui.button({ key = `del-yes-{item.id}`, glyph = "check", glyphSize = 13, width = 22, height = 22, variant = "destructive", tooltip = tr("downloaded.delete"), onClick = function()
      deleteLocal(item)
    end }))
    table.insert(caption, ui.button({ key = `del-no-{item.id}`, glyph = "x", glyphSize = 13, width = 22, height = 22, variant = "ghost", tooltip = tr("favorite.confirm_no"), onClick = function()
      pendingDelete = nil
      render()
    end }))
  else
    -- No Immich heart here: the star is this tab's own favorite.
    local starred = localStars[item.id] == true
    table.insert(caption, ui.button({
      key = `lstar-{item.id}`,
      glyph = if starred then "star-filled" else "star",
      glyphSize = 13,
      width = 22,
      height = 22,
      variant = if starred then "secondary" else "ghost",
      selected = starred,
      tooltip = if starred then tr("downloaded.unstar") else tr("downloaded.star"),
      onClick = function()
        localStars[item.id] = if starred then nil else true
        saveLocalStars()
        render()
      end,
    }))
    local text = if dims ~= "" then dims else name
    local color = "on_surface_variant"
    if busy then
      text, color = tr("applying"), "primary"
    elseif inUse then
      text, color = tr("downloaded.on", { monitors = table.concat(showing, ", ") }), "primary"
    end
    local badge = liveBadge(item.kind)
    if badge ~= nil then
      table.insert(caption, badge)
    end
    table.insert(caption, ui.label({ text = text, fontSize = 11, color = color, maxLines = 1, maxWidth = width - 105 }))
    local preview = function()
      openLocalPreview(false)
    end
    table.insert(caption, ui.button({ key = `lprev-{item.id}`, glyph = "arrows-maximize", glyphSize = 13, width = 22, height = 22, variant = "ghost", tooltip = tr("preview.open"), onClick = preview, onRightClick = preview }))
    table.insert(caption, ui.button({
      key = `ldel-{item.id}`,
      glyph = "trash",
      glyphSize = 13,
      width = 22,
      height = 22,
      variant = "ghost",
      enabled = not inUse,
      tooltip = if inUse then tr("downloaded.in_use") else tr("downloaded.delete"),
      onClick = function()
        pendingDelete = item.id
        render()
      end,
    }))
  end
  return ui.column({ key = item.id, gap = 4, flexGrow = 1, align = "center" }, {
    image,
    ui.row({ gap = 5, align = "center" }, caption),
  })
end

local mixedGrid -- defined with the My wallpapers grids below

-- Up to wallLimit tiles (more if needed to reach the tile being revealed), then a
-- "Show more" row when some are left.
local function wallPage(count, revealIndex)
  local limit = wallLimit
  if revealIndex ~= nil and revealIndex > limit then
    limit = (math.floor((revealIndex - 1) / WALL_PAGE) + 1) * WALL_PAGE
    wallLimit = limit
  end
  wallHasMore = count > limit
  return math.min(count, limit)
end

local function wallMoreRow(count, shown)
  if shown >= count then
    return nil
  end
  return ui.row({ gap = 8, align = "center", justify = "center" }, {
    ui.button({
      key = "wall-more",
      text = `{tr("load_more")} ({count - shown})`,
      glyph = "chevron-down",
      variant = "outline",
      onClick = function()
        wallLimit += WALL_PAGE
        render()
      end,
    }),
  })
end

local function onWallScroll(offset, maxOffset)
  local o = tonumber(offset) or 0
  local m = tonumber(maxOffset) or 0
  if wallHasMore and m > 0 and m - o < LOAD_MORE_THRESHOLD then
    wallHasMore = false -- one page per approach to the bottom
    wallLimit += WALL_PAGE
    render()
  end
end

local function localGrid()
  if localLoading and #localItems == 0 then
    return message(tr("downloaded.loading"), "on_surface_variant", "loader-2")
  end
  if localError ~= "" then
    return message(localError, "error", "alert-triangle")
  end
  if #localItems == 0 and #common.listedDownloads() == 0 then
    return message(tr("downloaded.empty"), "on_surface_variant", "folder-open")
  end
  return mixedGrid(false, false)
end

-- ── My wallpapers tab ───────────────────────────────────────────────────────

local function myCropDir()
  return common.myDir() .. "/.edited"
end


local function loadMine()
  mySeq += 1
  local seq = mySeq
  myLoading = true
  render()
  common.runHelper({ "mine", "--dir", common.myDir(), "--exclude", common.downloadDir() }, function(data)
    if seq ~= mySeq then
      return
    end
    myLoading = false
    if data.error ~= nil then
      myError = data.error
    else
      myError = ""
      myItems = data.items or {}
      myByPath, myByStem = {}, {}
      for _, item in ipairs(myItems) do
        if type(item.path) == "string" then
          myByPath[item.path] = true
          local stem = stemOf(item.path)
          if myByStem[stem] == nil then
            myByStem[stem] = item.path
          end
        end
      end
      myBytes = data.bytes or 0
    end
    render()
  end)
end

-- Which connectors show each of the user's files (directly, or a crop / upscaled
-- copy of it made in the preview). Built once per render, not once per tile.
local function showingIndex()
  local dir = common.myDir()
  local derived = { `{dir}/.edited/`, `{dir}/.crops/`, `{dir}/.upscaled/` }
  local byPath, byStem = {}, {}
  for _, output in ipairs(common.outputs()) do
    local current = wallpaperFor(output.name)
    if type(current) == "string" then
      byPath[current] = byPath[current] or {}
      table.insert(byPath[current], output.name)
      for _, prefix in ipairs(derived) do
        if string.sub(current, 1, #prefix) == prefix then
          local file = string.sub(current, #prefix + 1)
          local stem = string.match(file, "^(.*)_crop%-")
            or string.match(file, "^(.*)_up%-")
            or string.match(file, "^(.*)_upscayl%-")
          if stem ~= nil then
            byStem[stem] = byStem[stem] or {}
            table.insert(byStem[stem], output.name)
          end
        end
      end
    end
  end
  return { byPath = byPath, byStem = byStem }
end

local function monitorsShowingFile(index, path)
  return index.byPath[path] or index.byStem[stemOf(path)] or {}
end

local function applyMine(item)
  applyWithCrops(item, item.path, target) -- the monitor's crop, if one was made
  refreshCurrent()
  render()
  if noctalia.getConfig("close_on_apply") == true then
    panel.close()
  end
end

local function openMinePreview(item, startEditing)
  openPreview({
    key = item.path,
    name = item.file,
    width = item.width,
    height = item.height,
    thumb = item.thumb,
    localPath = item.path,
    fromDownloaded = true, -- no Immich favorite: the preview hides the heart
    cropDir = myCropDir(),
    cropStem = stemOf(item.path),
    crops = item.crops,
    startEditing = startEditing,
  })
end

local function trashMine(item)
  pendingTrash = nil
  if localStars[item.path] then
    localStars[item.path] = nil
    saveLocalStars()
  end
  common.runHelper({ "trash", "--dir", common.myDir(), "--path", item.path }, function(data)
    if data.error ~= nil then
      noctalia.notifyError(tr("title"), tr("mine.trash_failed", { error = data.error }))
    end
    loadMine()
  end)
end

-- Opens a file chooser (zenity / kdialog / yad) and copies the picked images into
-- the folder. The panel steps aside so the dialog isn't hidden behind it, then
-- comes back with the new images at the top.
local function importImages()
  -- The background service runs the chooser: this panel's script is unloaded once
  -- it closes (it steps aside so the dialog isn't hidden behind it), and the
  -- service reopens it on the My wallpapers tab with the new images at the top.
  tab = "downloaded"
  showSystem = true
  persist()
  noctalia.state.set("importRequest", { dir = common.myDir(), at = nowMs() })
  panel.close()
end

local function myTile(item, index)
  local width, height = tileSize()
  local showing = monitorsShowingFile(index, item.path)
  local inUse = #showing > 0
  local dims = if (item.width or 0) > 0 then `{item.width} × {item.height}` else ""
  local tooltip = table.concat({ item.rel or item.file, dims, humanSize(item.bytes or 0) }, "\n")
  local onClick = function()
    photoClick(`my-{item.path}`, function()
      applyMine(item)
    end, function()
      openMinePreview(item, true)
    end)
  end
  local image
  if type(item.thumb) == "string" and item.thumb ~= "" then
    image = ui.image({
      width = width,
      height = height,
      path = item.thumb,
      fit = "cover",
      radius = TILE_RADIUS,
      border = if inUse then "primary" else "outline_variant",
      borderWidth = if inUse then 3 else 1,
      tooltip = tooltip,
      onClick = onClick,
    })
  else
    -- No thumbnail (a video without ffmpeg installed): a plain tile with its mark.
    image = ui.column({
      width = width,
      height = height,
      radius = TILE_RADIUS,
      fill = "surface_container",
      border = if inUse then "primary" else "outline_variant",
      borderWidth = if inUse then 3 else 1,
      align = "center",
      justify = "center",
      tooltip = tooltip,
      onClick = onClick,
    }, { ui.glyph({ name = if item.kind == "gif" then "gif" else "movie", size = 28, color = "on_surface_variant" }) })
  end

  local caption = {}
  if pendingTrash == item.path then
    table.insert(caption, ui.label({ text = tr("mine.confirm_trash"), fontSize = 11, color = "error" }))
    table.insert(caption, ui.button({ key = `trash-yes-{item.path}`, glyph = "check", glyphSize = 13, width = 22, height = 22, variant = "destructive", tooltip = tr("mine.trash"), onClick = function()
      trashMine(item)
    end }))
    table.insert(caption, ui.button({ key = `trash-no-{item.path}`, glyph = "x", glyphSize = 13, width = 22, height = 22, variant = "ghost", tooltip = tr("favorite.confirm_no"), onClick = function()
      pendingTrash = nil
      render()
    end }))
  else
    local starred = localStars[item.path] == true
    table.insert(caption, ui.button({
      key = `mystar-{item.path}`,
      glyph = if starred then "star-filled" else "star",
      glyphSize = 13,
      width = 22,
      height = 22,
      variant = if starred then "secondary" else "ghost",
      selected = starred,
      tooltip = if starred then tr("downloaded.unstar") else tr("downloaded.star"),
      onClick = function()
        localStars[item.path] = if starred then nil else true
        saveLocalStars()
        render()
      end,
    }))
    local text, color = item.file, "on_surface_variant"
    if inUse then
      text, color = tr("downloaded.on", { monitors = table.concat(showing, ", ") }), "primary"
    elseif dims ~= "" then
      text = dims
    end
    local badge = liveBadge(item.kind)
    if badge ~= nil then
      table.insert(caption, badge)
    end
    table.insert(caption, ui.label({ text = text, fontSize = 11, color = color, maxLines = 1, maxWidth = width - 105 }))
    local preview = function()
      openMinePreview(item, false)
    end
    table.insert(caption, ui.button({ key = `myprev-{item.path}`, glyph = "arrows-maximize", glyphSize = 13, width = 22, height = 22, variant = "ghost", tooltip = tr("preview.open"), onClick = preview, onRightClick = preview }))
    table.insert(caption, ui.button({
      key = `mytrash-{item.path}`,
      glyph = "trash",
      glyphSize = 13,
      width = 22,
      height = 22,
      variant = "ghost",
      enabled = not inUse,
      tooltip = if inUse then tr("mine.in_use") else tr("mine.trash"),
      onClick = function()
        pendingTrash = item.path
        render()
      end,
    }))
  end
  return ui.column({ key = item.path, gap = 4, flexGrow = 1, align = "center" }, {
    image,
    ui.row({ gap = 5, align = "center" }, caption),
  })
end

local function myGrid()
  if myLoading and #myItems == 0 then
    return message(tr("mine.loading"), "on_surface_variant", "loader-2")
  end
  if myError ~= "" then
    return message(myError, "error", "alert-triangle")
  end
  if #myItems == 0 then
    return ui.column({ gap = 12, align = "center", paddingV = 60 }, {
      ui.glyph({ name = "photo-plus", size = 40, color = "on_surface_variant" }),
      ui.label({ text = tr("mine.empty"), color = "on_surface_variant", textAlign = "center", maxWidth = 560 }),
      ui.button({ text = tr("mine.add"), glyph = "photo-plus", variant = "primary", onClick = importImages }),
    })
  end
  local showing = showingIndex()
  local revealIndex = nil
  if revealId ~= nil then
    for i, item in ipairs(myItems) do
      if item.path == revealId then
        revealIndex = i
        break
      end
    end
  end
  local shown = wallPage(#myItems, revealIndex)
  local rows, row = {}, {}
  for index = 1, shown do
    table.insert(row, myTile(myItems[index], showing))
    if #row == COLUMNS or index == shown then
      while #row < COLUMNS do
        table.insert(row, ui.spacer({ flexGrow = 1 }))
      end
      table.insert(rows, ui.row({ gap = COLUMN_GAP, align = "stretch" }, row))
      row = {}
    end
  end
  local more = wallMoreRow(#myItems, shown)
  if more ~= nil then
    table.insert(rows, more)
  end
  return ui.column({ gap = 12, align = "stretch" }, rows)
end

-- Both lists in one grid, newest first: every wallpaper (system toggle on), or only
-- the starred ones (Favorites).
-- My wallpapers order: the chosen sort ("favorites": starred first, newest first in each group).
-- Sort keys, computed once per entry before sorting (k1..k3: smaller sorts first).
local function wallSortKeys(entry)
  local sort = SORTS.wall[wallSortIndex]
  local item = entry.item
  if sort == "added" then
    -- When the file was downloaded / added on this computer (not the photo's date).
    entry.k1, entry.k2, entry.k3 = -(tonumber(item.added) or entry.mtime), 0, 0
  elseif sort == "applied" then
    -- Last put on a monitor (service history); never applied ones after, newest first.
    local history = noctalia.state.get("appliedHistory")
    local at = 0
    if type(history) == "table" then
      if item.id ~= nil then
        at = tonumber(history[item.id]) or 0
      end
      if type(item.path) == "string" and item.path ~= "" then
        at = math.max(at, tonumber(history[item.path]) or 0, tonumber(history["stem:" .. stemOf(item.path)]) or 0)
      end
    end
    entry.k1, entry.k2, entry.k3 = -at, 0, 0
  elseif sort == "color" then
    entry.k1, entry.k2, entry.k3 = colorKey(item)
  elseif sort == "aspect" or sort == "resolution" then
    local w, h = tonumber(item.width) or 0, tonumber(item.height) or 0
    local v = if h <= 0 then 0 elseif sort == "aspect" then w / h else w * h
    entry.k1, entry.k2, entry.k3 = -v, 0, 0 -- widest / largest first
  else
    entry.k1, entry.k2, entry.k3 = -entry.mtime, 0, 0 -- newest first
  end
end

local function wallpaperLess(a, b)
  if a.starred ~= b.starred and SORTS.wall[wallSortIndex] == "favorites" then
    if wallSortReversed then
      return b.starred
    end
    return a.starred
  end
  local x, y = a, b
  if wallSortReversed then
    x, y = b, a
  end
  if x.k1 ~= y.k1 then
    return x.k1 < y.k1
  end
  if x.k2 ~= y.k2 then
    return x.k2 < y.k2
  end
  if x.k3 ~= y.k3 then
    return x.k3 < y.k3
  end
  if a.mtime ~= b.mtime then
    return a.mtime > b.mtime
  end
  return a.order < b.order
end

mixedGrid = function(onlyStarred, includeSystem)
  local entries = {}
  local hiddenByFilters = 0
  for _, item in ipairs(localItems) do
    if (not onlyStarred or localStars[item.id]) and not wallAccepts(item) then
      hiddenByFilters += 1
    elseif not onlyStarred or localStars[item.id] then
      table.insert(entries, { item = item, order = #entries, starred = localStars[item.id] == true, mtime = item.mtime or 0, build = function(_index)
        return localTile(item)
      end })
    end
  end
  for _, item in ipairs(if includeSystem == false then {} else myItems) do
    if (not onlyStarred or localStars[item.path]) and not wallAccepts(item) then
      hiddenByFilters += 1
    elseif not onlyStarred or localStars[item.path] then
      table.insert(entries, { item = item, order = #entries, starred = localStars[item.path] == true, mtime = item.mtime or 0, build = function(index)
        return myTile(item, index)
      end })
    end
  end
  -- Downloads in progress come first (newest first): thumbnail, progress, cancel.
  local pending = {}
  if not onlyStarred then
    local present = {}
    for _, e in ipairs(entries) do
      if e.item.id ~= nil then
        present[e.item.id] = true
      end
    end
    local function downloadTile(id, entry)
      local width, height = tileSize()
      local image = if type(entry.thumb) == "string" and entry.thumb ~= ""
        then ui.image({ width = width, height = height, path = entry.thumb, fit = "cover", radius = TILE_RADIUS, border = "primary", borderWidth = 1, opacity = 0.5, tooltip = entry.name })
        else ui.box({ width = width, height = height, radius = TILE_RADIUS, fill = "surface_container", border = "primary", borderWidth = 1, tooltip = entry.name })
      return ui.column({ key = `dl-pending-{id}`, gap = 4, flexGrow = 1, align = "center" }, {
        image,
        ui.row({ gap = 5, align = "center" }, {
          ui.glyph({ name = "download", size = 13, color = "primary" }),
          ui.label({ text = common.progressText(id) or tr("download.busy"), fontSize = 11, color = "primary", maxLines = 1 }),
          ui.button({
            key = `dl-cancel-{id}`, glyph = "x", glyphSize = 13, width = 22, height = 22, variant = "ghost",
            tooltip = tr("download.cancel"),
            onClick = function()
              common.cancelDownload(id)
            end,
          }),
        }),
      })
    end
    for _, d in ipairs(common.listedDownloads()) do
      if not present[d.id] then
        table.insert(pending, { item = { id = d.id }, build = function(_index)
          return downloadTile(d.id, d.entry)
        end })
      end
    end
  end
  if #entries == 0 and #pending == 0 then
    if localLoading or myLoading then
      return message(tr("mine.loading"), "on_surface_variant", "loader-2")
    end
    if hiddenByFilters > 0 then
      return message(tr("mine.no_filter_match", { count = hiddenByFilters }), "on_surface_variant", "filter-off")
    end
    if onlyStarred then
      return message(tr("downloaded.no_stars"), "on_surface_variant", "star")
    end
    return message(tr("downloaded.empty"), "on_surface_variant", "folder-open")
  end
  for _, entry in ipairs(entries) do
    wallSortKeys(entry)
  end
  table.sort(entries, wallpaperLess)
  if #pending > 0 then
    for _, e in ipairs(entries) do
      table.insert(pending, e)
    end
    entries = pending
  end
  local revealIndex = nil
  if revealId ~= nil then
    for i, entry in ipairs(entries) do
      if entry.item.id == revealId or entry.item.path == revealId then
        revealIndex = i
        break
      end
    end
  end
  local shown = wallPage(#entries, revealIndex)
  local index = showingIndex()
  local rows, row = {}, {}
  for i = 1, shown do
    table.insert(row, entries[i].build(index))
    if #row == COLUMNS or i == shown then
      while #row < COLUMNS do
        table.insert(row, ui.spacer({ flexGrow = 1 }))
      end
      table.insert(rows, ui.row({ gap = COLUMN_GAP, align = "stretch" }, row))
      row = {}
    end
  end
  local more = wallMoreRow(#entries, shown)
  if more ~= nil then
    table.insert(rows, more)
  end
  return ui.column({ gap = 12, align = "stretch" }, rows)
end

local function setTab(newTab)
  if tab == newTab then
    return
  end
  tab = newTab
  wallLimit = WALL_PAGE
  if tab ~= "library" then
    lastMineView = tab
  end
  pendingDelete = nil
  pendingTrash = nil
  persist()
  if tab == "downloaded" then
    loadLocal() -- renders
  elseif tab == "mine" then
    loadMine() -- renders
  else
    render()
  end
end

local function grid()
  local rows = {}
  local row = {}
  local shown = displayedResults()
  for index, item in ipairs(shown) do
    table.insert(row, tile(item))
    if #row == COLUMNS or index == #shown then
      while #row < COLUMNS do
        table.insert(row, ui.spacer({ flexGrow = 1 }))
      end
      table.insert(rows, ui.row({ gap = COLUMN_GAP, align = "stretch" }, row))
      row = {}
    end
  end
  return ui.column({ gap = 12, align = "stretch" }, rows)
end


local function body()
  if not common.configured() then
    return ui.column({ gap = 12, align = "center", paddingV = 60 }, {
      ui.glyph({ name = "plug-connected-x", size = 40, color = "on_surface_variant" }),
      ui.label({ text = tr("empty.unconfigured"), color = "on_surface_variant", textAlign = "center", maxWidth = 560 }),
      ui.button({ text = tr("open_settings"), glyph = "settings", variant = "primary", onClick = "onSettingsClicked" }),
    })
  end
  if offline ~= nil then
    return ui.column({ gap = 12, align = "center", paddingV = 60 }, {
      ui.glyph({ name = "cloud-off", size = 40, color = "error" }),
      ui.label({ text = tr("offline.title"), color = "error", fontSize = 16, textAlign = "center" }),
      ui.label({ text = offline, color = "on_surface_variant", textAlign = "center", maxWidth = 560, fontSize = 12 }),
      ui.label({ text = tr("offline.hint"), color = "on_surface_variant", textAlign = "center", maxWidth = 560 }),
      ui.row({ gap = 8, align = "center" }, {
        ui.button({
          text = if checkingConnection then tr("offline.retrying") else tr("offline.retry"),
          glyph = "refresh",
          variant = "primary",
          enabled = not checkingConnection,
          onClick = "onRetryConnection",
        }),
        ui.button({ text = tr("offline.open_mine"), glyph = "photo", variant = "outline", onClick = "onOpenMineClicked" }),
        ui.button({ text = tr("open_settings"), glyph = "settings", variant = "ghost", onClick = "onSettingsClicked" }),
      }),
    })
  end
  if checkingConnection and #results == 0 and not loading then
    return message(tr("status.connecting"), "on_surface_variant", "loader-2")
  end
  if loading then
    return message(tr("searching"), "on_surface_variant", "loader-2")
  end
  if #results == 0 then
    if errorMessage ~= "" then
      return message(errorMessage, "error", "alert-triangle")
    end
    if hiddenCount > 0 then
      local key = "empty.all_filtered"
      if filtersActive() then
        key = "empty.no_filter_match"
      elseif #hiddenAlbumIds() > 0 then
        key = "empty.hidden_albums"
      end
      return message(tr(key, { count = hiddenCount }), "on_surface_variant", "filter")
    end
    if hasSearched then
      return message(tr("empty.no_results"), "on_surface_variant", "photo-search")
    end
    return message(tr("empty.hint"), "on_surface_variant", "photo-search")
  end
  return grid()
end

local function footer()
  local videosOnly = TYPES[libraryTypeIndex] == "videos"
  local countText = tr(if videosOnly then "result_count_videos" else "result_count", { count = #results })
  if hiddenCount > 0 then
    countText = tr(if videosOnly then "result_count_videos_hidden" else "result_count_hidden", { count = #results, hidden = hiddenCount })
  end
  local children = {
    ui.label({
      text = if errorMessage ~= "" and #results > 0 then errorMessage else countText,
      color = if errorMessage ~= "" and #results > 0 then "error" else "on_surface_variant",
      fontSize = 12,
      maxLines = 1,
      flexGrow = 1,
    }),
  }
  if loadingMore then
    table.insert(children, ui.label({ text = tr("loading_more"), color = "on_surface_variant", fontSize = 12 }))
  elseif nextPage ~= nil then
    table.insert(children, ui.button({ text = tr("load_more"), glyph = "chevron-down", variant = "outline", controlSize = "sm", onClick = "onLoadMore" }))
  end
  return ui.row({ gap = 8, align = "center", visible = #results > 0 or (hasSearched and nextPage ~= nil) }, children)
end

-- ── Filter row ──────────────────────────────────────────────────────────────

local function swatch(entry)
  local selected = colorFilter == entry.key
  return ui.box({
    key = `swatch-{entry.key}`,
    width = 22,
    height = 22,
    radius = 11,
    fill = entry.fill,
    border = if selected then "primary" else "outline_variant",
    borderWidth = if selected then 3 else 1,
    tooltip = tr(`colors.{entry.key}`),
    onClick = function()
      colorFilter = if selected then "" else entry.key -- click again to clear
      onFiltersChanged()
    end,
  })
end

-- The labels follow the mode: "≥ 1280×720 (HD)", "1280×720 (HD)", "≤ 1280×720 (HD)".
local function resolutionLabels(mode)
  local labels = {}
  for _, r in ipairs(RESOLUTIONS) do
    local text = if r.key == "monitor"
      then tr("filters.resolution.monitor", { size = monitorLabel() })
      else tr(`filters.resolution.{r.key}`)
    if mode ~= "min" and r.key ~= "any" then
      text = string.gsub(text, "^≥%s*", if mode == "max" then "≤ " else "")
    end
    table.insert(labels, text)
  end
  return labels
end

-- The ≥ / = button beside a resolution dropdown.
function resMode.button(key, mode, onClick)
  return ui.button({
    key = key,
    text = if mode == "exact" then "=" elseif mode == "max" then "≤" else "≥",
    variant = "primary", -- always filled, so it reads as a button in every mode
    controlSize = "sm",
    tooltip = tr(`filters.resolution_mode.{mode}`),
    onClick = onClick,
  })
end

local function aspectLabels()
  local labels = {}
  for _, a in ipairs(ASPECTS) do
    if a.key == "monitor" then
      table.insert(labels, tr("filters.aspect.monitor", { size = monitorLabel() }))
    elseif a.key == "any" then
      table.insert(labels, tr("filters.aspect.any"))
    else
      table.insert(labels, a.key)
    end
  end
  return labels
end

local function filterRow()
  local configured = common.configured()
  local children = {
    ui.glyph({ name = "palette", size = 16, color = "on_surface_variant" }),
    ui.button({
      key = "color-any",
      glyph = "palette-off",
      variant = "ghost",
      controlSize = "sm",
      selected = colorFilter == "",
      tooltip = tr("filters.color_any"),
      onClick = "onColorAnyClicked",
    }),
  }
  for _, entry in ipairs(COLORS) do
    table.insert(children, swatch(entry))
  end
  table.insert(children, ui.spacer({ flexGrow = 1 }))
  table.insert(children, ui.glyph({ name = "dimensions", size = 16, color = "on_surface_variant" }))
  table.insert(children, ui.select({
    key = "resolution",
    width = if common.compactLayout() then 150 else 175,
    options = resolutionLabels(resMode.library),
    selectedIndex = resolutionIndex - 1,
    enabled = configured,
    onChange = "onResolutionChanged",
  }))
  table.insert(children, resMode.button("resolution-mode", resMode.library, "onResolutionModeChanged"))
  table.insert(children, ui.glyph({ name = "aspect-ratio", size = 16, color = "on_surface_variant" }))
  table.insert(children, ui.select({
    key = "aspect",
    width = if common.compactLayout() then 140 else 165,
    options = aspectLabels(),
    selectedIndex = aspectIndex - 1,
    enabled = configured,
    onChange = "onAspectChanged",
  }))
  table.insert(children, ui.button({
    key = "clear-filters",
    glyph = "filter-off",
    variant = "ghost",
    controlSize = "sm",
    tooltip = tr("filters.clear"),
    enabled = filtersActive(),
    onClick = "onClearFiltersClicked",
  }))
  return ui.row({ gap = 6, align = "center" }, children)
end

-- Filters for My wallpapers: same controls as the library's filter row.
local function wallFilterRow()
  local children = {
    ui.glyph({ name = "palette", size = 16, color = "on_surface_variant" }),
    ui.button({
      key = "wall-color-any",
      glyph = "palette-off",
      variant = "ghost",
      controlSize = "sm",
      selected = wallColor == "",
      tooltip = tr("filters.color_any"),
      onClick = function()
        wallColor = ""
        persist()
        render()
      end,
    }),
  }
  for _, entry in ipairs(COLORS) do
    local selected = wallColor == entry.key
    table.insert(children, ui.box({
      key = `wall-swatch-{entry.key}`,
      width = 22,
      height = 22,
      radius = 11,
      fill = entry.fill,
      border = if selected then "primary" else "outline_variant",
      borderWidth = if selected then 3 else 1,
      tooltip = tr(`colors.{entry.key}`),
      onClick = function()
        wallColor = if selected then "" else entry.key -- click again to clear
        persist()
        render()
      end,
    }))
  end
  table.insert(children, ui.spacer({ flexGrow = 1 }))
  table.insert(children, ui.glyph({ name = "dimensions", size = 16, color = "on_surface_variant" }))
  table.insert(children, ui.select({
    key = "wall-resolution",
    width = if common.compactLayout() then 150 else 175,
    options = resolutionLabels(resMode.wall),
    selectedIndex = wallResIndex - 1,
    onChange = function(index, _text)
      local i = (tonumber(index) or 0) + 1
      if RESOLUTIONS[i] ~= nil then
        wallResIndex = i
        persist()
        render()
      end
    end,
  }))
  table.insert(children, resMode.button("wall-resolution-mode", resMode.wall, function()
    resMode.wall = resMode.next(resMode.wall)
    wallParams = nil
    persist()
    render()
  end))
  table.insert(children, ui.glyph({ name = "aspect-ratio", size = 16, color = "on_surface_variant" }))
  table.insert(children, ui.select({
    key = "wall-aspect",
    width = if common.compactLayout() then 140 else 165,
    options = aspectLabels(),
    selectedIndex = wallAspectIndex - 1,
    onChange = function(index, _text)
      local i = (tonumber(index) or 0) + 1
      if ASPECTS[i] ~= nil then
        wallAspectIndex = i
        persist()
        render()
      end
    end,
  }))
  table.insert(children, ui.button({
    key = "wall-clear-filters",
    glyph = "filter-off",
    variant = "ghost",
    controlSize = "sm",
    tooltip = tr("filters.clear"),
    enabled = wallFiltersActive(),
    onClick = function()
      wallColor, wallResIndex, wallAspectIndex, wallTypeIndex = "", 1, 1, WALL_TYPE_DEFAULT
      persist()
      render()
    end,
  }))
  return ui.row({ gap = 6, align = "center" }, children)
end

-- ── Connection page ─────────────────────────────────────────────────────────

local function maskedKey(key)
  if key == "" then
    return nil
  end
  local tail = if #key > 4 then string.sub(key, -4) else ""
  return string.rep("•", 12) .. tail
end

local function infoRow(glyph, label, value)
  local missing = value == nil or value == ""
  return ui.row({ gap = 12, align = "center" }, {
    ui.glyph({ name = glyph, size = 18, color = "on_surface_variant" }),
    ui.label({ text = label, color = "on_surface_variant", width = 190 }),
    ui.label({
      text = if missing then tr("connection.not_set") else value,
      color = if missing then "error" else "on_surface",
      maxLines = 1,
      flexGrow = 1,
    }),
  })
end

-- ✓ / ✗ / spinner next to the Test button.
local function connectionResult()
  if checkingConnection then
    return ui.row({ gap = 8, align = "center", flexGrow = 1 }, {
      spinner(22),
      ui.label({ text = tr("connection.testing"), color = "on_surface_variant" }),
    })
  end
  if connection == nil then
    return ui.label({ text = tr("connection.untested"), color = "on_surface_variant", flexGrow = 1 })
  end
  local checked = ""
  if connection.checkedAt ~= nil then
    checked = tr("connection.checked_at", { time = noctalia.formatTime("%H:%M:%S", connection.checkedAt) })
  end
  return ui.row({ gap = 10, align = "center", flexGrow = 1 }, {
    ui.glyph({
      name = if connection.ok then "circle-check-filled" else "circle-x-filled",
      size = 26,
      color = if connection.ok then "primary" else "error",
    }),
    ui.column({ gap = 2, flexGrow = 1 }, {
      ui.label({
        text = if connection.ok then tr("connection.ok") else tr("connection.failed"),
        fontWeight = "semibold",
        color = if connection.ok then "primary" else "error",
      }),
      ui.label({ text = connection.text or "", color = "on_surface_variant", fontSize = 12, maxLines = 3, maxWidth = 560 }),
      ui.label({ text = checked, color = "on_surface_variant", fontSize = 11, visible = checked ~= "" }),
    }),
  })
end

local function sectionTitle(glyph, text, trailing)
  local children = {
    ui.glyph({ name = glyph, size = 18, color = "primary" }),
    ui.label({ text = text, fontSize = 14, fontWeight = "bold", color = "on_surface", flexGrow = 1 }),
  }
  for _, node in ipairs(trailing or {}) do
    table.insert(children, node)
  end
  return ui.row({ gap = 8, align = "center" }, children)
end

local function connectionSection()
  local url = noctalia.string.trim(tostring(noctalia.getConfig("server_url") or ""))
  local key = noctalia.string.trim(tostring(noctalia.getConfig("api_key") or ""))
  local insecure = noctalia.getConfig("insecure_tls") == true

  return ui.column({ gap = 14, align = "stretch" }, {
    sectionTitle("plug-connected", tr("connection.title")),

    ui.column({ gap = 12, padding = 16, radius = 12, fill = "surface_container", align = "stretch" }, {
      infoRow("server", tr("connection.server"), url),
      infoRow("key", tr("connection.api_key"), maskedKey(key)),
      infoRow(
        if insecure then "lock-open" else "shield-lock",
        tr("connection.tls"),
        if insecure then tr("connection.tls_insecure") else tr("connection.tls_verified")
      ),
    }),

    ui.row({ gap = 16, align = "center" }, {
      ui.button({
        text = tr("connection.test"),
        glyph = "plug-connected",
        variant = "primary",
        enabled = not checkingConnection,
        onClick = "onTestConnectionClicked",
      }),
      connectionResult(),
    }),

    ui.row({ gap = 8, align = "center" }, {
      ui.label({ text = tr("connection.edit_hint"), color = "on_surface_variant", fontSize = 12, flexGrow = 1, maxLines = 2 }),
      ui.button({ text = tr("connection.edit"), glyph = "external-link", variant = "outline", onClick = "onSettingsClicked" }),
    }),
  })
end

local function albumRow(album)
  local visible = not hiddenAlbums[album.id]
  return ui.row({ key = `album-{album.id}`, gap = 12, align = "center", paddingH = 4 }, {
    ui.glyph({ name = if visible then "album" else "eye-off", size = 18, color = if visible then "on_surface" else "on_surface_variant" }),
    ui.label({
      text = album.name,
      color = if visible then "on_surface" else "on_surface_variant",
      maxLines = 1,
      flexGrow = 1,
    }),
    ui.label({ text = tr("albums.photo_count", { count = album.count }), color = "on_surface_variant", fontSize = 12 }),
    ui.toggle({
      checked = visible,
      onChange = function(value)
        hiddenAlbums[album.id] = if value == "true" then nil else true
        hiddenAlbumsChanged = true
        persist()
        render()
      end,
    }),
  })
end

local function albumsSection()
  local shownCount = #visibleAlbums()
  local trailing = {
    ui.label({
      text = tr("albums.shown_count", { shown = shownCount, total = #albums }),
      color = "on_surface_variant",
      fontSize = 12,
      visible = #albums > 0,
    }),
    ui.button({ text = tr("albums.show_all"), glyph = "eye", variant = "ghost", controlSize = "sm", onClick = "onShowAllAlbums", enabled = #albums > 0 }),
    ui.button({ text = tr("albums.hide_all"), glyph = "eye-off", variant = "ghost", controlSize = "sm", onClick = "onHideAllAlbums", enabled = #albums > 0 }),
    ui.button({ glyph = "refresh", variant = "ghost", controlSize = "sm", tooltip = tr("albums.reload"), onClick = "onReloadAlbums", enabled = not albumsLoading }),
  }

  local list
  if albumsLoading then
    list = { ui.label({ text = tr("albums_loading"), color = "on_surface_variant" }) }
  elseif not common.configured() then
    list = { ui.label({ text = tr("errors.not_configured"), color = "on_surface_variant" }) }
  elseif #albums == 0 then
    list = { ui.label({ text = tr("albums.none"), color = "on_surface_variant" }) }
  else
    list = {}
    for i, album in ipairs(albums) do
      if i > 1 then
        table.insert(list, ui.separator({ color = "outline_variant" }))
      end
      table.insert(list, albumRow(album))
    end
  end

  return ui.column({ gap = 14, align = "stretch" }, {
    sectionTitle("album", tr("albums.title"), trailing),
    ui.label({ text = tr("albums.description"), color = "on_surface_variant", fontSize = 12 }),
    ui.column({ gap = 8, padding = 12, radius = 12, fill = "surface_container", align = "stretch" }, list),
  })
end

local function aboutSection()
  local function row(label, value)
    return ui.row({ gap = 8, align = "center" }, {
      ui.label({ text = label, color = "on_surface_variant", fontSize = 13, width = 160 }),
      ui.label({ text = value, color = "on_surface", fontSize = 13 }),
    })
  end
  local plugin = common.pluginVersion()
  local server = if connection ~= nil and connection.serverVersion ~= nil then `v{connection.serverVersion}` else tr("about.not_connected")
  return ui.column({ gap = 10, align = "stretch" }, {
    sectionTitle("info-circle", tr("about.title")),
    row(tr("about.plugin_version"), if plugin ~= "" then `v{plugin}` else "?"),
    row(tr("about.server_version"), server),
  })
end

local function settingsView()
  return ui.column({ key = "settings", flexGrow = 1, gap = 12, align = "stretch" }, {
    ui.row({ gap = 8, align = "center" }, {
      ui.button({ text = tr("connection.back"), glyph = "arrow-left", variant = "ghost", onClick = "onBackClicked" }),
      ui.label({ text = tr("settings_page.title"), fontSize = 15, fontWeight = "bold", color = "on_surface" }),
    }),
    ui.scroll({ key = "settings-scroll", flexGrow = 1, gap = 24 }, {
      connectionSection(),
      albumsSection(),
      aboutSection(),
    }),
  })
end

-- render() only marks the panel dirty; the tree is rebuilt once, on the next frame,
-- in its own callback (fresh CPU budget). Several state changes in one callback
-- (e.g. starting the loads on open) then cost one rebuild instead of one each, which
-- matters on slow CPUs where Noctalia disables a panel that keeps overrunning.
render = function()
  renderDirty = true
  panel.setNeedsFrameTick(true)
end

local function renderNow()
  renderDirty = false
  resetWallCache()
  showingByAsset = nil
  local started = os.clock()
  spinnerShown = false
  local configured = common.configured()
  local status, statusColor = statusText()

  local headerContent = {
    ui.glyph({ name = "photo", size = 20, color = "primary" }),
    ui.label({ text = tr("title"), fontSize = 16, fontWeight = "bold", color = "on_surface" }),
    ui.label({ text = status, fontSize = 12, color = statusColor, maxLines = 1, flexGrow = 1 }),
    ui.button({
      glyph = "refresh",
      variant = "ghost",
      tooltip = tr("refresh"),
      onClick = "onRefreshClicked",
      enabled = configured,
      visible = view == "browse",
    }),
    ui.button({
      glyph = "settings",
      variant = "ghost",
      tooltip = tr("settings_page.open"),
      selected = view == "settings",
      onClick = "onSettingsPageClicked",
    }),
  }
  if closeButton then
    table.insert(headerContent, ui.button({ glyph = "close", variant = "ghost", tooltip = tr("close"), onClick = "onCloseClicked" }))
  end

  local isAlbum = mode() == "album"
  local albumLabels, albumSelected = albumOptions()
  local placeholder = tr(`placeholders.{mode()}`)

  local searchRow = ui.row({ gap = 8, align = "center" }, {
    ui.select({
      key = "mode",
      width = 170,
      options = modeLabels(),
      selectedIndex = modeIndex - 1,
      enabled = configured,
      onChange = "onModeChanged",
    }),
    ui.input({
      key = "query",
      visible = not isAlbum,
      flexGrow = 1,
      value = query,
      placeholder = placeholder,
      enabled = configured and modeNeedsQuery(),
      focus = true,
      onChange = "onQueryChanged",
      onSubmit = "onQuerySubmit",
    }),
    ui.select({
      key = "album",
      visible = isAlbum,
      flexGrow = 1,
      options = albumLabels,
      selectedIndex = albumSelected,
      placeholder = if albumsLoading then tr("albums_loading") else tr("album_placeholder"),
      enabled = configured and not albumsLoading,
      onChange = "onAlbumChanged",
    }),
    ui.button({
      key = "favorites",
      text = tr("favorites_only"),
      glyph = if favoritesOnly then "heart-filled" else "heart",
      variant = if favoritesOnly then "secondary" else "outline",
      selected = favoritesOnly,
      tooltip = tr("favorites_only_tooltip"),
      enabled = configured,
      onClick = "onFavoritesToggled",
    }),
    ui.button({
      text = if mode() == "random" then tr("shuffle") else tr("search"),
      glyph = if mode() == "random" then "arrows-shuffle" else "search",
      variant = "primary",
      enabled = configured and not loading,
      onClick = "onSearchClicked",
    }),
  })

  local targetKeys, targetLabels = targetOptions()
  local targetIndex = 0
  for i, key in ipairs(targetKeys) do
    if key == target then
      targetIndex = i - 1
    end
  end

  local function targetSelect(key)
    return ui.row({ gap = 8, align = "center" }, {
      ui.glyph({ name = "device-desktop", size = 16, color = "on_surface_variant" }),
      ui.label({ text = tr("apply_to"), color = "on_surface_variant" }),
      ui.select({
        key = key,
        width = if common.compactLayout() then 170 else 195, -- room for the type filter, sort and Add images in the same row
        options = targetLabels,
        selectedIndex = targetIndex,
        onChange = "onTargetChanged",
      }),
    })
  end

  local inMine = tab ~= "library"
  local tabsRow = ui.row({ key = "tabs", gap = 8, align = "center" }, {
    ui.button({
      key = "tab-mine",
      text = if #myItems + #localItems > 0 then tr("tabs.mine_count", { count = #myItems + #localItems }) else tr("tabs.mine"),
      glyph = "user",
      variant = if inMine then "secondary" else "ghost",
      selected = inMine,
      controlSize = "sm",
      onClick = function()
        setTab("downloaded")
      end,
    }),
    ui.button({
      key = "tab-library",
      text = tr("tabs.library"),
      glyph = "cloud",
      variant = if tab == "library" then "secondary" else "ghost",
      selected = tab == "library",
      controlSize = "sm",
      onClick = function()
        setTab("library")
      end,
    }),
  })

  -- My wallpapers header: "Wallpapers" (downloaded from Immich, kept locally) with a
  -- toggle that adds the system wallpapers (also in Favorites), and Favorites.
  local function mineSwitch()
    local count = #localItems + (if showSystem then #myItems else 0)
    local children = {
      ui.glyph({ name = if localStarsOnly then "star" else "folder", size = 18, color = "primary" }),
      ui.label({ text = if localStarsOnly then tr("mine.title_favorites") else tr("mine.title_local"), fontSize = 15, color = "on_surface" }),
    }
    if not localStarsOnly then
      table.insert(children, ui.label({ text = `{count}`, fontSize = 12, color = "on_surface_variant" }))
    end
    table.insert(children, ui.button({
      key = "local-badge",
      text = tr("mine.local_badge"),
      glyph = "device-floppy",
      variant = "ghost",
      controlSize = "sm",
      enabled = false,
      tooltip = tr("mine.local_tooltip"),
    }))
    table.insert(children, ui.spacer({ flexGrow = 1 }))
    table.insert(children, ui.glyph({ name = "device-desktop", size = 16, color = "on_surface_variant" }))
    table.insert(children, ui.label({ text = tr("mine.system_toggle"), fontSize = 13, color = "on_surface" }))
    table.insert(children, ui.toggle({
      key = "toggle-system",
      checked = showSystem,
      onChange = function(value)
        showSystem = value == "true" or value == true
        persist()
        if showSystem then
          loadMine() -- renders
        else
          render()
        end
      end,
    }))
    table.insert(children, ui.button({
      key = "mine-favorites",
      text = tr("downloaded.stars_only"),
      glyph = if localStarsOnly then "star-filled" else "star",
      variant = if localStarsOnly then "secondary" else "outline",
      selected = localStarsOnly,
      controlSize = "sm",
      tooltip = tr("downloaded.stars_only_tooltip"),
      onClick = function()
        localStarsOnly = not localStarsOnly
        persist()
        render()
      end,
    }))
    return ui.row({ gap = 8, align = "center" }, children)
  end

  local targetRow = ui.row({ gap = 8, align = "center" }, {
    ui.glyph({ name = "device-desktop", size = 16, color = "on_surface_variant" }),
    ui.label({ text = tr("apply_to"), color = "on_surface_variant" }),
    ui.select({
      key = "target",
      width = if common.compactLayout() then 210 else 280,
      options = targetLabels,
      selectedIndex = targetIndex,
      onChange = "onTargetChanged",
    }),
    ui.glyph({ name = "photo-video", size = 16, color = "on_surface_variant" }),
    ui.select({
      key = "library-type",
      width = 130,
      options = typeLabels(),
      selectedIndex = libraryTypeIndex - 1,
      enabled = common.configured(),
      onChange = "onLibraryTypeChanged",
    }),
    ui.spacer({ flexGrow = 1 }),
    ui.glyph({ name = "arrows-sort", size = 16, color = "on_surface_variant" }),
    ui.label({ text = tr("sort.label"), color = "on_surface_variant", visible = not common.compactLayout() }),
    ui.select({
      key = "sort",
      width = if common.compactLayout() then 140 else 170,
      options = sortLabels(),
      selectedIndex = sortIndex - 1,
      onChange = "onSortChanged",
    }),
    ui.button({
      key = "sort-direction",
      glyph = if sortReversed then "sort-ascending" else "sort-descending",
      variant = "ghost",
      selected = sortReversed,
      tooltip = if sortReversed then tr("sort.reversed") else tr("sort.normal"),
      onClick = "onSortDirectionClicked",
    }),
  })

  -- The browse view is hidden rather than dropped on the connection page, so the
  -- search text and the grid's scroll position survive a round trip.
  local library = ui.column({ key = "library", visible = tab == "library", flexGrow = 1, gap = 12, align = "stretch" }, {
    searchRow,
    targetRow,
    filterRow(),
    -- The photo grid is only built while its tab shows: with a few hundred results it
    -- costs most of a render, and other tabs re-render often (e.g. while scrolling).
    ui.scroll({ key = "results", flexGrow = 1, gap = 12, onScroll = "onResultsScroll", revealKey = if tab == "library" then revealId else nil }, if tab == "library" then { body() } else {}),
    footer(),
  })

  local downloadedChildren = {}
  if tab == "downloaded" then
    local openFolder = ui.button({
      key = "open-folder",
      glyph = "folder-open",
      tooltip = tr("downloaded.open_folder"),
      variant = "ghost",
      controlSize = "sm",
      onClick = function()
        if noctalia.openPath ~= nil then
          noctalia.openPath(common.downloadDir())
        else
          noctalia.runAsync({ "xdg-open", common.downloadDir() }, function(_res) end, 10000)
        end
      end,
    })
    downloadedChildren = {
      mineSwitch(),
      ui.row({ gap = 8, align = "center" }, {
        targetSelect("target-local"),
        ui.select({
          key = "wall-type",
          width = 112,
          options = typeLabels(),
          selectedIndex = wallTypeIndex - 1,
          onChange = function(index, _text)
            local i = (tonumber(index) or 0) + 1
            if TYPES[i] ~= nil then
              wallTypeIndex = i
              persist()
              render()
            end
          end,
        }),
        ui.glyph({ name = "arrows-sort", size = 16, color = "on_surface_variant" }),
        ui.select({
          -- Wider for the long names; its own key, since a select keeps its first width.
          key = if SORTS.wall[wallSortIndex] == "added" or SORTS.wall[wallSortIndex] == "applied" then "wall-sort-wide" else "wall-sort",
          width = if SORTS.wall[wallSortIndex] == "added" or SORTS.wall[wallSortIndex] == "applied" then 165 else 115,
          options = (function()
            local labels = {}
            for _, key in ipairs(SORTS.wall) do
              table.insert(labels, tr(`sort.options.{key}`))
            end
            return labels
          end)(),
          selectedIndex = wallSortIndex - 1,
          onChange = function(index, _text)
            local newIndex = (tonumber(index) or 0) + 1
            if SORTS.wall[newIndex] ~= nil then
              wallSortIndex = newIndex
              SORTS.confirmClear = false
              persist()
              render()
            end
          end,
        }),
        ui.button({
          key = "wall-sort-direction",
          glyph = if wallSortReversed then "sort-ascending" else "sort-descending",
          variant = "ghost",
          controlSize = "sm",
          selected = wallSortReversed,
          tooltip = if wallSortReversed then tr("sort.reversed") else tr("sort.normal"),
          onClick = function()
            wallSortReversed = not wallSortReversed
            persist()
            render()
          end,
        }),
        ui.spacer({ flexGrow = 1 }),
        ui.button({ key = "local-refresh", glyph = "refresh", variant = "ghost", controlSize = "sm", tooltip = tr("refresh"), enabled = not localLoading, onClick = function()
          loadLocal()
          if showSystem then
            loadMine()
          end
        end }),
        openFolder,
        ui.button({ key = "mine-folder", visible = showSystem, glyph = "device-desktop", variant = "ghost", controlSize = "sm", tooltip = tr("mine.open_system_folder"), onClick = function()
          if noctalia.openPath ~= nil then
            noctalia.openPath(common.myDir())
          else
            noctalia.runAsync({ "xdg-open", common.myDir() }, function(_res) end, 10000)
          end
        end }),
        ui.button({ key = "mine-add", visible = showSystem, text = if common.compactLayout() or SORTS.wall[wallSortIndex] == "added" or SORTS.wall[wallSortIndex] == "applied" then nil else tr("mine.add"), tooltip = tr("mine.add"), glyph = "photo-plus", variant = "primary", controlSize = "sm", enabled = not importing, onClick = importImages }),
      }),
      wallFilterRow(),
      ui.row({ gap = 8, align = "center" }, {
        ui.label({
          text = if showSystem then `{common.downloadDir()}  +  {common.myDir()}` else common.downloadDir(),
          color = "on_surface_variant",
          fontSize = 11,
          maxLines = 1,
          flexGrow = 1,
        }),
        -- Recently applied: clear the history (asks first, inline). In this row, not the
        -- toolbar above, which has no room left.
        ui.button({
          key = "wall-history-clear",
          visible = SORTS.wall[wallSortIndex] == "applied" and not SORTS.confirmClear,
          glyph = "history-off",
          variant = "ghost",
          controlSize = "sm",
          tooltip = tr("sort.clear_history"),
          onClick = function()
            SORTS.confirmClear = true
            render()
          end,
        }),
        ui.label({ text = tr("sort.clear_history_confirm"), visible = SORTS.wall[wallSortIndex] == "applied" and SORTS.confirmClear, fontSize = 12, color = "on_surface_variant" }),
        ui.button({
          key = "wall-history-clear-yes",
          visible = SORTS.wall[wallSortIndex] == "applied" and SORTS.confirmClear,
          glyph = "check",
          variant = "destructive",
          controlSize = "sm",
          tooltip = tr("sort.clear_history"),
          onClick = function()
            SORTS.confirmClear = false
            noctalia.state.set("appliedHistoryClear", `{noctalia.nowMs()}-{math.random(1000000)}`)
            render()
          end,
        }),
        ui.button({
          key = "wall-history-clear-no",
          visible = SORTS.wall[wallSortIndex] == "applied" and SORTS.confirmClear,
          glyph = "x",
          variant = "ghost",
          controlSize = "sm",
          tooltip = tr("favorite.confirm_no"),
          onClick = function()
            SORTS.confirmClear = false
            render()
          end,
        }),
        ui.label({
          text = (function()
            local total = #localItems + (if showSystem then #myItems else 0)
            local size = humanSize(localBytes + (if showSystem then myBytes else 0))
            if not wallFiltersActive() then
              return tr("downloaded.summary", { count = total, size = size })
            end
            local shown = 0
            for _, item in ipairs(localItems) do
              shown += if wallAccepts(item) then 1 else 0
            end
            if showSystem then
              for _, item in ipairs(myItems) do
                shown += if wallAccepts(item) then 1 else 0
              end
            end
            return tr("mine.summary_filtered", { shown = shown, count = total, size = size })
          end)(),
          color = "on_surface_variant",
          fontSize = 11,
        }),
      }),
      ui.scroll({ key = "local-results", flexGrow = 1, gap = 12, onScroll = onWallScroll, revealKey = if tab == "downloaded" then revealId else nil }, { if localStarsOnly then mixedGrid(true, showSystem) elseif showSystem then mixedGrid(false) else localGrid() }),
    }
  end
  local downloaded = ui.column({ key = "downloaded", visible = tab == "downloaded", flexGrow = 1, gap = 12, align = "stretch" }, downloadedChildren)

  local mineChildren = {}
  if tab == "mine" then
    mineChildren = {
      mineSwitch(),
      ui.row({ gap = 8, align = "center" }, {
        targetSelect("target-mine"),
        ui.spacer({ flexGrow = 1 }),
        ui.label({ text = tr("mine.summary", { count = #myItems, size = humanSize(myBytes) }), color = "on_surface_variant", fontSize = 12 }),
        ui.button({ key = "mine-refresh", glyph = "refresh", variant = "ghost", controlSize = "sm", tooltip = tr("refresh"), enabled = not myLoading, onClick = function()
          loadMine()
        end }),
        ui.button({ key = "mine-folder", glyph = "folder-open", variant = "ghost", controlSize = "sm", tooltip = tr("downloaded.open_folder"), onClick = function()
          if noctalia.openPath ~= nil then
            noctalia.openPath(common.myDir())
          else
            noctalia.runAsync({ "xdg-open", common.myDir() }, function(_res) end, 10000)
          end
        end }),
        ui.button({ key = "mine-add", text = if common.compactLayout() then nil else tr("mine.add"), tooltip = tr("mine.add"), glyph = "photo-plus", variant = "primary", controlSize = "sm", enabled = not importing, onClick = importImages }),
      }),
      ui.label({ text = tr("mine.folder_hint", { dir = common.myDir() }), color = "on_surface_variant", fontSize = 11, maxLines = 1 }),
      ui.scroll({ key = "mine-results", flexGrow = 1, gap = 12, onScroll = onWallScroll, revealKey = if tab == "mine" then revealId else nil }, { if localStarsOnly then mixedGrid(true, showSystem) else myGrid() }),
    }
  end
  local mine = ui.column({ key = "mine", visible = tab == "mine", flexGrow = 1, gap = 12, align = "stretch" }, mineChildren)

  local browse = ui.column({ key = "browse", visible = view == "browse", flexGrow = 1, gap = 12, align = "stretch" }, {
    tabsRow, -- tabs first, above the "Now showing" cards
    nowShowing(),
    library,
    downloaded,
    mine,
  })

  local children = { ui.row({ align = "center", gap = 8 }, headerContent), browse }
  if view == "settings" then
    table.insert(children, settingsView())
  end
  panel.render(ui.column({ flexGrow = 1, gap = 12, align = "stretch" }, children))
  if (os.clock() - started) * 1000 > SPINNER_MAX_RENDER_MS then
    renderSlow = true
  end
  if spinnerShown and not renderSlow then
    panel.setNeedsFrameTick(true) -- keep the spinner turning
  end
end

-- ── Callbacks ───────────────────────────────────────────────────────────────

function onModeChanged(index, _text)
  local newIndex = (tonumber(index) or 0) + 1
  if newIndex < 1 or newIndex > #MODES then
    return
  end
  modeIndex = newIndex
  errorMessage = ""
  local m = mode()
  if m == "album" then
    if #albums == 0 then
      loadAlbums()
    end
    if albumId ~= "" then
      runSearch()
      return
    end
  elseif m == "recent" or m == "random" then
    runSearch()
    return
  end
  persist()
  render()
end

function onQueryChanged(value)
  query = value
end

function onQuerySubmit(value)
  query = value
  runSearch()
end

function onSearchClicked()
  runSearch()
end

function onAlbumChanged(index, _text)
  local album = visibleAlbums()[(tonumber(index) or -1) + 1]
  if album == nil then
    return
  end
  albumId = album.id
  runSearch()
end

-- `connector` is set when a "Now showing" card is clicked (click it again to go
-- back to all monitors).
function onTargetChanged(index, _text, connector)
  local keys = targetOptions()
  local key = keys[(tonumber(index) or 0) + 1]
  if connector ~= nil then
    key = if target == connector then common.ALL_OUTPUTS else connector
  end
  if key == nil then
    return
  end
  target = key
  refreshCurrent()
  if RESOLUTIONS[resolutionIndex].key == "monitor" or ASPECTS[aspectIndex].key == "monitor" then
    onFiltersChanged() -- "match my monitor" filters follow the chosen monitor
    return
  end
  persist()
  render()
end

function onResultsScroll(offset, maxOffset)
  local o = tonumber(offset) or 0
  local m = tonumber(maxOffset) or 0
  if m > 0 and m - o < LOAD_MORE_THRESHOLD then
    loadMore()
  end
end

function onLoadMore()
  loadMore()
end

function onTestConnectionClicked()
  checkConnection(true)
end

-- Back to the grid; refresh it if album visibility changed meanwhile.
local function leaveSettings()
  view = "browse"
  if hiddenAlbumsChanged then
    hiddenAlbumsChanged = false
    if hasSearched and not (modeNeedsQuery() and noctalia.string.trim(query) == "") and not (mode() == "album" and albumId == "") then
      runSearch()
      return
    end
  end
  render()
end

function onSettingsPageClicked()
  if view == "settings" then
    leaveSettings()
    return
  end
  view = "settings"
  if #albums == 0 then
    loadAlbums()
  end
  render()
end

function onFavoritesToggled()
  favoritesOnly = not favoritesOnly
  persist()
  if hasSearched and not (modeNeedsQuery() and noctalia.string.trim(query) == "") and not (mode() == "album" and albumId == "") then
    runSearch()
  else
    render()
  end
end

-- Global so the swatch closures (defined above it) can reach it.
function onFiltersChanged()
  persist()
  if hasSearched and not (modeNeedsQuery() and noctalia.string.trim(query) == "") and not (mode() == "album" and albumId == "") then
    runSearch()
  else
    render()
  end
end

function onColorAnyClicked()
  colorFilter = ""
  onFiltersChanged()
end

function onResolutionChanged(index, _text)
  local newIndex = (tonumber(index) or 0) + 1
  if RESOLUTIONS[newIndex] == nil then
    return
  end
  resolutionIndex = newIndex
  onFiltersChanged()
end

function onResolutionModeChanged()
  resMode.library = resMode.next(resMode.library)
  if RESOLUTIONS[resolutionIndex].key == "any" then
    persist() -- nothing to search again: only the labels change
    render()
  else
    onFiltersChanged()
  end
end

function onAspectChanged(index, _text)
  local newIndex = (tonumber(index) or 0) + 1
  if ASPECTS[newIndex] == nil then
    return
  end
  aspectIndex = newIndex
  onFiltersChanged()
end

function onClearFiltersClicked()
  colorFilter = ""
  resolutionIndex = 1
  aspectIndex = 1
  libraryTypeIndex = LIBRARY_TYPE_DEFAULT
  onFiltersChanged()
end

function onLibraryTypeChanged(index, _text)
  local newIndex = (tonumber(index) or 0) + 1
  if TYPES[newIndex] == nil or newIndex == libraryTypeIndex then
    return
  end
  libraryTypeIndex = newIndex
  onFiltersChanged()
end

function onSortChanged(index, _text)
  local newIndex = (tonumber(index) or 0) + 1
  if SORTS[newIndex] == nil then
    return
  end
  sortIndex = newIndex
  persist()
  render()
end

function onSortDirectionClicked()
  sortReversed = not sortReversed
  persist()
  render()
end

function onShowAllAlbums()
  hiddenAlbums = {}
  hiddenAlbumsChanged = true
  persist()
  render()
end

function onHideAllAlbums()
  for _, album in ipairs(albums) do
    hiddenAlbums[album.id] = true
  end
  hiddenAlbumsChanged = true
  persist()
  render()
end

function onReloadAlbums()
  albums = {}
  loadAlbums()
end

function onBackClicked()
  leaveSettings()
end

function onRefreshClicked()
  if tab == "downloaded" then
    loadLocal()
  elseif tab == "mine" then
    loadMine()
  end
  connection = nil
  checkConnection(false)
  if mode() == "album" then
    albums = {}
    loadAlbums()
  end
  if hasSearched then
    runSearch()
  end
end

function onOpenMineClicked()
  setTab("downloaded")
end

function onSettingsClicked()
  panel.close()
  noctalia.openSettings()
end

function onCloseClicked()
  panel.close()
end

-- ── Lifecycle ───────────────────────────────────────────────────────────────

local function restoreUiState()
  local saved = common.loadUiState()
  for i, m in ipairs(MODES) do
    if m == saved.mode then
      modeIndex = i
    end
  end
  favoritesOnly = saved.favoritesOnly == true
  for i, key in ipairs(TYPES) do
    if saved.libraryType == key then
      libraryTypeIndex = i
    end
    if saved.wallType == key then
      wallTypeIndex = i
    end
  end
  if saved.libraryType == nil and saved.media == "videos" then
    libraryTypeIndex = 3 -- the 1.27 development "Videos" button
  end
  localStarsOnly = saved.downloadedFavoritesOnly == true
  if saved.mode == "favorites" then
    -- The old Favorites mode is now Recent + the Favorites toggle.
    modeIndex = table.find(MODES, "recent") or 1
    favoritesOnly = true
  end
  for i, key in ipairs(SORTS) do
    if key == saved.sort then
      sortIndex = i
    end
  end
  sortReversed = saved.sortReversed == true
  for i, key in ipairs(SORTS.wall) do
    if saved.wallSort == key then
      wallSortIndex = i
    end
  end
  wallSortReversed = saved.wallSortReversed == true
  wallColor = if type(saved.wallColor) == "string" then saved.wallColor else ""
  for i, r in ipairs(RESOLUTIONS) do
    if saved.wallResolution == r.key then
      wallResIndex = i
    end
  end
  for i, a in ipairs(ASPECTS) do
    if saved.wallAspect == a.key then
      wallAspectIndex = i
    end
  end
  previewMode = if saved.previewMode == "monitor" then "monitor" else "photo"
  tab = if saved.tab == "downloaded" or saved.tab == "mine" then saved.tab else "library"
  showSystem = saved.showSystem == true or saved.tab == "mine"
  if tab == "mine" then
    tab = "downloaded" -- the system list is part of My wallpapers now
  end
  lastMineView = "downloaded"
  colorFilter = ""
  for _, entry in ipairs(COLORS) do
    if entry.key == saved.color then
      colorFilter = entry.key
    end
  end
  for i, r in ipairs(RESOLUTIONS) do
    if r.key == saved.resolution then
      resolutionIndex = i
    end
  end
  resMode.library = resMode.read(if saved.resolutionMode ~= nil then saved.resolutionMode else saved.resolutionExact)
  resMode.wall = resMode.read(if saved.wallResolutionMode ~= nil then saved.wallResolutionMode else saved.wallResolutionExact)
  for i, a in ipairs(ASPECTS) do
    if a.key == saved.aspect then
      aspectIndex = i
    end
  end
  hiddenAlbums = {}
  if type(saved.hiddenAlbums) == "table" then
    for _, id in ipairs(saved.hiddenAlbums) do
      if type(id) == "string" then
        hiddenAlbums[id] = true
      end
    end
  end
  if type(saved.query) == "string" then
    query = saved.query
  end
  if type(saved.albumId) == "string" then
    albumId = saved.albumId
  end
  if type(saved.target) == "string" then
    target = saved.target
  end
end

local function validateTarget()
  if target == common.ALL_OUTPUTS then
    return
  end
  for _, output in ipairs(common.outputs()) do
    if output.name == target then
      return
    end
  end
  target = common.ALL_OUTPUTS -- the saved monitor is no longer connected
end

restoreUiState()

-- "Set as wallpaper" inside the preview overlay.
noctalia.state.watch("previewApplied", function(value)
  if type(value) ~= "table" then
    return
  end
  if type(value.paths) == "table" and value.paths[common.ALL_OUTPUTS] == nil then
    -- Per-monitor files (crop edits in the preview).
    for connector, path in pairs(value.paths) do
      rememberApplied(connector, path, value)
    end
  else
    rememberApplied(value.target, value.path, value)
  end
  refreshCurrent()
  if value.target == target then
    currentId = value.id
  end
  render()
end)

-- The service started or stopped a video wallpaper: "Now showing" and the tile
-- marks follow.
-- A download's progress changed (common.runDownload): tiles show "12.3 / 50.0 MB".
noctalia.state.watch("appliedHistory", function(_value)
  if tab ~= "library" and SORTS.wall[wallSortIndex] == "applied" then
    render()
  end
end)

noctalia.state.watch("downloadProgress", function(_value)
  render() -- tiles and My wallpapers' download tiles (updates are throttled)
end)

-- The preview's Download button saved an item: mark its tile, list it in My wallpapers.
noctalia.state.watch("libraryDownloaded", function(value)
  if type(value) == "table" and type(value.id) == "string" then
    downloadedIds[value.id] = downloadedIds[value.id] or true
    loadLocal()
  end
end)

noctalia.state.watch("live", function(value)
  local live = if type(value) == "table" then value else {}
  for connector, path in pairs(appliedPaths) do
    -- A video this panel applied that is no longer playing there: trust Noctalia again.
    if common.liveKind(path) ~= nil and live[connector] == nil then
      appliedPaths[connector] = nil
    end
  end
  refreshCurrent()
  render()
end)

noctalia.state.watch("previewMode", function(value)
  if value == "photo" or value == "monitor" then
    previewMode = value
    persist()
  end
end)

-- Favorite toggled in the preview overlay (or here; harmless then).
noctalia.state.watch("favoriteChanged", function(value)
  if type(value) ~= "table" or type(value.id) ~= "string" then
    return
  end
  markFavorite(value.id, value.favorite == true)
  render()
end)

function onOpen(_context)
  if common.finishUpdateIfStale() then
    return -- the plugin reloads in a moment (the panel closes with it)
  end
  closeButton = noctalia.getSetting("shell.show_close_buttons") ~= false
  appliedPaths = {} -- the shell's own wallpaper paths have caught up by now
  wallLimit = WALL_PAGE
  validateTarget()
  refreshCurrent()
  -- A freshly loaded script has little CPU budget left; start work on the next frame.
  needsInitialLoad = true
  panel.setNeedsFrameTick(true)
  render() -- deferred: the first frame builds the tree with a fresh budget
end

-- Albums and the first results, once the server has answered.
function startRemoteLoad()
  if #albums == 0 then
    loadAlbums() -- needed by both the album picker and the settings page
  end
  if hasSearched and view == "browse" and resultsHiddenKey ~= table.concat(hiddenAlbumIds(), ",") then
    hiddenAlbumsChanged = false
    runSearch() -- results predate a change to hidden albums
    return
  end
  if not hasSearched then
    -- First open: show something straight away.
    if (modeNeedsQuery() and noctalia.string.trim(query) == "") or (mode() == "album" and albumId == "") then
      modeIndex = table.find(MODES, "recent") or 1
    end
    runSearch()
  end
end

function onRetryConnection()
  offline = nil
  errorMessage = ""
  infoRequested = {}
  checkConnection(false, function(ok)
    if ok then
      if hasSearched and #results == 0 then
        runSearch()
      end
      startRemoteLoad()
    end
  end)
end

local function frameTick(deltaMs)
  if spinnerShown then
    spinnerElapsed += tonumber(deltaMs) or 16
    if spinnerElapsed >= SPINNER_FRAME_MS then
      spinnerElapsed = 0
      spinnerIndex += 1
      render() -- re-arms the tick while a spinner is still shown
    else
      panel.setNeedsFrameTick(true)
    end
  end
  if pendingClick ~= nil then
    if nowMs() - pendingClick.at > DOUBLE_CLICK_MS then
      local click = pendingClick
      pendingClick = nil
      click.single()
    else
      panel.setNeedsFrameTick(true) -- keep waiting for a possible second click
    end
  end
  if not needsInitialLoad then
    return
  end
  needsInitialLoad = false
  loadLocal() -- also gives the Downloaded tab its count
  loadMine() -- and My wallpapers its count
  -- Real monitor resolutions for the strip, the monitor picker and "my monitor" filters.
  common.loadModes(function()
    render()
  end)
  if not common.configured() then
    render()
    return
  end
  -- Check the server first (fails within seconds when it is down); only then
  -- load albums and results, so an unreachable server costs one request.
  checkConnection(false, function(ok)
    if ok then
      startRemoteLoad()
    end
  end)
end

function onFrameTick(deltaMs)
  panel.setNeedsFrameTick(false)
  -- Spread the start-up over frames, each its own callback: frame 1 draws the panel,
  -- frame 2 starts the loads, frame 3 draws what they changed.
  if needsInitialLoad and renderDirty then
    renderNow()
    panel.setNeedsFrameTick(true)
    return
  end
  local startingUp = needsInitialLoad
  frameTick(deltaMs)
  if renderDirty then
    if startingUp then
      panel.setNeedsFrameTick(true) -- rebuild next frame, not on top of the loads
    else
      renderNow() -- at most one rebuild per frame, whatever changed above
    end
  end
end
