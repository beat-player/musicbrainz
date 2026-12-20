-- The plugin's one setting: the score a match must reach, together with every track being mapped
-- to similar titles, before the overlay selects it for the listener. Anything below it is still
-- listed and can be clicked; it just waits for a choice. Under the stepper, the colours the dialog
-- gives scores against this value. The stepper is drawn from the settings context's own values
-- rather than beat-ui, which wants a full screen context this card does not receive.
local wonderland = require("wonderland")
local measure = require("beat.app.components.helpers.measure")
local styleCache = require("beat.app.components.helpers.styles")
local status = require("beat-musicbrainz.status")

local div, text, sty = wonderland.div, wonderland.text, wonderland.sty

local settings = {}

---@class mb.SettingsStyles
---@field outer wonderland.StyleBuilder
---@field row wonderland.StyleBuilder
---@field label wonderland.StyleBuilder
---@field controls wonderland.StyleBuilder
---@field button wonderland.StyleBuilder
---@field glyph wonderland.StyleBuilder
---@field valueBox wonderland.StyleBuilder
---@field value wonderland.StyleBuilder
---@field legend wonderland.StyleBuilder
---@field dot table<mb.ScoreTier, wonderland.StyleBuilder>
---@field legendMeasure wonderland.StyleBuilder # The legend's face without a width, for measuring
---@field legendText table<number, wonderland.StyleBuilder> # By width

---@param theme beat.Theme
---@param width number
---@return mb.SettingsStyles
local function stylesFor(theme, width)
	local byKey = styleCache.of(theme, "musicbrainzSettings", width)
	local found = byKey[0] --[[@as mb.SettingsStyles?]]
	if found ~= nil then return found end
	local buttonSize = theme:px(28)
	local valueWidth = theme:px(52)
	local gap = theme:px(8)
	local controlWidth = buttonSize * 2 + valueWidth + gap * 2
	local labelWidth = math.max(theme:px(80), width - controlWidth - gap)
	local dotSize = theme:px(8)
	---@param token string
	local function dot(token)
		return sty():size(dotSize, dotSize):radius(theme:radius("full")):bg(theme:color(token))
	end
	---@type mb.SettingsStyles
	local record = {
		outer = sty():column():w(width):h(theme:px(56)),
		row = sty():row():w(width):h(theme:px(36)):gap(gap):align("center"),
		label = theme:s():w(labelWidth):text(theme:type("sm")):weight("semibold"):fg(theme:color("text")):ellipsis(),
		controls = sty():row():w(controlWidth):h(buttonSize):gap(gap):align("center"):justify("center"),
		button = sty():size(buttonSize, buttonSize):radius(theme:radius("sm")):row():align("center"):justify("center")
			:bg(theme:color("elevated")):border(theme:px(1), theme:color("border")),
		glyph = theme:s():text(theme:type("md")):weight("semibold"):fg(theme:color("text")),
		valueBox = sty():w(valueWidth):h(buttonSize):row():align("center"):justify("center"),
		value = theme:s():text(theme:type("base")):weight("bold"):fg(theme:color("text")),
		legend = sty():row():w(width):h(theme:px(20)):gap(theme:px(6)):align("center"),
		dot = { success = dot("success"), warning = dot("warning"), muted = dot("muted") },
		legendMeasure = theme:s():text(theme:type("xs")),
		legendText = {}
	}
	byKey[0] = record
	return record
end

---@param app beat.App
---@param theme beat.Theme
---@param styles mb.SettingsStyles
---@param label string
---@return wonderland.Element
local function legendText(app, theme, styles, label)
	local ink = measure.width(app, label, styles.legendMeasure) or measure.estimate(label, theme:type("xs"), 0.5)
	local width = math.ceil(ink) + theme:px(12)
	local style = styles.legendText[width]
	if style == nil then
		style = theme:s():w(width):text(theme:type("xs")):fg(theme:color("muted"))
		styles.legendText[width] = style
	end
	return text(label):style(style)
end

---@param app beat.App
---@param ctx beat.PluginSettingsContext
---@return wonderland.Element
local function view(app, ctx)
	local theme = app.services.appearance.theme
	local styles = stylesFor(theme, ctx.width)
	local value = status.threshold(ctx.values.minConfidence)
	local near = math.max(0, value - status.WARNING_BAND)
	local controls = div():style(styles.controls):children({
		div():style(styles.button):onClick(ctx.set("minConfidence", tostring(math.max(0, value - 5)))):children({ text("−"):style(styles.glyph) }),
		div():style(styles.valueBox):children({ text(tostring(value) .. "%"):style(styles.value) }),
		div():style(styles.button):onClick(ctx.set("minConfidence", tostring(math.min(100, value + 5)))):children({ text("+"):style(styles.glyph) })
	})
	local legend = div():style(styles.legend):children({
		div():style(styles.dot.success),
		legendText(app, theme, styles, string.format("%d%% and up preselected", value))
	})
	if value > 0 then
		legend:children({
			div():style(styles.dot.warning),
			legendText(app, theme, styles, string.format("%d%% and up near match", near))
		})
	end
	return div():style(styles.outer):children({
		div():style(styles.row):children({
			text("Preselect matches scoring at least"):style(styles.label),
			controls
		}),
		legend
	})
end

---@param app beat.App
---@return number
local function height(app)
	return app.services.appearance.theme:px(56)
end

settings.definition = {
	title = "MusicBrainz",
	defaults = { minConfidence = "80" },
	view = view,
	height = height
}

return settings
