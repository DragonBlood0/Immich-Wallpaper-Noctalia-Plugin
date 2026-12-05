--!nonstrict
-- Full-screen photo preview (a [[layer]] entry, plugin_api 36).
--
-- The browser panel publishes the photo in noctalia.state "preview" and calls
-- noctalia.layer.show("preview"); the host then runs a fresh copy of this script on
-- the focused output. The photo zooms in from its thumbnail, is swapped for the
-- full-resolution file once the helper has fetched it, and is shown at its real
-- pixel size (1 photo pixel = 1 screen pixel) unless that does not fit the screen.
-- "On monitor" view draws the target monitor (its real aspect ratio) with the photo
-- filled the way Noctalia's wallpaper fill mode will fill it, plus how much gets
-- cropped and whether it is upscaled. Click anywhere outside the buttons to close.
--
-- Crop editor (crop button): zoom and pan the photo inside the monitor's aspect
-- ratio. Each change is rendered by the helper (Pillow) from a downscaled copy; on
-- apply the downloaded original is cropped to the monitor's exact resolution and that
-- file becomes the wallpaper. Edits are per monitor (tabs when applying to all).

local common = require("./common.luau")
local tr = common.tr

local OPEN_MS = 240
local CLOSE_MS = 160
local MARGIN = 40 -- logical px kept free around the photo
local BAR_HEIGHT = 56 -- info bar under the photo, plus gap
local TABS_HEIGHT = 50 -- monitor picker above the monitor view, plus gap
local STAND_HEIGHT = 0 -- (no stand drawn under the monitor view)
local BEZEL = 12
local EDIT_HEIGHT = 104 -- editor toolbars (crop + upscale) under the monitor, plus gaps
local BOX_PAD = 10 -- padding of the editor's combined box
local ZOOM_MAX = 5
local PREVIEW_MAX_W = 1920 -- live crop previews are rendered at most this wide

local data = noctalia.state.get("preview")
local progress = 0 -- 0 = collapsed, 1 = fully open
local closing = false
local applying = false
local appliedOk = false
local favoriting = false
local confirmingUnfav = false -- "Remove from favorites?" shown in the bar
local viewMode = if data ~= nil and data.viewMode == "monitor" then "monitor" else "photo"
local fitMonitor = nil -- connector picked in the monitor view (when applying to all)
local targetOverride = nil -- monitor (or all) picked with "Apply to" in the editor
-- crop editor
local editing = false
-- Live crop stream: a helper process ("stream") renders the crop into a
-- ui.pixelStream, which also gives us mouse drag (pan) and wheel (zoom) events.
local streamRunning = false
local streamFailed = false
local drag = nil -- { x, y, px, py } at the start of a left-drag on the monitor
local pointerX, pointerY = 0.5, 0.5 -- last pointer position over the monitor (0..1)
local stopStream -- defined with the crop editor below
-- Upscayl: upscale the photo before cropping / applying.
local upscaylInfo = nil -- { available, models } once asked
local upscaylLoading = false
local upscaleModel = noctalia.state.get("upscaylModel") or "upscayl-standard-4x"
local upscaleScale = nil -- 2, 3 or 4; nil = pick from what the monitor needs
local upscaling = false
local upscaleError = nil
local upscaled = nil -- { path, width, height, scale, model, orig = { path, localPath, width, height } }
local edits = {} -- connector -> { zoom, px, py }
local editImages = {} -- connector -> rendered preview of that crop
local renderBusy = {} -- connector -> true while the helper renders
local renderPending = {} -- connector -> true: render again when the current one ends
local renderSeq = 0
local editError = nil

-- Opened by clicking a photo whose shape doesn't match the monitor: start in the
-- crop editor. The crop starts centered at 100% (what Noctalia would show anyway).
local function beginEditingFromData()
  if data ~= nil and data.startEditing == true then
    viewMode = "monitor"
    editing = true
  end
end
beginEditingFromData()
-- Decoding a large photo (a 2300x4096 portrait takes ~300 ms) stalls the frame it
-- happens in, so the full-resolution file is only swapped in once the zoom-in has
-- finished; the animation itself runs on the small thumbnail.
local fullShown = false
local render -- defined below; close/apply re-render

local function easeOutCubic(t)
  local inv = 1 - t
  return 1 - inv * inv * inv
end

local function easeInCubic(t)
  return t * t * t
end

local function thisOutput()
  local name = layer.outputName()
  for _, output in ipairs(noctalia.outputs()) do
    if output.name == name then
      return output
    end
  end
  return noctalia.outputs()[1]
end

-- Monitors with their real pixel size, as measured by the panel: { name, width, height }.
local function monitors()
  return if data ~= nil and type(data.monitors) == "table" then data.monitors else {}
end

-- Physical pixels per logical px. The shell only reports an integer scale, which is
-- wrong with fractional scaling, so prefer the panel's measured pixel size.
local function realScale(output)
  if output == nil then
    return 1
  end
  for _, mon in ipairs(monitors()) do
    if mon.name == output.name and (output.width or 0) > 0 and (mon.width or 0) > 0 then
      return mon.width / output.width
    end
  end
  return output.scaleFactor or output.scale or 1
end

-- Fully open size of the photo in logical px: its real pixel size, scaled down
-- (never up) to fit the screen.
local function targetSize(output)
  local screenW = output and output.width or 1920
  local screenH = output and output.height or 1080
  local scale = realScale(output)
  local photoW = (data and data.width or 0)
  local photoH = (data and data.height or 0)
  if photoW <= 0 or photoH <= 0 then
    photoW, photoH = 1600, 900
  end
  local w = photoW / scale
  local h = photoH / scale
  local maxW = screenW - 2 * MARGIN
  local maxH = screenH - 2 * MARGIN - BAR_HEIGHT
  local fit = math.min(1, maxW / w, maxH / h)
  return math.floor(w * fit), math.floor(h * fit), fit >= 0.999
end

local function close()
  if closing then
    return
  end
  closing = true
  layer.setNeedsFrameTick(true)
end

-- Clicks on the backdrop / photo close the preview, except while editing a crop.
local function backgroundClick()
  if editing then
    return
  end
  close()
end

local function fillColor()
  local bg = noctalia.getSetting("wallpaper.fill_color")
  return if type(bg) == "string" and bg ~= "" then bg else "#000000"
