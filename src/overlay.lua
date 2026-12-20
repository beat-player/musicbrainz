-- The MusicBrainz match dialog, in two steps: choose a release (with cover art, metadata and its
-- track list with durations beside the local files') and then confirm the exact tag changes
-- before anything is written. Loading a release's details shows in the dialog; a high-confidence
-- match is preselected. Apply is disabled when nothing would change, and the optional cover
-- checkbox lights up only when beat reports cover writing support.
local wonderland = require("wonderland")
local ui = require("beat-ui")
local styleCache = require("beat.app.components.helpers.styles")
local trebleAudio = require("treble.audio")
local mb = require("beat-musicbrainz.client")

local div, text, sty = wonderland.div, wonderland.text, wonderland.sty

local NEXT = { type = "musicbrainz:next", custom = true }
local BACK = { type = "musicbrainz:back", custom = true }
local APPLY = { type = "musicbrainz:apply", custom = true }
local TOGGLE_COVER = { type = "musicbrainz:toggleCover", custom = true }
local DISMISS = { type = "dismiss" }
local KEEP = { type = "keep" }

local nextToken = 0
---@type table<wonderland.Asset, table<number, wonderland.StyleBuilder>>
local coverStyles = setmetatable({}, { __mode = "k" })

---@class mb.OverlayState: beat.OverlayState
---@field kind "album"|"track"
---@field id number
---@field token number
---@field heading string
---@field subtitle string
---@field loading boolean
---@field final boolean
---@field status string
---@field error string?
---@field candidates mb.Candidate[]
---@field selectedId string?
---@field userSelected boolean
---@field step "choose"|"confirm"
---@field coverSupported boolean
---@field setCover boolean
---@field scrollKey string
---@field scrollMax number
---@field scrollHandler (fun(by: number?, to: number?): table)?

---@class mb.TagChanges
---@field title string|false|nil
---@field artist string|false|nil
---@field album string|false|nil
---@field albumArtist string|false|nil
---@field track number|false|nil
---@field trackCount number|false|nil
---@field disc number|false|nil
---@field date string|false|nil
---@field genre string|false|nil
---@field comment string|false|nil
---@field cover string|false|nil

---@class mb.Overlay: beat.OverlaySurface
local overlay = {}

---@param app beat.App
---@param params beat.OverlayParams
---@return mb.OverlayState?
function overlay.new(app, params)
	local kindValue = params.kind
	local kind = kindValue == "track" and "track" or "album"
	local id = tonumber(params.id)
	if id == nil then return nil end
	local library = app.services.library.current
	if library == nil then return nil end

	local heading, subtitle
	if kind == "track" then
		local track = library:track(id)
		if track == nil then return nil end
		heading = "Match track on MusicBrainz"
		subtitle = track.title .. " — " .. track.artist
	else
		local album = library:album(id)
		if album == nil or #album.tracks == 0 then return nil end
		heading = "Match album on MusicBrainz"
		subtitle = album.title .. " — " .. album.artist
	end

	nextToken = nextToken + 1
	local token = nextToken
	local scrollKey = "musicbrainz:scroll:" .. tostring(token)
	app.services.scroll:reset(scrollKey)
	local coverSupported = mb.coverWriteSupported()

	---@type mb.OverlayState
	local state = {
		kind = kind,
		id = id,
		token = token,
		heading = heading,
		subtitle = subtitle,
		loading = true,
		final = false,
		status = "Searching MusicBrainz…",
		error = nil,
		candidates = {},
		selectedId = nil,
		userSelected = false,
		step = "choose",
		coverSupported = coverSupported,
		setCover = coverSupported,
		scrollKey = scrollKey,
		scrollMax = 0
	}
	state.scrollHandler = function(by, to)
		return { type = "scroll", key = scrollKey, max = state.scrollMax, by = by, to = to }
	end

	app:act({ type = "musicbrainz:search", custom = true, token = token, kind = kind, id = id })
	return state
end

---@param app beat.App
---@param overlayInstance beat.OverlayInstance<beat.OverlayState>
function overlay.close(app, overlayInstance)
	local state = overlayInstance.state --[[@as mb.OverlayState]]
	app:act({ type = "musicbrainz:cancel", custom = true, token = state.token })
	app.services.scroll:reset(state.scrollKey)
end

---@param message beat.AnyMessage
---@return message is mb.ProgressMessage
local function isProgress(message)
	return message.type == "musicbrainz:progress" and type(message.token) == "number" and type(message.text) == "string"
end

---@param message beat.AnyMessage
---@return message is mb.CandidatesMessage
local function isCandidates(message)
	return message.type == "musicbrainz:candidates" and type(message.token) == "number"
end

---@param message beat.AnyMessage
---@return message is mb.CoverMessage
local function isCover(message)
	return message.type == "musicbrainz:cover" and type(message.token) == "number" and type(message.id) == "string"
end

---@param message beat.AnyMessage
---@return message is mb.ErrorMessage
local function isError(message)
	return message.type == "musicbrainz:error" and type(message.token) == "number" and type(message.message) == "string"
end

---@param message beat.AnyMessage
---@return message is mb.SelectMessage
local function isSelect(message)
	return message.type == "musicbrainz:select" and type(message.index) == "number"
end

---@param message beat.AnyMessage
---@return message is mb.NextMessage
local function isNext(message)
	return message.type == "musicbrainz:next"
end

---@param message beat.AnyMessage
---@return message is mb.BackMessage
local function isBack(message)
	return message.type == "musicbrainz:back"
end

---@param message beat.AnyMessage
---@return message is mb.ToggleCoverMessage
local function isToggleCover(message)
	return message.type == "musicbrainz:toggleCover"
end

---@param message beat.AnyMessage
---@return message is mb.ApplyMessage
local function isApply(message)
	return message.type == "musicbrainz:apply"
end

---@param state mb.OverlayState
---@return number?, mb.Candidate?
local function selectedOf(state)
	if state.selectedId == nil then return nil, nil end
	for at, candidate in ipairs(state.candidates) do
		if candidate.id == state.selectedId then return at, candidate end
	end
	return nil, nil
end

---@param state mb.OverlayState
---@return string?
local function selectedCoverFull(state)
	local _, candidate = selectedOf(state)
	if candidate == nil then return nil end
	return candidate.coverFullPath or candidate.coverPath
end

---@param candidate mb.Candidate
---@return boolean
local function hasTagChanges(candidate)
	for _, preview in ipairs(candidate.previews) do
		if preview.matched and #preview.changes > 0 then return true end
	end
	return false
end

---@param preview mb.TrackPreview
---@param app beat.App
---@return mb.TagChanges
local function writeChangesFor(preview, app)
	local changes = preview.tagChanges
	local skipTrackCount = false
	if changes.trackCount ~= nil then
		local library = app.services.library.current
		if library ~= nil then
			local track = library:track(preview.trackId)
			if track ~= nil then
				local existing = trebleAudio.tags(track.path)
				if existing ~= nil and existing.trackCount == changes.trackCount then skipTrackCount = true end
			end
		end
	end
	-- Keep an existing matching TRACKTOTAL in place: the Vorbis writer keeps comments where they
	-- were, and a total before TRACKNUMBER would be cleared when the track number is read.
	local trackCount = changes.trackCount
	if skipTrackCount then trackCount = nil end
	return {
		title = changes.title,
		artist = changes.artist,
		album = changes.album,
		albumArtist = changes.albumArtist,
		track = changes.track,
		trackCount = trackCount,
		disc = changes.disc,
		date = changes.date,
		genre = changes.genre,
		comment = changes.comment
	}
end

---@param changes mb.TagChanges
---@param coverPath string?
---@return mb.TagChanges
local function withCover(changes, coverPath)
	if coverPath == nil then return changes end
	return {
		title = changes.title,
		artist = changes.artist,
		album = changes.album,
		albumArtist = changes.albumArtist,
		track = changes.track,
		trackCount = changes.trackCount,
		disc = changes.disc,
		date = changes.date,
		genre = changes.genre,
		comment = changes.comment,
		cover = coverPath
	}
end

---@param app beat.App
---@param overlayInstance beat.OverlayInstance<beat.OverlayState>
---@param message beat.AnyMessage
---@return boolean
function overlay.update(app, overlayInstance, message)
	local state = overlayInstance.state --[[@as mb.OverlayState]]
	if isProgress(message) then
		if message.token ~= state.token then return false end
		state.status = message.text
		app:refresh()
		return true
	elseif isCandidates(message) then
		if message.token ~= state.token then return false end
		local previous = {}
		for _, candidate in ipairs(state.candidates) do previous[candidate.id] = candidate end
		for _, candidate in ipairs(message.candidates) do
			local old = previous[candidate.id]
			if old ~= nil then
				if candidate.coverPath == nil then candidate.coverPath = old.coverPath end
				if candidate.coverFullPath == nil then candidate.coverFullPath = old.coverFullPath end
				if candidate.coverFailed == nil then candidate.coverFailed = old.coverFailed end
				if candidate.coverFullFailed == nil then candidate.coverFullFailed = old.coverFullFailed end
			end
		end
		state.loading = false
		state.final = message.final == true
		state.error = nil
		state.status = ""
		state.candidates = message.candidates
		local exists = false
		if state.selectedId ~= nil then
			for _, candidate in ipairs(state.candidates) do
				if candidate.id == state.selectedId then
					exists = true
					break
				end
			end
		end
		if message.final == true then
			if not (state.userSelected and exists) then state.selectedId = message.selectedId end
		elseif state.selectedId == nil then
			state.selectedId = message.selectedId
		end
		app.services.scroll:reset(state.scrollKey)
		app:refresh()
		return true
	elseif isCover(message) then
		if message.token ~= state.token then return false end
		for _, candidate in ipairs(state.candidates) do
			if candidate.id == message.id then
				if message.kind == "thumb" then
					if message.path ~= nil then
						candidate.coverPath = message.path
						candidate.coverFailed = false
					else
						candidate.coverFailed = true
					end
				else
					if message.path ~= nil then
						candidate.coverFullPath = message.path
						candidate.coverFullFailed = false
					else
						candidate.coverFullFailed = true
					end
				end
				break
			end
		end
		app:refresh()
		return true
	elseif isError(message) then
		if message.token ~= state.token then return false end
		state.loading = false
		state.error = message.message
		state.status = ""
		app:refresh()
		return true
	elseif isSelect(message) then
		local index = message.index
		local candidate = state.candidates[index]
		if candidate == nil then return true end
		state.selectedId = candidate.id
		state.userSelected = true
		state.step = "choose"
		state.error = nil
		app.services.scroll:reset(state.scrollKey)
		app:refresh()
		return true
	elseif isNext(message) then
		local _, candidate = selectedOf(state)
		if candidate == nil or candidate.loading then return true end
		state.step = "confirm"
		state.error = nil
		app.services.scroll:reset(state.scrollKey)
		app:refresh()
		return true
	elseif isBack(message) then
		if state.step ~= "confirm" then return true end
		state.step = "choose"
		state.error = nil
		app.services.scroll:reset(state.scrollKey)
		app:refresh()
		return true
	elseif isToggleCover(message) then
		if not state.coverSupported then return true end
		state.setCover = not state.setCover
		app:refresh()
		return true
	elseif isApply(message) then
		if state.step ~= "confirm" then return true end
		local _, candidate = selectedOf(state)
		if candidate == nil or candidate.loading then
			state.error = "Choose a match before applying."
			app:refresh()
			return true
		end
		local coverPath = nil
		if state.coverSupported and state.setCover then
			coverPath = candidate.coverFullPath
			if coverPath == nil then
				state.error = "The cover is not ready yet."
				app:refresh()
				return true
			end
		end
		local written = 0
		for _, preview in ipairs(candidate.previews) do
			if preview.matched then
				local writeChanges = writeChangesFor(preview, app)
				if coverPath ~= nil then writeChanges = withCover(writeChanges, coverPath) end
				local shouldWrite = #preview.changes > 0 or coverPath ~= nil
				if shouldWrite and next(writeChanges) ~= nil then
					app:act({ type = "writeMetadata", trackIds = { preview.trackId }, changes = writeChanges })
					written = written + 1
				end
			end
		end
		if written == 0 then
			state.error = "This match has no tag changes to write."
			app:refresh()
			return true
		end
		app:close(overlayInstance)
		return true
	end
	return false
end

---@class mb.Styles
---@field width number
---@field windowWidth number
---@field windowHeight number
---@field content number
---@field pad number
---@field gap number
---@field headingH number
---@field subtitleH number
---@field lineH number
---@field sectionH number
---@field candidateH number
---@field candidateCover number
---@field candidateTextWidth number
---@field scoreWidth number
---@field detailCover number
---@field detailTextWidth number
---@field detailLineH number
---@field trackRowH number
---@field checkboxH number
---@field actionsH number
---@field confirmTitleH number
---@field confirmLineH number
---@field heading wonderland.StyleBuilder
---@field subtitle wonderland.StyleBuilder
---@field status wonderland.StyleBuilder
---@field error wonderland.StyleBuilder
---@field section wonderland.StyleBuilder
---@field candidateTitle wonderland.StyleBuilder
---@field candidateSubtitle wonderland.StyleBuilder
---@field score wonderland.StyleBuilder
---@field selectedTag wonderland.StyleBuilder
---@field candidateRow wonderland.StyleBuilder
---@field candidateRowSelected wonderland.StyleBuilder
---@field candidateRowHover wonderland.StyleBuilder
---@field detailTitle wonderland.StyleBuilder
---@field detailLine wonderland.StyleBuilder
---@field trackTitle wonderland.StyleBuilder
---@field trackMuted wonderland.StyleBuilder
---@field trackDanger wonderland.StyleBuilder
---@field confirmTitle wonderland.StyleBuilder
---@field confirmLine wonderland.StyleBuilder
---@field confirmMuted wonderland.StyleBuilder
---@field confirmDanger wonderland.StyleBuilder
---@field confirmUnchanged wonderland.StyleBuilder
---@field confirmAdd wonderland.StyleBuilder
---@field confirmRemove wonderland.StyleBuilder
---@field diffLabel wonderland.StyleBuilder
---@field diffRow wonderland.StyleBuilder
---@field checkboxLabel wonderland.StyleBuilder
---@field checkboxNote wonderland.StyleBuilder
---@field disabledCheck wonderland.StyleBuilder
---@field disabledButton wonderland.StyleBuilder
---@field disabledButtonLabel wonderland.StyleBuilder
---@field actions wonderland.StyleBuilder
---@field backdrop wonderland.StyleBuilder

---@param theme beat.Theme
---@param width number
---@param window wonderland.RenderWindow
---@return mb.Styles
local function stylesFor(theme, width, window)
	local byKey = styleCache.of(theme, "musicbrainzOverlay", width)
	local record = byKey[0] --[[@as mb.Styles?]]
	if record ~= nil and record.windowWidth == window.width and record.windowHeight == window.height then
		return record
	end
	local pad = theme:px(16)
	local gap = theme:px(10)
	local content = width - pad * 2
	local headingH = theme:px(28)
	local subtitleH = theme:px(20)
	local lineH = theme:px(18)
	local sectionH = theme:px(16)
	local candidateH = theme:px(50)
	local candidateCover = theme:px(36)
	local scoreWidth = theme:px(56)
	local candidateTextWidth = content - theme:px(12) - candidateCover - theme:px(16) - scoreWidth
	local detailCover = theme:px(88)
	local detailTextWidth = content - detailCover - theme:px(12)
	local detailLineH = theme:px(16)
	local trackRowH = theme:px(20)
	local checkboxH = theme:px(28)
	local actionsH = theme:px(34)
	local confirmTitleH = theme:px(18)
	local confirmLineH = theme:px(16)
	local radius = theme:radius("lg")

	local rowBase = sty():row():w(content):h(candidateH):pad(0, theme:px(6), 0, theme:px(6)):gap(theme:px(8)):align("center"):radius(theme:radius("sm"))
	local rowHover = sty():row():w(content):h(candidateH):pad(0, theme:px(6), 0, theme:px(6)):gap(theme:px(8)):align("center"):radius(theme:radius("sm")):bg(theme:color("hover"))
	local rowSelected = sty():row():w(content):h(candidateH):pad(0, theme:px(6), 0, theme:px(6)):gap(theme:px(8)):align("center"):radius(theme:radius("sm")):bg(theme:color("accent", 0.18)):border(theme:px(1), theme:color("accent"))

	record = {
		width = width,
		windowWidth = window.width,
		windowHeight = window.height,
		content = content,
		pad = pad,
		gap = gap,
		headingH = headingH,
		subtitleH = subtitleH,
		lineH = lineH,
		sectionH = sectionH,
		candidateH = candidateH,
		candidateCover = candidateCover,
		candidateTextWidth = candidateTextWidth,
		scoreWidth = scoreWidth,
		detailCover = detailCover,
		detailTextWidth = detailTextWidth,
		detailLineH = detailLineH,
		trackRowH = trackRowH,
		checkboxH = checkboxH,
		actionsH = actionsH,
		confirmTitleH = confirmTitleH,
		confirmLineH = confirmLineH,
		heading = theme:s():w(content - theme:px(36)):text(theme:type("lg")):weight("bold"):fg(theme:color("text")):ellipsis(),
		subtitle = theme:s():w(content):h(subtitleH):text(theme:type("sm")):fg(theme:color("muted")):ellipsis(),
		status = theme:s():w(content):h(lineH):text(theme:type("xs")):fg(theme:color("muted")):ellipsis(),
		error = theme:s():w(content):h(lineH):text(theme:type("xs")):fg(theme:color("danger")):ellipsis(),
		section = theme:s():w(content):h(sectionH):text(theme:type("xs")):weight("semibold"):fg(theme:color("muted")),
		candidateTitle = theme:s():w(candidateTextWidth):text(theme:type("sm")):weight("semibold"):fg(theme:color("text")):ellipsis(),
		candidateSubtitle = theme:s():w(candidateTextWidth):text(theme:type("xs")):fg(theme:color("muted")):ellipsis(),
		score = theme:s():w(scoreWidth):text(theme:type("sm")):weight("semibold"):fg(theme:color("accent")):align("end"),
		selectedTag = theme:s():w(scoreWidth):text(theme:type("xs")):weight("semibold"):fg(theme:color("accent")):align("end"),
		candidateRow = rowBase,
		candidateRowSelected = rowSelected,
		candidateRowHover = rowHover,
		detailTitle = theme:s():w(detailTextWidth):text(theme:type("sm")):weight("semibold"):fg(theme:color("text")):ellipsis(),
		detailLine = theme:s():w(detailTextWidth):h(detailLineH):text(theme:type("xs")):fg(theme:color("muted")):ellipsis(),
		trackTitle = theme:s():w(content):h(trackRowH):text(theme:type("xs")):fg(theme:color("text")):ellipsis(),
		trackMuted = theme:s():w(content):h(trackRowH):text(theme:type("xs")):fg(theme:color("muted")):ellipsis(),
		trackDanger = theme:s():w(content):h(trackRowH):text(theme:type("xs")):fg(theme:color("danger")):ellipsis(),
		confirmTitle = theme:s():w(content):h(confirmTitleH):text(theme:type("sm")):weight("semibold"):fg(theme:color("text")):ellipsis(),
		confirmLine = theme:s():w(content):h(confirmLineH):text(theme:type("xs")):fg(theme:color("text")):ellipsis(),
		confirmMuted = theme:s():w(content):h(confirmLineH):text(theme:type("xs")):fg(theme:color("muted")):ellipsis(),
		confirmDanger = theme:s():w(content):h(confirmTitleH):text(theme:type("xs")):weight("semibold"):fg(theme:color("danger")):ellipsis(),
		confirmUnchanged = theme:s():w(content):h(confirmLineH):text(theme:type("xs")):fg(theme:color("text")):ellipsis(),
		confirmAdd = theme:s():h(confirmLineH):text(theme:type("xs")):weight("semibold"):fg(theme:color("success")),
		confirmRemove = theme:s():h(confirmLineH):text(theme:type("xs")):weight("semibold"):fg(theme:color("danger")),
		diffLabel = theme:s():h(confirmLineH):text(theme:type("xs")):fg(theme:color("text")),
		diffRow = sty():row():w(content):h(confirmLineH):gap(theme:px(6)):align("center"),
		checkboxLabel = theme:s():text(theme:type("sm")):fg(theme:color("text")),
		checkboxNote = theme:s():text(theme:type("xs")):fg(theme:color("muted")):ellipsis(),
		disabledCheck = sty():size(theme:px(20), theme:px(20)):radius(theme:radius("sm")):bg(theme:color("hover")):border(theme:px(2), theme:color("muted")),
		disabledButton = sty():h(theme:px(32)):pad(0, theme:px(16), 0, theme:px(16)):row():align("center"):justify("center"):radius(theme:radius("sm")):bg(theme:color("hover")):border(theme:px(1), theme:color("border")),
		disabledButtonLabel = theme:s():text(theme:type("sm")):weight("semibold"):fg(theme:color("faint")),
		actions = sty():row():w(content):h(actionsH):gap(theme:px(8)):align("center"):justify("end"),
		backdrop = sty():size(window.width, window.height):offset(0, 0):z(132):column():align("center"):justify("center"):bg(theme:color("overlay"))
	}
	byKey[0] = record
	return record
end

---@param ms number?
---@return string
local function fmtMs(ms)
	if ms == nil then return "—" end
	local total = math.floor(ms / 1000)
	return string.format("%d:%02d", math.floor(total / 60), total % 60)
end

---@param seconds number?
---@return string
local function fmtSeconds(seconds)
	if seconds == nil then return "—" end
	local total = math.floor(seconds)
	return string.format("%d:%02d", math.floor(total / 60), total % 60)
end

---@param candidate mb.Candidate
---@return string
local function mediumsText(candidate)
	local parts = {}
	for _, medium in ipairs(candidate.mediums) do
		local format = medium.format ~= nil and medium.format ~= "" and medium.format or "Unknown"
		local label = format
		if #candidate.mediums > 1 then label = tostring(medium.position) .. ". " .. label end
		if medium.trackCount > 0 then
			label = label .. " (" .. tostring(medium.trackCount) .. (medium.trackCount == 1 and " track)" or " tracks)")
		end
		parts[#parts + 1] = label
	end
	if #parts > 0 then return table.concat(parts, " · ") end
	if candidate.trackCount ~= nil and candidate.trackCount > 0 then
		return tostring(candidate.trackCount) .. (candidate.trackCount == 1 and " track" or " tracks")
	end
	return "—"
end

---@param candidate mb.Candidate
---@return string
local function typeText(candidate)
	local primary = candidate.releaseGroupType
	local secondary = candidate.secondaryTypes
	if primary == nil or primary == "" then return "—" end
	if #secondary > 0 then return primary .. " (" .. table.concat(secondary, ", ") .. ")" end
	return primary
end

---@param candidate mb.Candidate
---@return string
local function candidateSubtitle(candidate)
	local parts = {}
	if candidate.loading then
		parts[#parts + 1] = "Loading release details…"
		return table.concat(parts, " · ")
	end
	if candidate.artist ~= "" then parts[#parts + 1] = candidate.artist end
	if candidate.date ~= nil and candidate.date ~= "" then
		parts[#parts + 1] = candidate.date
	elseif candidate.year ~= nil then
		parts[#parts + 1] = tostring(candidate.year)
	end
	if candidate.country ~= nil and candidate.country ~= "" then parts[#parts + 1] = candidate.country end
	if #candidate.mediums > 0 then
		local formats = {}
		for _, medium in ipairs(candidate.mediums) do
			if medium.format ~= nil and medium.format ~= "" then formats[#formats + 1] = medium.format end
		end
		if #formats > 0 then parts[#parts + 1] = table.concat(formats, "/") end
	end
	if candidate.trackCount ~= nil and candidate.trackCount > 0 then
		parts[#parts + 1] = tostring(candidate.trackCount) .. (candidate.trackCount == 1 and " track" or " tracks")
	end
	if candidate.status ~= nil and candidate.status ~= "" then parts[#parts + 1] = candidate.status end
	if candidate.releaseGroupType ~= nil and candidate.releaseGroupType ~= "" then parts[#parts + 1] = typeText(candidate) end
	return table.concat(parts, " · ")
end

---@param candidate mb.Candidate
---@return string[]
local function metadataLines(candidate)
	local date = candidate.date
	if date == nil or date == "" then date = candidate.year ~= nil and tostring(candidate.year) or "—" end
	local country = candidate.country ~= nil and candidate.country ~= "" and candidate.country or "—"
	local label = candidate.label or "—"
	local catalog = candidate.catalogNumber or "—"
	local barcode = candidate.barcode ~= nil and candidate.barcode ~= "" and candidate.barcode or "—"
	local status = candidate.status or "—"
	local genre = candidate.genre or "—"
	return {
		"Artist: " .. (candidate.artist ~= "" and candidate.artist or "—") .. "  ·  Date: " .. date .. "  ·  Country: " .. country,
		"Label: " .. label .. "  ·  Catalog: " .. catalog .. "  ·  Barcode: " .. barcode,
		"Format: " .. mediumsText(candidate) .. "  ·  Status: " .. status .. "  ·  Type: " .. typeText(candidate) .. "  ·  Genre: " .. genre,
		string.format(
			"Score: %d%%  ·  %d/%d tracks mapped  ·  titles %d%%",
			math.floor(candidate.score + 0.5),
			candidate.matchedTracks,
			candidate.totalTracks,
			math.floor(candidate.titleSimilarity * 100 + 0.5)
		)
	}
end

---@param app beat.App
---@param ctx beat.ui.Context
---@param theme beat.Theme
---@param path string?
---@param size number
---@param radius number
---@return wonderland.Element
local function coverBox(app, ctx, theme, path, size, radius)
	local assets = app.assets
	if path ~= nil and assets ~= nil then
		local ok, asset = pcall(function() return assets:image(path) end)
		if ok and asset ~= nil then
			local bySize = coverStyles[asset]
			if bySize == nil then
				bySize = {}
				coverStyles[asset] = bySize
			end
			local style = bySize[size]
			if style == nil then
				style = sty():size(size, size):radius(radius):image(asset.texture, asset.uv)
				bySize[size] = style
			end
			return div():style(style)
		end
	end
	return div()
		:style(
			sty()
				:size(size, size):radius(radius):bg(theme:color("hover")):border(theme:px(1), theme:color("border"))
				:row():align("center"):justify("center")
		)
		:children({
			ui.icon(ctx, { name = "disc", size = math.max(theme:px(14), math.floor(size * 0.42)), colour = theme:color("muted") })
		})
end

---@type { key: string, label: string }[]
local DIFF_FIELDS = {
	{ key = "title", label = "Title" },
	{ key = "artist", label = "Artist" },
	{ key = "album", label = "Album" },
	{ key = "albumArtist", label = "Album artist" },
	{ key = "track", label = "Track" },
	{ key = "disc", label = "Disc" },
	{ key = "trackCount", label = "Track count" },
	{ key = "date", label = "Date" },
	{ key = "genre", label = "Genre" }
}

---@param changes treble.TagChanges
---@param key string
---@return string?
local function valueOfChange(changes, key)
	local value = nil
	if key == "title" then
		value = changes.title
	elseif key == "artist" then
		value = changes.artist
	elseif key == "album" then
		value = changes.album
	elseif key == "albumArtist" then
		value = changes.albumArtist
	elseif key == "track" then
		value = changes.track
	elseif key == "disc" then
		value = changes.disc
	elseif key == "trackCount" then
		value = changes.trackCount
	elseif key == "date" then
		value = changes.date
	elseif key == "genre" then
		value = changes.genre
	end
	if value == nil or value == false then return nil end
	if type(value) == "number" then return tostring(value) end
	return value
end

---@class mb.DiffRow
---@field kind "changed"|"added"|"removed"
---@field label string
---@field before string?
---@field after string?

---@param preview mb.TrackPreview
---@param index number
---@param styles mb.Styles
---@param content number
---@return wonderland.Element
---@return number
local function diffBlock(preview, index, styles, content)
	local changesByField = {}
	for _, change in ipairs(preview.changes) do changesByField[change.field] = change end
	local unchanged = {}
	---@type mb.DiffRow[]
	local rows = {}
	for _, spec in ipairs(DIFF_FIELDS) do
		local change = changesByField[spec.key]
		if change ~= nil then
			if change.before ~= "" and change.after ~= "" then
				rows[#rows + 1] = { kind = "changed", label = spec.label, before = change.before, after = change.after }
			elseif change.before == "" and change.after ~= "" then
				rows[#rows + 1] = { kind = "added", label = spec.label, after = change.after }
			elseif change.before ~= "" and change.after == "" then
				rows[#rows + 1] = { kind = "removed", label = spec.label, before = change.before }
			end
		else
			local afterValue = valueOfChange(preview.tagChanges, spec.key)
			if afterValue ~= nil and afterValue ~= "" then
				unchanged[#unchanged + 1] = spec.label .. ": " .. afterValue
			end
		end
	end

	local unchangedLines = {}
	local current = ""
	for _, part in ipairs(unchanged) do
		local line = current == "" and part or (current .. "  ·  " .. part)
		if current == "" or #line <= 78 then
			current = line
		else
			unchangedLines[#unchangedLines + 1] = current
			current = part
		end
	end
	if current ~= "" then unchangedLines[#unchangedLines + 1] = current end

	local titleText = tostring(index) .. ". " .. preview.localTitle
	if preview.releaseTitle ~= nil then titleText = titleText .. " → " .. preview.releaseTitle end
	if preview.disc ~= nil and preview.trackNumber ~= nil then
		titleText = titleText .. string.format("  [d%d t%d]", preview.disc, preview.trackNumber)
	end

	local blockHeight = styles.confirmTitleH + (#unchangedLines + #rows) * styles.confirmLineH
	local block = div():style(sty():column():w(content):h(blockHeight))
	block:children({ text(titleText):style(styles.confirmTitle) })
	for _, line in ipairs(unchangedLines) do
		block:children({ text("  " .. line):style(styles.confirmUnchanged) })
	end
	for _, row in ipairs(rows) do
		local children = { text(row.label .. ": "):style(styles.diffLabel) }
		if row.kind == "changed" or row.kind == "removed" then
			children[#children + 1] = text("- " .. (row.before or "")):style(styles.confirmRemove)
		end
		if row.kind == "changed" or row.kind == "added" then
			children[#children + 1] = text("+ " .. (row.after or "")):style(styles.confirmAdd)
		end
		block:children({ div():style(styles.diffRow):clip():children(children) })
	end
	return block, blockHeight
end

---@param app beat.App
---@param overlayInstance beat.OverlayInstance<beat.OverlayState>
---@param window wonderland.RenderWindow
---@return wonderland.Element
function overlay.view(app, overlayInstance, window)
	local state = overlayInstance.state --[[@as mb.OverlayState]]
	local theme = app.services.appearance.theme
	local ctx = app:ui(window)
	local styles = stylesFor(theme, ctx:panelWidth(700), window)
	local width = styles.width
	local content = styles.content
	local pad = styles.pad
	local gap = styles.gap
	local bodyGap = theme:px(8)
	local maxPanelHeight = math.min(theme:px(640), math.max(theme:px(240), window.height - theme:px(32)))
	local fixedWithoutBody = pad * 2 + styles.headingH + styles.subtitleH + styles.lineH + styles.actionsH + gap * 3

	local selectedIndex, selectedCandidate = selectedOf(state)
	local bodyChildren = {}
	local bodyHeights = {}

	---@param element wonderland.Element
	---@param height number
	local function add(element, height)
		bodyChildren[#bodyChildren + 1] = element
		bodyHeights[#bodyHeights + 1] = height
	end

	if state.step == "choose" then
		add(text("Candidates"):style(styles.section), styles.sectionH)
		if #state.candidates == 0 then
			local message = state.loading and "Searching MusicBrainz…" or (state.error or "No candidates.")
			add(text(message):style(styles.trackMuted), styles.trackRowH)
		else
			local rows = {}
			local rowGap = theme:px(4)
			for index, candidate in ipairs(state.candidates) do
				local selected = candidate.id == state.selectedId
				local cover = coverBox(app, ctx, theme, candidate.coverPath, styles.candidateCover, theme:radius("sm"))
				local column = div()
					:style(sty():column():w(styles.candidateTextWidth):gap(theme:px(2)):justify("center"))
					:children({
						text(candidate.title ~= "" and candidate.title or "(untitled)"):style(styles.candidateTitle),
						text(candidateSubtitle(candidate)):style(styles.candidateSubtitle)
					})
				local scoreColumn = div()
					:style(sty():column():w(styles.scoreWidth):gap(theme:px(2)):align("end"):justify("center"))
					:children({
						text(string.format("%d%%", math.floor(candidate.score + 0.5))):style(styles.score),
						selected and text("Selected"):style(styles.selectedTag) or div():style(sty():h(theme:px(14)))
					})
				local select = { type = "musicbrainz:select", custom = true, index = index }
				rows[#rows + 1] = div()
					:style(selected and styles.candidateRowSelected or styles.candidateRow)
					:hover(styles.candidateRowHover)
					:onClick(select)
					:children({ cover, column, scoreColumn })
			end
			local blockHeight = #rows * styles.candidateH + math.max(0, #rows - 1) * rowGap
			local block = div():style(sty():column():w(content):h(blockHeight):gap(rowGap)):children(rows)
			add(block, blockHeight)
		end

		if selectedCandidate ~= nil then
			add(text("Selected release"):style(styles.section), styles.sectionH)
			if selectedCandidate.loading then
				local loadingRow = div()
					:style(sty():row():w(content):h(styles.detailCover):gap(theme:px(12)):align("center"))
					:children({
						coverBox(app, ctx, theme, selectedCandidate.coverPath, styles.candidateCover, theme:radius("sm")),
						text("Loading release details…"):style(theme:s():text(theme:type("sm")):fg(theme:color("muted")))
					})
				add(loadingRow, styles.detailCover)
			else
				local metaLines = metadataLines(selectedCandidate)
				local metaHeight = #metaLines * styles.detailLineH
				local topHeight = math.max(styles.detailCover, metaHeight)
				local right = div():style(sty():column():w(styles.detailTextWidth):gap(0):justify("center"))
				for _, line in ipairs(metaLines) do right:children({ text(line):style(styles.detailLine) }) end
				local top = div()
					:style(sty():row():w(content):h(topHeight):gap(theme:px(12)):align("start"))
					:children({
						coverBox(app, ctx, theme, selectedCandidate.coverPath, styles.detailCover, theme:radius("md")),
						right
					})
				add(top, topHeight)

				add(text("Release tracks (" .. tostring(#selectedCandidate.tracks) .. ")"):style(styles.section), styles.sectionH)
				for _, track in ipairs(selectedCandidate.tracks) do
					local localText
					if track.mapped then
						localText = "local: " .. (track.localTitle or "?") .. " " .. fmtSeconds(track.localDuration)
					else
						localText = "not in local library"
					end
					local numberText = track.number ~= nil and tostring(track.number) or "?"
					local line = string.format(
						"d%d t%s  %s  (%s)  ·  %s",
						track.disc,
						numberText,
						track.title,
						fmtMs(track.length),
						localText
					)
					add(text(line):style(track.mapped and styles.trackTitle or styles.trackMuted), styles.trackRowH)
				end
				for _, preview in ipairs(selectedCandidate.previews) do
					if not preview.matched then
						local line = "Local: " .. preview.localTitle .. " (" .. fmtSeconds(preview.localDuration) .. ") — not matched"
						add(text(line):style(styles.trackDanger), styles.trackRowH)
					end
				end
			end
		end
	else
		-- Confirmation page: exactly what each track and field will change to, with Back and Apply.
		if selectedCandidate ~= nil then
			local cover = coverBox(app, ctx, theme, selectedCandidate.coverFullPath or selectedCandidate.coverPath, styles.detailCover, theme:radius("md"))
			local right = div():style(sty():column():w(styles.detailTextWidth):gap(theme:px(2)):justify("center"))
			right:children({ text(selectedCandidate.title):style(styles.detailTitle) })
			local lines = {
				selectedCandidate.artist ~= "" and selectedCandidate.artist or "—",
				(selectedCandidate.date or tostring(selectedCandidate.year or "—")) .. "  ·  " .. (selectedCandidate.country or "—"),
				mediumsText(selectedCandidate) .. "  ·  " .. typeText(selectedCandidate),
				string.format("%d/%d tracks mapped  ·  %d%%", selectedCandidate.matchedTracks, selectedCandidate.totalTracks, math.floor(selectedCandidate.score + 0.5))
			}
			for _, line in ipairs(lines) do right:children({ text(line):style(styles.detailLine) }) end
			local summary = div()
				:style(sty():row():w(content):h(styles.detailCover):gap(theme:px(12)):align("start"))
				:children({ cover, right })
			add(summary, styles.detailCover)

			local coverNote
			if not state.coverSupported then
				coverNote = "Cover writing isn't available in this version of beat yet."
			elseif state.setCover then
				if selectedCandidate.coverFullPath ~= nil then
					coverNote = "The front cover will be embedded in each file."
				elseif selectedCandidate.coverFullFailed then
					coverNote = "The cover could not be downloaded."
				else
					coverNote = "Downloading cover…"
				end
			else
				coverNote = "Leave each file's current picture alone."
			end
			local checkbox
			if state.coverSupported then
				checkbox = ui.checkbox(ctx, { checked = state.setCover, onClick = TOGGLE_COVER, size = theme:px(20), target = theme:px(28) })
			else
				checkbox = div():style(sty():size(theme:px(20), theme:px(20)):row():align("center"):justify("center")):children({
					div():style(styles.disabledCheck)
				})
			end
			local coverRow = div()
				:style(sty():row():w(content):h(styles.checkboxH):gap(theme:px(8)):align("center"))
				:children({
					checkbox,
					text("Also set cover"):style(theme:s():text(theme:type("sm")):fg(state.coverSupported and theme:color("text") or theme:color("muted"))),
					div():style(sty():row():w(content - theme:px(180)):h(styles.checkboxH):align("center")):children({
						text(coverNote):style(styles.checkboxNote)
					})
				})
			add(coverRow, styles.checkboxH)

			add(text("Tag changes"):style(styles.section), styles.sectionH)
			for index, preview in ipairs(selectedCandidate.previews) do
				if not preview.matched then
					local blockHeight = styles.confirmTitleH + styles.confirmLineH
					local block = div()
						:style(sty():column():w(content):h(blockHeight))
						:children({
							text(tostring(index) .. ". " .. preview.localTitle .. " — not mapped"):style(styles.confirmDanger),
							text("No tags will be written for this track."):style(styles.confirmMuted)
						})
					add(block, blockHeight)
				else
					local block, blockHeight = diffBlock(preview, index, styles, content)
					add(block, blockHeight)
				end
			end
		end
	end

	local contentHeight = 0
	for _, height in ipairs(bodyHeights) do contentHeight = contentHeight + height end
	if #bodyHeights > 1 then contentHeight = contentHeight + bodyGap * (#bodyHeights - 1) end
	local bodyMax = math.max(theme:px(120), maxPanelHeight - fixedWithoutBody - gap)
	local bodyHeight = 0
	if contentHeight > 0 then
		if contentHeight <= bodyMax then
			bodyHeight = contentHeight
		else
			-- Stop on an item boundary so the last row in the viewport is whole rather than clipped.
			local prefix = 0
			for index, height in ipairs(bodyHeights) do
				local step = (index > 1 and bodyGap or 0) + height
				if prefix + step <= bodyMax then prefix = prefix + step else break end
			end
			if prefix <= 0 then prefix = math.min(contentHeight, bodyMax) end
			bodyHeight = prefix
		end
	end
	local panelHeight = fixedWithoutBody + (bodyHeight > 0 and (gap + bodyHeight) or 0)
	if panelHeight > maxPanelHeight then panelHeight = maxPanelHeight end

	local headingRow = div()
		:style(sty():row():w(content):h(styles.headingH):align("center"):justify("space-between"))
		:children({
			text(state.step == "confirm" and "Confirm changes" or state.heading):style(styles.heading),
			ui.iconButton(ctx, { name = "close", size = theme:px(28), onClick = DISMISS })
		})

	local statusLine
	if state.error ~= nil then
		statusLine = text(state.error):style(styles.error)
	elseif state.loading or state.status ~= "" then
		statusLine = text(state.status ~= "" and state.status or "Searching MusicBrainz…"):style(styles.status)
	elseif selectedCandidate ~= nil and selectedCandidate.loading then
		statusLine = text("Loading release details…"):style(styles.status)
	elseif state.step == "confirm" and selectedCandidate ~= nil then
		local changed = 0
		local total = 0
		for _, preview in ipairs(selectedCandidate.previews) do
			total = total + 1
			if preview.matched and #preview.changes > 0 then changed = changed + 1 end
		end
		statusLine = text(string.format("%d of %d tracks will change", changed, total)):style(styles.status)
	elseif selectedCandidate ~= nil then
		statusLine = text(metadataLines(selectedCandidate)[4]):style(styles.status)
	else
		statusLine = text("Select a match to see its details and tag changes."):style(styles.status)
	end

	local children = {
		headingRow,
		text(selectedCandidate ~= nil and (selectedCandidate.title .. " — " .. selectedCandidate.artist) or state.subtitle):style(styles.subtitle),
		statusLine
	}

	if bodyHeight > 0 then
		local scrollMax = math.max(0, contentHeight - bodyHeight)
		local offset = math.min(app.services.scroll:offset(state.scrollKey), scrollMax)
		app.services.scroll:setLimit(state.scrollKey, scrollMax)
		state.scrollMax = scrollMax
		local body = div()
			:style(sty():column():w(content):h(bodyHeight):gap(bodyGap))
			:scroll(offset)
			:onScroll(assert(state.scrollHandler))
			:children(bodyChildren)
		children[#children + 1] = body
	end

	local canNext = state.step == "choose" and selectedCandidate ~= nil and not selectedCandidate.loading
	local coverReady = true
	if state.coverSupported and state.setCover and selectedCandidate ~= nil then
		coverReady = selectedCandidate.coverFullPath ~= nil
	end
	local tagChanges = selectedCandidate ~= nil and not selectedCandidate.loading and hasTagChanges(selectedCandidate)
	local coverChange = state.coverSupported and state.setCover and selectedCandidate ~= nil and coverReady
	local canApply = state.step == "confirm" and selectedCandidate ~= nil and not selectedCandidate.loading and coverReady and (tagChanges or coverChange)

	local actions
	if state.step == "choose" then
		local nextControl
		if canNext then
			nextControl = ui.button(ctx, { label = "Review changes", onClick = NEXT, variant = "primary", height = theme:px(32), width = theme:px(112) })
		else
			nextControl = div():style(sty():h(theme:px(32)):w(theme:px(112)):row():align("center"):justify("center"):radius(theme:radius("sm")):bg(theme:color("hover")):border(theme:px(1), theme:color("border"))):children({
				text("Review changes"):style(styles.disabledButtonLabel)
			})
		end
		actions = div():style(styles.actions):children({
			ui.button(ctx, { label = "Cancel", onClick = DISMISS, height = theme:px(32), width = theme:px(82) }),
			nextControl
		})
	else
		local applyControl
		if canApply then
			applyControl = ui.button(ctx, { label = "Apply", onClick = APPLY, variant = "primary", height = theme:px(32), width = theme:px(82) })
		else
			applyControl = div():style(sty():h(theme:px(32)):w(theme:px(82)):row():align("center"):justify("center"):radius(theme:radius("sm")):bg(theme:color("hover")):border(theme:px(1), theme:color("border"))):children({
				text("Apply"):style(styles.disabledButtonLabel)
			})
		end
		actions = div():style(styles.actions):children({
			ui.button(ctx, { label = "Back", onClick = BACK, height = theme:px(32), width = theme:px(82) }),
			applyControl
		})
	end
	children[#children + 1] = actions

	local panel = div()
		:style(
			sty()
				:w(width):h(panelHeight):column():pad(pad):gap(gap):radius(theme:radius("lg"))
				:bg(theme:color("elevated")):border(theme:px(1), theme:color("border"))
				:shadow(0, theme:px(14), theme:px(36), "#00000099")
		)
		:onClick(KEEP)
		:children(children)
	return div():style(styles.backdrop):onClick(DISMISS):children({ panel })
end

return overlay
