--!nonstrict
-- Bar button: left click opens the Immich browser panel, right click applies a
-- random photo from Immich to every monitor.

local common = require("./common.luau")

local glyph = noctalia.getConfig("glyph")

local function render()
  barWidget.setGlyph(if type(glyph) == "string" and glyph ~= "" then glyph else "photo")
  barWidget.setTooltip(common.tr("widget_tooltip"))
end

function update()
  render()
end

function onClick()
  noctalia.togglePanel("ryuo/immich-wallpapers:browser")
end

function onRightClick()
  common.applyRandom(false)
end

render()