end

local function fmt(n)
  return string.format("%.4f", n)
end

-- Identifies the previewed photo: the Immich id, or the file path for one of the
-- user's own wallpapers (which have no Immich id).
local function photoKey(d)
  if d == nil then
    return nil
  end
  return d.key or d.id
end

-- Folder and file-name prefix for a crop of this photo. Immich photos keep the
-- "immich_<id>" prefix (so the panel still recognizes them) in the download folder;
-- the user's own wallpapers are cropped into a hidden .crops folder next to them.
local function cropTarget(connector)
  if type(data.cropDir) == "string" and data.cropDir ~= "" then
    return data.cropDir, `{data.cropStem}_crop-{connector}-`
  end
  return common.downloadDir(), `immich_{data.id}_crop-{connector}-`
end

-- Applies the photo; monitors with a crop edit get their own cropped file.
local function applyWithEdits(onDone)
  local id = data.id
  local targetName = data.target or common.ALL_OUTPUTS
  local names = {}
  if targetName == common.ALL_OUTPUTS then
    for _, mon in ipairs(monitors()) do
      table.insert(names, mon.name)
    end
  else
    table.insert(names, targetName)
  end
  local anyEdit = false
  for _, name in ipairs(names) do
    if edits[name] ~= nil then
      anyEdit = true
    end
  end
  if not anyEdit and type(data.localPath) == "string" then
    -- A downloaded file from the Downloaded tab: use it as is.
    common.setWallpaper(data.localPath, targetName)
    onDone(true, { [targetName] = data.localPath }, data.localPath)
    return
  end
  if not anyEdit then
    common.applyAsset(id, targetName, function(ok, err, path)
      onDone(ok, if ok then { [targetName] = path } else nil, path)
    end)
    return
  end

  local monByName = {}
  for _, mon in ipairs(monitors()) do
    monByName[mon.name] = mon
  end
  -- Crops start from the downloaded file when previewing one, else the original.
  local getSource = if type(data.localPath) == "string"
    then function(cb) cb({ path = data.localPath }) end
    else function(cb) common.downloadAsset(id, cb) end
  getSource(function(dl)
    if dl.error ~= nil then
      noctalia.notifyError(tr("title"), tr("errors.apply_failed", { error = dl.error }))
      onDone(false)
      return
    end
    local paths = {}
    local remaining = #names
    local failed = false
    local function finish()
      remaining -= 1
      if remaining == 0 then
        onDone(not failed, paths, dl.path)
      end
    end
    for _, name in ipairs(names) do
      local edit = edits[name]
      local mon = monByName[name]
      if edit == nil or mon == nil then
        common.setWallpaper(dl.path, name)
        paths[name] = dl.path
        finish()
      else
        local folder, prefix = cropTarget(name)
        local out = `{folder}/{prefix}{math.floor(edit.zoom * 1000)}-{math.floor(edit.px * 1000)}-{math.floor(edit.py * 1000)}.jpg`
        common.runHelper({
          "crop", "--src", dl.path, "--out", out,
          "--ratio", fmt(mon.width / mon.height),
          "--zoom", fmt(edit.zoom), "--px", fmt(edit.px), "--py", fmt(edit.py),
          "--width", tostring(mon.width), "--height", tostring(mon.height),
          "--fill", fillColor(), "--quality", "94",
          "--replace-prefix", prefix,
        }, function(res)
          if res.error ~= nil then
            failed = true
            noctalia.notifyError(tr("title"), tr("errors.crop_failed", { error = res.error }))
          else
            common.setWallpaper(res.path, name)
            paths[name] = res.path
          end
          finish()
        end)
      end
    end
  end)
end

local function apply()
  if data == nil or applying then
    return
  end
  applying = true
  render()
  local id = data.id
  local applied = data
  applyWithEdits(function(ok, paths, path)
    applying = false
    appliedOk = ok == true
    if ok then
      editing = false
      stopStream()
      noctalia.state.set("previewApplied", {
        id = id,
        target = applied.target,
        path = path,
        paths = paths,
        name = applied.name,
        thumb = applied.thumb,
        width = applied.width,
        height = applied.height,
        at = noctalia.nowMs and noctalia.nowMs() or os.clock(),
      })
      close()
    else
      render()
    end
  end)
end

-- Heart in the info bar: favorite / unfavorite in Immich (the panel follows via the
-- shared "favoriteChanged" state).
local function toggleFavorite()
  if data == nil or favoriting then
    return
  end
  confirmingUnfav = false
  local id = data.id
  local want = not data.favorite
  favoriting = true
  -- Also update the shared entry, so the panel's later "full-size file ready" update
  -- (a copy of that entry) does not bring the old heart back.
  local function publish(favorite)
    if data ~= nil and data.id == id then
      data = table.clone(data) -- tables from noctalia.state may be read-only
      data.favorite = favorite
    end
    local current = noctalia.state.get("preview")
    if current ~= nil and current.id == id then
      local updated = table.clone(current)
      updated.favorite = favorite
      noctalia.state.set("preview", updated)
    end
  end
  publish(want)
  render()
  common.setFavorite(id, want, function(_ok, favorite)
    favoriting = false
    publish(favorite)
    render()
  end)
end

-- Heart click: favoriting is immediate, unfavoriting asks first.
local function onHeart()
  if data == nil or favoriting then
    return
  end
  if data.favorite then
    confirmingUnfav = true
    render()
    return
  end
  toggleFavorite()
end

local function cancelUnfav()
  confirmingUnfav = false
  render()
end

local function setViewMode(mode)
  viewMode = mode
  noctalia.state.set("previewMode", mode) -- the panel remembers it for next time
  render()
end

-- ── Monitor view ────────────────────────────────────────────────────────────

-- The monitor the photo is previewed on: the apply target, or (applying to all) the
-- one picked in the tabs, defaulting to the monitor this overlay is on.
local function fitTarget()
  local list = monitors()
  local want = if data.target ~= nil and data.target ~= common.ALL_OUTPUTS then data.target else (fitMonitor or layer.outputName())
  for _, mon in ipairs(list) do
    if mon.name == want then
      return mon
    end
  end
  return list[1]
end

