-- The plugin's one setting: the score a match must reach, together with every track being mapped
-- to similar titles, before the overlay selects it for the listener. Anything below it is still
-- listed and can be clicked; it just waits for a choice. The stepper is drawn from the settings
-- context's own values rather than beat-ui, which wants a full screen context this card does not
-- receive.
local wonderland = require("wonderland")

local div, text, sty = wonderland.div, wonderland.text, wonderland.sty

local settings = {}

---@param value unknown
---@return number
local function confidenceOf(value)
	local number = nil
	if type(value) == "number" then
		number = value
	elseif type(value) == "string" then
		number = tonumber(value)
	end
	if number == nil then number = 80 end
	if number < 0 then number = 0 elseif number > 100 then number = 100 end
	return math.floor(number + 0.5)
end

---@param app beat.App
---@param ctx beat.PluginSettingsContext
---@return wonderland.Element
local function view(app, ctx)
	local theme = app.services.appearance.theme
	local value = confidenceOf(ctx.values.minConfidence)
	local buttonSize = theme:px(28)
	local valueWidth = theme:px(44)
	local labelWidth = math.max(theme:px(80), ctx.width - buttonSize * 2 - valueWidth - theme:px(28))
	local base = sty():size(buttonSize, buttonSize):radius(theme:radius("sm")):row():align("center"):justify("center")
		:bg(theme:color("elevated")):border(theme:px(1), theme:color("border"))
	local glyph = theme:s():text(theme:type("md")):weight("semibold"):fg(theme:color("text"))
	local row = div()
		:style(sty():row():w(ctx.width):h(theme:px(40)):gap(theme:px(6)):align("center"))
		:children({
			text("Preselect matches scoring at least"):style(
				theme:s():w(labelWidth):text(theme:type("sm")):fg(theme:color("text")):ellipsis()
			),
			div():style(base):onClick(ctx.set("minConfidence", tostring(math.max(0, value - 5)))):children({ text("−"):style(glyph) }),
			text(tostring(value) .. "%"):style(
				theme:s():w(valueWidth):text(theme:type("sm")):weight("semibold"):fg(theme:color("text")):align("center")
			),
			div():style(base):onClick(ctx.set("minConfidence", tostring(math.min(100, value + 5)))):children({ text("+"):style(glyph) })
		})
	return row
end

---@param app beat.App
---@return number
local function height(app)
	return app.services.appearance.theme:px(40)
end

settings.definition = {
	title = "MusicBrainz",
	defaults = { minConfidence = "80" },
	view = view,
	height = height
}

return settings
