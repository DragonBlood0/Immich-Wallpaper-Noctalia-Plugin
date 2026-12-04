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

local common = require("./common.luau")

local function connectionSignature()
  return table.concat({
    tostring(noctalia.getConfig("server_url") or ""),
    tostring(noctalia.getConfig("api_key") or ""),
    tostring(noctalia.getConfig("insecure_tls") == true),
  }, "\n")
end

local lastSignature = connectionSignature()

function onConfigChanged()
  local signature = connectionSignature()
  if signature == lastSignature then
    return -- some other setting changed
  end
  lastSignature = signature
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

function onIpc(event, _payload)
  if event == "random" then
    common.applyRandom(false)
  elseif event == "random-per-monitor" then
    common.applyRandom(true)
  elseif event == "test-connection" then
    common.testConnection(true)
  elseif event == "toggle" then
    noctalia.togglePanel("ryuo/immich-wallpapers:browser")
  else
    noctalia.log(`immich-wallpapers: unknown IPC event '{event}'`)
  end
end