local FIT_BY_MODE = { crop = "cover", fit = "contain", stretch = "stretch" }

local function fillMode()
  local mode = noctalia.getSetting("wallpaper.fill_mode")
  return if type(mode) == "string" and mode ~= "" then mode else "crop"
end

-- One-line summary of how the photo lands on the monitor, and its color.
local function fitSummary(mon, mode)
  local pw, ph = data.width or 0, data.height or 0
  if pw <= 0 or ph <= 0 or mon == nil then
    return "", "on_surface_variant"
  end
  local W, H = mon.width, mon.height
  local photoRatio, screenRatio = pw / ph, W / H
  local parts = {}
  local scale
  if mode == "fit" then
    scale = math.min(W / pw, H / ph)
    local bars = math.abs(1 - math.min(photoRatio, screenRatio) / math.max(photoRatio, screenRatio))
    if bars < 0.01 then
      table.insert(parts, tr("fit.exact"))
    elseif photoRatio > screenRatio then
      table.insert(parts, tr("fit.bars_top_bottom"))
    else
      table.insert(parts, tr("fit.bars_sides"))
    end
  elseif mode == "stretch" then
    scale = math.max(W / pw, H / ph)
    local distortion = math.abs(photoRatio / screenRatio - 1)
    if distortion < 0.01 then
      table.insert(parts, tr("fit.exact"))
    else
      table.insert(parts, tr("fit.stretched", { percent = math.floor(distortion * 100 + 0.5) }))
    end
  else
    scale = math.max(W / pw, H / ph)
    local cut
    if photoRatio > screenRatio then
      cut = 1 - screenRatio / photoRatio
    else
      cut = 1 - photoRatio / screenRatio
    end
    if cut < 0.01 then
      table.insert(parts, tr("fit.exact"))
    elseif photoRatio > screenRatio then
      table.insert(parts, tr("fit.crop_sides", { percent = math.floor(cut * 100 + 0.5) }))
    else
      table.insert(parts, tr("fit.crop_top_bottom", { percent = math.floor(cut * 100 + 0.5) }))
    end
    if mode ~= "crop" then
      table.insert(parts, tr("fit.approx", { mode = mode }))
    end
  end
  -- (No "upscaled" warning here: it read like the Upscale button's state.)
  return table.concat(parts, " · "), "on_surface_variant"
end

-- ── Crop editor ─────────────────────────────────────────────────────────────

-- Smallest zoom: 100% = the photo exactly fills the monitor's aspect ratio. Zooming
-- out further would leave empty bars, so it isn't allowed.
local ZOOM_MIN = 1

local function editFor(mon)
  return edits[mon.name] or { zoom = 1, px = 0.5, py = 0.5 }
end

-- Size of the monitor's screen area in logical px (without the open animation).
local function screenArea(screenW, screenH, mon, showTabs)
  local ratio = if mon ~= nil and mon.height > 0 then mon.width / mon.height else 16 / 9
  local maxW = screenW - 2 * MARGIN - 2 * BEZEL
  local maxH = screenH - 2 * MARGIN - BAR_HEIGHT - STAND_HEIGHT - 2 * BEZEL
    - TABS_HEIGHT * (if showTabs == true then 1 elseif type(showTabs) == "number" then showTabs else 0)
    - (if editing then EDIT_HEIGHT else 0)
  -- Leave some room around it so it still reads as a monitor on an ultrawide.
  local innerW = math.min(maxW, screenW * 0.8, maxH * ratio)
  return innerW, innerW / ratio
end

-- Renders the live preview of `mon`'s crop. One render per monitor at a time; the
-- newest settings win when slider changes arrive faster than renders finish.
local function requestRender(mon)
  if data == nil or mon == nil or type(data.path) ~= "string" or data.path == "" then
    return
  end
  if renderBusy[mon.name] then
    renderPending[mon.name] = true
    return
  end
  renderBusy[mon.name] = true
  renderSeq += 1
  local edit = editFor(mon)
  local output = thisOutput()
  local areaW = screenArea(output and output.width or 1920, output and output.height or 1080, mon, false)
  local outW = math.max(64, math.min(PREVIEW_MAX_W, math.floor(areaW * realScale(output))))
  local outH = math.max(16, math.floor(outW * mon.height / mon.width))
  -- Live previews are keyed by a safe token (paths can contain anything).
  local token = string.gsub(tostring(photoKey(data)), "[^%w%-]", "_")
  local prefix = `{token}-{mon.name}-`
  local id = photoKey(data)
  common.runHelper({
    "crop", "--src", data.path, "--work", "--quality", "82",
    "--out", `{common.cacheDir()}/edit/{prefix}{renderSeq}.jpg`,
    "--ratio", fmt(mon.width / mon.height),
    "--zoom", fmt(edit.zoom), "--px", fmt(edit.px), "--py", fmt(edit.py),
    "--width", tostring(outW), "--height", tostring(outH),
    "--fill", fillColor(),
    "--replace-prefix", prefix,
  }, function(res)
    renderBusy[mon.name] = nil
    if data == nil or photoKey(data) ~= id then
      return -- another photo meanwhile
    end
    if res.error ~= nil then
      editError = res.error
    else
      editError = nil
      editImages[mon.name] = res.path
    end
    if renderPending[mon.name] then
      renderPending[mon.name] = nil
      requestRender(mon)
    end
    render()
  end)
end

local function streamFiles()
  local dir = noctalia.pluginDataDir()
  if dir == nil then
    return nil, nil
  end
  return dir .. "/crop.sock", dir .. "/crop-params.json"
end

local function streamActive()
  return editing and not streamFailed and data ~= nil and type(data.path) == "string" and data.path ~= ""
end

-- Writes the crop the stream should show (the helper polls this file) and starts the
-- helper if needed. Frames are rendered at most PREVIEW_MAX_W wide.
local function writeStreamParams(mon)
  if not streamActive() or mon == nil then
    return
  end
  local sock, params = streamFiles()
  if sock == nil then
    return
  end
  local edit = editFor(mon)
  local output = thisOutput()
  local areaW = screenArea(output and output.width or 1920, output and output.height or 1080, mon, false)
  local outW = math.max(64, math.min(PREVIEW_MAX_W, math.floor(areaW * realScale(output))))
  local outH = math.max(16, math.floor(outW * mon.height / mon.width))
  noctalia.writeFile(params, noctalia.json.encode({
    src = data.path,
    ratio = mon.width / mon.height,
    zoom = edit.zoom,
    px = edit.px,
    py = edit.py,
    width = outW,
    height = outH,
    fill = fillColor(),
  }) or "{}")
  if not streamRunning then
    streamRunning = true
    common.runHelperDetached({ "stream", "--socket", sock, "--params", params }, function(res)
      streamRunning = false
      if res.error ~= nil then
        streamFailed = true -- fall back to rendered images
        editError = res.error
        render()
      elseif streamActive() then
        writeStreamParams(fitTarget()) -- ended while still editing (raced a stop): restart
      end
    end, 1000)
  end
end

stopStream = function()
  drag = nil
  local _, params = streamFiles()
  if params ~= nil and streamRunning then
    noctalia.writeFile(params, '{"quit":true}')
  end
end

-- Leaves the crop editor; the monitor then shows a rendered image of each crop.
local function stopEditing()
  if not editing then
    return
  end
  editing = false
  stopStream()
  for _, mon in ipairs(monitors()) do
    if edits[mon.name] ~= nil then
      requestRender(mon)
    end
  end
end

-- Stores an edit. While the stream runs it updates live; otherwise (or with
-- renderNow) the helper renders a still image of the crop.
local function storeEdit(mon, edit, rerender)
  edits[mon.name] = edit
  if streamActive() then
    writeStreamParams(mon)
  else
    requestRender(mon)
  end
  if rerender ~= false then
    render()
  end
end

local function setEdit(mon, field, value)
  local edit = table.clone(editFor(mon))
  edit[field] = value
  storeEdit(mon, edit)
end

-- Photo size in the same units as the crop (only the aspect ratio matters).
local function photoSize()
  local pw, ph = data.width or 0, data.height or 0
  if pw <= 0 or ph <= 0 then
    return 1600, 900
  end
  return pw, ph
end

-- Crop window size and free travel (photo px) for a zoom on `mon`.
local function cropWindow(mon, zoom)
  local sw, sh = photoSize()
  local r = mon.width / mon.height
  local cw = math.min(sw, sh * r) / zoom
  local ch = cw / r
  return cw, ch, sw - cw, sh - ch
end

-- Drag: the photo follows the pointer.
local function dragTo(mon, x, y)
  if drag == nil then
    return
  end
  local edit = table.clone(editFor(mon))
  local cw, ch, travelX, travelY = cropWindow(mon, edit.zoom)
  if travelX > 1 then
    edit.px = math.clamp(drag.px - (x - drag.x) * cw / travelX, 0, 1)
  end
  if travelY > 1 then
    edit.py = math.clamp(drag.py - (y - drag.y) * ch / travelY, 0, 1)
  end
  storeEdit(mon, edit, false) -- the UI catches up on release
end

-- Wheel: zoom around the pointer, so the spot under it stays put.
local function zoomAt(mon, steps, x, y)
  local edit = table.clone(editFor(mon))
  local newZoom = math.clamp(edit.zoom * (1.1 ^ -steps), ZOOM_MIN, ZOOM_MAX)
  if math.abs(newZoom - edit.zoom) < 0.0001 then
    return
  end
  local cw, ch, travelX, travelY = cropWindow(mon, edit.zoom)
  local photoX = travelX * edit.px + x * cw
  local photoY = travelY * edit.py + y * ch
  local ncw, nch, ntx, nty = cropWindow(mon, newZoom)
  edit.zoom = newZoom
  edit.px = if ntx > 1 then math.clamp((photoX - x * ncw) / ntx, 0, 1) else 0.5
  edit.py = if nty > 1 then math.clamp((photoY - y * nch) / nty, 0, 1) else 0.5
  storeEdit(mon, edit)
end

local function setZoom(mon, zoom)
  setEdit(mon, "zoom", math.clamp(zoom, ZOOM_MIN, ZOOM_MAX))
end

local function startEditing(mon)
  if viewMode ~= "monitor" then
    setViewMode("monitor")
  end
  editing = true -- (the Upscale row looks for Upscayl when it first shows)
  if mon ~= nil and edits[mon.name] == nil then
    edits[mon.name] = { zoom = 1, px = 0.5, py = 0.5 }
  end
  if streamActive() then
    writeStreamParams(mon)
  elseif mon ~= nil then
    requestRender(mon)
  end
  render()
end

local function resetEdit(mon)
  edits[mon.name] = nil
  editImages[mon.name] = nil
  writeStreamParams(mon) -- back to the centered 100% crop
  render()
end

-- ── Upscayl ──────────────────────────────────────────────────────────────────

local function loadUpscaylInfo()
  if upscaylInfo ~= nil or upscaylLoading then
    return
  end
  upscaylLoading = true
  common.runHelper({ "upscayl-info" }, function(res)
    upscaylLoading = false
    upscaylInfo = if res.error ~= nil then { available = false, models = {} } else res
    render()
  end)
end

local function modelLabel(name)
  local words = {}
  for word in string.gmatch((string.gsub(name, "%-%d+x$", "")), "[^%-]+") do
    table.insert(words, string.upper(string.sub(word, 1, 1)) .. string.sub(word, 2))
  end
  return table.concat(words, " ")
end

-- Size of the photo before any upscale.
local function originalSize()
  if upscaled ~= nil then
    return upscaled.orig.width or 0, upscaled.orig.height or 0
  end
  return data.width or 0, data.height or 0
end

-- Smallest scale that gives the monitor real pixels at the current zoom.
local function neededScale(mon)
  local pw, ph = originalSize()
  if mon == nil or pw <= 0 or ph <= 0 then
    return 2
  end
  local edit = editFor(mon)
  local baseW = math.min(pw, ph * mon.width / mon.height)
  local factor = mon.width * edit.zoom / baseW
  return math.clamp(math.ceil(factor - 0.05), 2, 4)
end

-- Puts the upscaled file in place of the photo (or the original back).
local function useUpscaled(result)
  data = table.clone(data)
  if result == nil then
    if upscaled ~= nil then
      data.path, data.localPath = upscaled.orig.path, upscaled.orig.localPath
      data.width, data.height = upscaled.orig.width, upscaled.orig.height
    end
    upscaled = nil
  else
    local orig = if upscaled ~= nil then upscaled.orig else { path = data.path, localPath = data.localPath, width = data.width, height = data.height }
    upscaled = { key = photoKey(data), path = result.path, width = result.width, height = result.height, scale = result.scale, model = result.model, orig = orig }
    data.path, data.localPath = result.path, result.path
    data.width, data.height = result.width, result.height
  end
  -- Crops keep their zoom / position; show them from the new source.
  if streamActive() then
    writeStreamParams(fitTarget())
  end
  for _, m in ipairs(monitors()) do
    if edits[m.name] ~= nil and not (streamActive() and m.name == (fitTarget() or {}).name) then
      requestRender(m)
    end
  end
  render()
end

local function startUpscale(mon)
  if upscaling then
    return
  end
  local src = if upscaled ~= nil then upscaled.orig.path else data.path
  if type(src) ~= "string" or src == "" then
    return
  end
  local dir, stem
  if type(data.cropDir) == "string" and data.cropDir ~= "" then
    dir = string.match(data.cropDir, "^(.*)/[^/]+$") or data.cropDir
    stem = data.cropStem
  else
    dir, stem = common.downloadDir(), `immich_{data.id}`
  end
  local scale = upscaleScale or neededScale(mon)
  local model = upscaleModel
  local key = photoKey(data)
  upscaling = true
  upscaleError = nil
  render()
  common.runHelperDetached({ "upscale", "--src", src, "--dir", dir, "--stem", stem, "--model", model, "--scale", tostring(scale) }, function(res)
    upscaling = false
    if data == nil or photoKey(data) ~= key then
      return -- another photo by now
    end
    if res.error ~= nil then
      upscaleError = res.error
      render()
      return
    end
    useUpscaled({ path = res.path, width = res.width, height = res.height, scale = scale, model = model })
  end, 400)
end

local function upscaleToolbar(mon, width)
  local children = {
    ui.glyph({ name = "resize", size = 16, color = "on_surface_variant" }),
    ui.label({ text = tr("upscale.title"), fontSize = 12, color = "on_surface" }),
  }
  if upscaylInfo == nil then
    loadUpscaylInfo() -- also when the preview opened straight into the editor
    table.insert(children, ui.label({ text = tr("upscale.checking"), fontSize = 12, color = "on_surface_variant" }))
  elseif not upscaylInfo.available or #(upscaylInfo.models or {}) == 0 then
    table.insert(children, ui.label({ text = tr("upscale.missing"), fontSize = 12, color = "on_surface_variant", maxLines = 1, maxWidth = width - 200 }))
  else
    local models = upscaylInfo.models
    local modelIndex = table.find(models, upscaleModel)
    if modelIndex == nil then
      modelIndex = table.find(models, "upscayl-standard-4x") or 1
      upscaleModel = models[modelIndex]
    end
    local modelLabels = {}
    for _, name in ipairs(models) do
      table.insert(modelLabels, modelLabel(name))
    end
    local pw, ph = originalSize()
    local auto = neededScale(mon)
    local scaleLabels = {}
    for factor = 2, 4 do
      local text = ""
      if pw > 0 then
        text = `→ {pw * factor} × {ph * factor}`
      end
      if factor == auto and upscaleScale == nil then
        text ..= "  " .. tr("upscale.suggested")
      end
      table.insert(scaleLabels, text)
    end
    local scale = upscaleScale or auto
    local function pickModel(step)
      local i = ((modelIndex - 1 + step) % #models) + 1
      upscaleModel = models[i]
      noctalia.state.set("upscaylModel", upscaleModel)
      render()
    end
    table.insert(children, ui.button({
      key = "upscale-model",
      text = modelLabels[modelIndex],
      glyph = "chevron-right",
      variant = "ghost",
      controlSize = "sm",
      enabled = not upscaling and #models > 1,
      tooltip = tr("upscale.model_tooltip", { index = modelIndex, count = #models }),
      onClick = function()
        pickModel(1)
      end,
      onRightClick = function()
        pickModel(-1)
      end,
    }))
    for factor = 2, 4 do
      table.insert(children, ui.button({
        key = `upscale-x{factor}`,
        text = `{factor}×`,
        variant = if factor == scale then "secondary" else "ghost",
        selected = factor == scale,
        controlSize = "sm",
        enabled = not upscaling,
        tooltip = scaleLabels[factor - 1],
        onClick = function()
          upscaleScale = factor
          render()
        end,
      }))
    end
    if pw > 0 then
      table.insert(children, ui.label({ text = scaleLabels[scale - 1], fontSize = 12, color = "on_surface_variant" }))
    end
    table.insert(children, ui.button({
      key = "upscale-go",
      text = if upscaling then tr("upscale.working") else tr("upscale.button"),
      glyph = if upscaling then "loader-2" else "sparkles",
      variant = "secondary",
      controlSize = "sm",
      enabled = not upscaling,
      onClick = function()
        startUpscale(mon)
      end,
    }))
    local status, color = "", "on_surface_variant"
    if upscaling then
      status = tr("upscale.wait")
    elseif upscaleError ~= nil then
      status, color = upscaleError, "error"
    elseif upscaled ~= nil then
      status, color = tr("upscale.done", { scale = upscaled.scale, model = modelLabel(upscaled.model), width = upscaled.width, height = upscaled.height }), "primary"
    end
    table.insert(children, ui.label({ text = status, fontSize = 12, color = color, maxLines = 1, maxWidth = math.max(100, width - 900) }))
  end
  table.insert(children, ui.spacer({ flexGrow = 1 }))
  if upscaled ~= nil then
    table.insert(children, ui.button({
      key = "upscale-undo",
      text = tr("upscale.original"),
      glyph = "arrow-back-up",
      variant = "ghost",
      controlSize = "sm",
      enabled = not upscaling,
      onClick = function()
        useUpscaled(nil)
      end,
    }))
  end
  return ui.row({
    key = "upscale-bar",
    width = width,
    gap = 8,
    align = "center",
    paddingH = 2,
    paddingV = 2,
  }, children)
end

local function editToolbar(mon, width)
  local edit = editFor(mon)
  local function iconButton(key, glyph, tooltip, onClick)
    return ui.button({ key = key, glyph = glyph, variant = "ghost", controlSize = "sm", tooltip = tooltip, onClick = onClick })
  end
  local sliderW = math.max(120, math.floor((width - 520) / 3))
  return ui.row({
    key = "edit-bar",
    width = width,
    gap = 6,
    align = "center",
    paddingH = 2,
    paddingV = 2,
  }, {
    ui.button({ key = "zoom-out", glyph = "zoom-out", variant = "ghost", controlSize = "sm", tooltip = tr("edit.zoom_out"), enabled = edit.zoom > ZOOM_MIN + 0.001, onClick = function()
      setZoom(mon, edit.zoom / 1.1)
    end }),
    ui.slider({
      key = "zoom",
      width = sliderW,
      min = ZOOM_MIN * 100,
      max = ZOOM_MAX * 100,
      step = 1,
      value = edit.zoom * 100,
      controlSize = "sm",
      onChange = function(value)
        setZoom(mon, (tonumber(value) or 100) / 100)
      end,
    }),
    iconButton("zoom-in", "zoom-in", tr("edit.zoom_in"), function()
      setZoom(mon, edit.zoom * 1.1)
    end),
    ui.label({ text = `{math.floor(edit.zoom * 100 + 0.5)}%`, fontSize = 12, color = "on_surface_variant", width = 44 }),
    ui.glyph({ name = "arrows-horizontal", size = 16, color = "on_surface_variant" }),
    ui.slider({
      key = "pan-x",
      width = sliderW,
      min = 0,
      max = 100,
      step = 0.5,
      value = edit.px * 100,
      controlSize = "sm",
      onChange = function(value)
        setEdit(mon, "px", (tonumber(value) or 50) / 100)
      end,
    }),
    ui.glyph({ name = "arrows-vertical", size = 16, color = "on_surface_variant" }),
    ui.slider({
      key = "pan-y",
      width = sliderW,
      min = 0,
      max = 100,
      step = 0.5,
      value = edit.py * 100,
      controlSize = "sm",
      onChange = function(value)
        setEdit(mon, "py", (tonumber(value) or 50) / 100)
      end,
    }),
    ui.spacer({ flexGrow = 1 }),
    -- Labelled: Noctalia shows no tooltips on plugin layers (this preview is one).
    ui.button({ key = "center", text = tr("edit.center"), glyph = "focus-centered", variant = "ghost", controlSize = "sm", tooltip = tr("edit.center_tooltip"), onClick = function()
      local e = table.clone(editFor(mon))
      e.px, e.py = 0.5, 0.5
      storeEdit(mon, e)
    end }),
    ui.button({ key = "edit-reset", text = tr("edit.reset"), glyph = "rotate", variant = "ghost", controlSize = "sm", onClick = function()
      resetEdit(mon)
    end }),
    ui.button({ key = "edit-done", text = tr("edit.done"), glyph = "check", variant = "secondary", controlSize = "sm", onClick = function()
      stopEditing()
      render()
    end }),
  })
end

-- Monitor frame with the photo filled into it. Returns the node and its width.
local function monitorView(screenW, screenH, zoom, imagePath, mon, showTabs)
  local innerW, innerH = screenArea(screenW, screenH, mon, showTabs)
  innerW = math.max(1, math.floor(innerW * zoom))
  innerH = math.max(1, math.floor(innerH * zoom))

  local mode = fillMode()
  local bg = fillColor()
  -- A crop edit shows its rendered crop (already the monitor's exact shape).
  local edited = mon ~= nil and edits[mon.name] ~= nil and editImages[mon.name] ~= nil
  local screenContent = {}
  local path = if edited then editImages[mon.name] else imagePath
  local sock = streamFiles()
  if mon ~= nil and streamActive() and sock ~= nil then
    if not streamRunning then
      writeStreamParams(mon) -- opened straight into the editor: start the helper
    end
    -- Live crop: drag to move the photo, wheel to zoom (around the pointer).
    table.insert(screenContent, ui.pixelStream({
      key = "crop-stream",
      path = sock,
      width = innerW,
      height = innerH,
      radius = 3,
      onPointerDown = function(x, y)
        local edit = editFor(mon)
        drag = { x = tonumber(x) or 0.5, y = tonumber(y) or 0.5, px = edit.px, py = edit.py }
      end,
      onPointerMove = function(x, y)
        pointerX, pointerY = tonumber(x) or pointerX, tonumber(y) or pointerY
        dragTo(mon, pointerX, pointerY)
      end,
      onPointerUp = function(x, y)
        dragTo(mon, tonumber(x) or pointerX, tonumber(y) or pointerY)
        drag = nil
        render() -- sliders follow
      end,
      onPointerCancel = function()
        drag = nil
        render()
      end,
      onScroll = function(_dx, dy)
        local steps = tonumber(dy) or 0
        if steps ~= 0 then
          zoomAt(mon, steps, pointerX, pointerY)
        end
      end,
    }))
  elseif type(path) == "string" and path ~= "" then
    table.insert(screenContent, ui.image({
      key = "fit-photo",
      width = innerW,
      height = innerH,
      path = path,
      fit = if edited then "stretch" else (FIT_BY_MODE[mode] or "cover"),
      radius = 3,
      onClick = backgroundClick,
    }))
  end
  local screen = ui.column({ key = "fit-screen", width = innerW, height = innerH, fill = bg, radius = 3, align = "center", justify = "center", onClick = backgroundClick }, screenContent)
  local frame = ui.column({ key = "fit-frame", padding = BEZEL, fill = "#202020", radius = 14, border = "#555555", borderWidth = 1 }, { screen })
  return ui.column({ key = "fit-view", gap = 0, align = "center" }, { frame }), innerW + 2 * BEZEL
end

local function monitorTabs(current)
  local buttons = {}
  if editing then
    -- Under "Apply to: All monitors": which monitor's crop is being edited.
    table.insert(buttons, ui.glyph({ name = "crop", size = 16, color = "on_surface_variant" }))
    table.insert(buttons, ui.label({ text = tr("edit.crop_for"), fontSize = 13, color = "on_surface" }))
  end
  for _, mon in ipairs(monitors()) do
    table.insert(buttons, ui.button({
      key = `tab-{mon.name}`,
      text = `{mon.name}  ·  {mon.width}×{mon.height}`,
      glyph = "device-desktop",
      variant = if current ~= nil and current.name == mon.name then "secondary" else "outline",
      selected = current ~= nil and current.name == mon.name,
      controlSize = "sm",
      onClick = function()
        fitMonitor = mon.name
        if editing and edits[mon.name] == nil then
          edits[mon.name] = { zoom = 1, px = 0.5, py = 0.5 }
        end
        if editing then
          writeStreamParams(mon)
        end
        render()
      end,
    }))
  end
  return ui.row({ key = "tabs", gap = 8, align = "center" }, buttons)
end

-- "Apply to" in the editor: which monitor(s) Set as wallpaper uses.
local function setTarget(key)
  targetOverride = key
  data = table.clone(data)
  data.target = key
  data.targetLabel = if key == common.ALL_OUTPUTS then tr("all_monitors") else key
  if key ~= common.ALL_OUTPUTS then
    fitMonitor = key
  end
  local mon = fitTarget()
  if editing and mon ~= nil and edits[mon.name] == nil then
    edits[mon.name] = { zoom = 1, px = 0.5, py = 0.5 }
  end
  if editing then
    writeStreamParams(mon)
  end
  render()
end

local function targetRow()
  local current = data.target or common.ALL_OUTPUTS
  local children = {
    ui.glyph({ name = "device-desktop", size = 16, color = "on_surface_variant" }),
    ui.label({ text = tr("edit.apply_to"), fontSize = 13, color = "on_surface" }),
  }
  local keys, labels = {}, {}
  for _, mon in ipairs(monitors()) do
    table.insert(keys, mon.name)
    table.insert(labels, `{mon.name}  ·  {mon.width}×{mon.height}`)
  end
  table.insert(keys, common.ALL_OUTPUTS)
  table.insert(labels, tr("all_monitors"))
  for i, key in ipairs(keys) do
    table.insert(children, ui.button({
      key = `target-{key}`,
      text = labels[i],
      glyph = if key == common.ALL_OUTPUTS then "devices" else nil,
      variant = if current == key then "secondary" else "outline",
      selected = current == key,
      controlSize = "sm",
      enabled = not applying,
      onClick = function()
        setTarget(key)
      end,
    }))
  end
  return ui.row({ key = "target-row", gap = 8, align = "center" }, children)
end

render = function()
  if data == nil then
    layer.render(ui.column({ onClick = close }, {}))
    return
  end
  local output = thisOutput()
  local screenW = output and output.width or 1920
  local screenH = output and output.height or 1080
  local fullW, fullH, actualSize = targetSize(output)

  local eased = if closing then easeInCubic(progress) else easeOutCubic(progress)
  local zoom = 0.86 + 0.14 * eased
  local imageW = math.max(1, math.floor(fullW * zoom))
  local imageH = math.max(1, math.floor(fullH * zoom))

  local hasFull = fullShown and type(data.path) == "string" and data.path ~= ""
  local imagePath = if hasFull then data.path else data.thumb

  local inMonitor = viewMode == "monitor" and #monitors() > 0
  local mon = if inMonitor then fitTarget() else nil
  local showTabs = inMonitor and #monitors() > 1 and (data.target == nil or data.target == common.ALL_OUTPUTS)
  local showTarget = inMonitor and editing and #monitors() > 1
  local tabRows = (if showTarget then 1 else 0) + (if showTabs then 1 else 0)
  local viewWidth = fullW
  local photo
  if inMonitor then
    photo, viewWidth = monitorView(screenW, screenH, zoom, imagePath, mon, tabRows)
  elseif type(imagePath) == "string" and imagePath ~= "" then
    photo = ui.image({
      key = "photo",
      width = imageW,
      height = imageH,
      path = imagePath,
      fit = "contain",
      radius = 10,
      onClick = backgroundClick,
    })
  else
    photo = ui.box({ key = "photo", width = imageW, height = imageH, radius = 10, fill = "surface_container", onClick = close })
  end

  local info = {}
  if confirmingUnfav then
    table.insert(info, ui.glyph({ name = "heart-broken", size = 16, color = "error" }))
    table.insert(info, ui.label({ text = tr("favorite.confirm"), fontSize = 13, color = "on_surface" }))
    table.insert(info, ui.button({ key = "unfav-yes", text = tr("favorite.confirm_yes"), variant = "destructive", controlSize = "sm", onClick = toggleFavorite }))
    table.insert(info, ui.button({ key = "unfav-no", text = tr("favorite.confirm_no"), variant = "ghost", controlSize = "sm", onClick = cancelUnfav }))
    table.insert(info, ui.spacer({ flexGrow = 1 }))
  elseif data.favorite ~= nil then -- unknown for some downloaded files: no heart
    table.insert(info, ui.button({
      key = "favorite",
      glyph = if data.favorite then "heart-filled" else "heart",
      variant = "ghost",
      controlSize = "sm",
      selected = data.favorite == true,
      enabled = not favoriting,
      tooltip = if data.favorite then tr("favorite.remove") else tr("favorite.add"),
      onClick = onHeart,
    }))
  end
  table.insert(info, ui.label({ text = data.name or "", fontSize = 13, fontWeight = "medium", color = "on_surface", maxLines = 1, maxWidth = 420 }))
  if (data.width or 0) > 0 then
    table.insert(info, ui.label({ text = `{data.width} × {data.height}`, fontSize = 12, color = "on_surface_variant" }))
  end

  local status = ""
  local statusColor = "on_surface_variant"
  if data.error ~= nil and data.error ~= "" then
    status = tr("preview.failed")
    statusColor = "error"
  elseif not hasFull then
    status = tr("preview.loading")
  elseif inMonitor and editError ~= nil then
    status, statusColor = editError, "error"
  elseif inMonitor and mon ~= nil and edits[mon.name] ~= nil then
    status = "" -- the zoom is shown on the editor's slider
  elseif inMonitor then
    status, statusColor = fitSummary(mon, fillMode())
  elseif actualSize then
    status = tr("preview.actual_size")
  else
    status = tr("preview.scaled", { percent = math.floor(fullW * realScale(output) / math.max(1, data.width or 1) * 100 + 0.5) })
  end
  if not confirmingUnfav then
    table.insert(info, ui.label({ text = status, fontSize = 12, color = statusColor, maxLines = 1, maxWidth = 460 }))
    table.insert(info, ui.spacer({ flexGrow = 1 }))
  end
  -- Crop editor toggle.
  if #monitors() > 0 then
    local edited = mon ~= nil and edits[mon.name] ~= nil
    table.insert(info, ui.button({
      key = "edit",
      text = if edited then tr("edit.edited") else tr("edit.open"),
      glyph = "edit",
      variant = "ghost",
      controlSize = "sm",
      selected = editing,
      enabled = hasFull,
      tooltip = tr("edit.tooltip"),
      onClick = function()
        if editing then
          stopEditing()
          render()
        else
          startEditing(if inMonitor then mon else fitTarget())
        end
      end,
    }))
  end
  -- View switch: the photo itself, or how it fits the monitor.
  if #monitors() > 0 then
    table.insert(info, ui.button({
      key = "view-photo",
      text = tr("preview.view_photo_short"),
      glyph = "photo",
      variant = "ghost",
      controlSize = "sm",
      selected = not inMonitor,
      tooltip = tr("preview.view_photo"),
      onClick = function()
        stopEditing()
        setViewMode("photo")
      end,
    }))
    table.insert(info, ui.button({
      key = "view-monitor",
      text = tr("preview.view_monitor_short"),
      glyph = "device-desktop",
      variant = "ghost",
      controlSize = "sm",
      selected = inMonitor,
      tooltip = tr("preview.view_monitor"),
      onClick = function()
        setViewMode("monitor")
      end,
    }))
  end
  table.insert(info, ui.button({
    key = "apply",
    text = if applying then tr("applying") else tr("preview.apply", { target = data.targetLabel or "" }),
    glyph = "photo-check",
    variant = "primary",
    controlSize = "sm",
    enabled = not applying,
    onClick = apply,
  }))
  table.insert(info, ui.button({
    key = "close",
    glyph = "close",
    variant = "ghost",
    controlSize = "sm",
    tooltip = tr("preview.close"),
    onClick = close,
  }))

  local children = {}
  if showTarget then
    table.insert(children, targetRow())
  end
  if showTabs then
    table.insert(children, monitorTabs(mon))
  end
  table.insert(children, photo)
  local boxW = math.max(viewWidth, 760)
  if inMonitor and editing and mon ~= nil then
    -- Editor: crop controls, Upscale and the photo bar share one box.
    local innerW = boxW - 2 * BOX_PAD
    table.insert(children, ui.column({
      key = "editor-box",
      width = boxW,
      gap = 6,
      align = "stretch",
      fill = "surface",
      radius = 12,
      padding = BOX_PAD,
    }, {
      editToolbar(mon, innerW),
      upscaleToolbar(mon, innerW),
      ui.row({ key = "bar", width = innerW, gap = 10, align = "center", paddingH = 2, paddingV = 2 }, info),
    }))
  else
    table.insert(children, ui.row({
      key = "bar",
      width = boxW,
      gap = 10,
      align = "center",
      fill = "surface",
      radius = 10,
      paddingH = 12,
      paddingV = 6,
    }, info))
  end

  layer.render(ui.column({
    width = screenW,
    height = screenH,
    fill = "#000000c8",
    opacity = eased,
    align = "center",
    justify = "center",
    gap = 12,
    onClick = backgroundClick,
  }, children))
end

function onFrameTick(deltaMs)
  -- The first tick after the animation was idle reports the whole idle time; cap it
  -- (and any hitch) so the animation never skips ahead.
  local dt = math.min(tonumber(deltaMs) or 16, 17)
  if closing then
    progress = math.max(0, progress - dt / CLOSE_MS)
  else
    progress = math.min(1, progress + dt / OPEN_MS)
  end
  render()
  if closing and progress <= 0 then
    layer.setNeedsFrameTick(false)
    local reopen = data ~= nil and data.reopenPanel == true and not (appliedOk and noctalia.getConfig("close_on_apply") == true)
    noctalia.state.set("preview", nil)
    stopStream()
    noctalia.layer.hide("preview")
    if reopen then
      noctalia.togglePanel("ryuo/immich-wallpapers:browser") -- back to the browser
    end
  elseif not closing and progress >= 1 then
    layer.setNeedsFrameTick(false)
    if not fullShown then
      fullShown = true
      render() -- swap in the full-resolution file now that nothing is moving
    end
  end
end

noctalia.state.watch("preview", function(value)
  if value == nil then
    return -- cleared by our own close
  end
  local newPhoto = data == nil or photoKey(value) ~= photoKey(data)
  local hadPath = data ~= nil and type(data.path) == "string" and data.path ~= ""
  data = value
  if targetOverride ~= nil and not newPhoto and value.target ~= targetOverride then
    value = table.clone(value)
    value.target = targetOverride
    value.targetLabel = if targetOverride == common.ALL_OUTPUTS then tr("all_monitors") else targetOverride
    data = value
  end
  if upscaled ~= nil and photoKey(value) == upscaled.key then
    -- Same photo updated: keep showing the upscaled file.
    data = table.clone(value)
    data.path, data.localPath = upscaled.path, upscaled.path
    data.width, data.height = upscaled.width, upscaled.height
  end
  if newPhoto then
    -- Another photo while open: zoom it in again.
    closing = false
    progress = 0
    fullShown = false
    editing = false
    stopStream()
    streamFailed = false
    upscaled = nil
    targetOverride = nil
    upscaleError = nil
    upscaleScale = nil
    edits = {}
    editImages = {}
    editError = nil
    viewMode = if data.viewMode == "monitor" then "monitor" else "photo"
    beginEditingFromData()
    layer.setNeedsFrameTick(true)
  elseif not hadPath and type(data.path) == "string" and data.path ~= "" then
    -- Full-size file arrived: start the live crop / render crops edited meanwhile.
    if editing then
      writeStreamParams(fitTarget())
    end
    for _, mon in ipairs(monitors()) do
      if edits[mon.name] ~= nil and not streamActive() then
        requestRender(mon)
      end
    end
  end
  render()
end)

layer.setNeedsFrameTick(true)
render()
