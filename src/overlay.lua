-- The MusicBrainz match dialog, in two steps: choose a release (with cover art, metadata and its
-- track list with durations beside the local files') and then confirm the exact tag changes
-- before anything is written. The album or track being matched heads the dialog; what the search
-- is doing shows beside a spinner, and the busy text only while a 503/429 backoff counts down.
-- Scores are coloured against the live preselect threshold. Apply is disabled when nothing would
-- change, and the optional cover checkbox lights up only when beat reports cover writing support.
local wonderland = require("wonderland")
local ui = require("beat-ui")
local measure = require("beat.app.components.helpers.measure")
local styleCache = require("beat.app.components.helpers.styles")
local spinner = require("beat.app.components.spinner")
local mb = require("beat-musicbrainz.client")
local writer = require("beat-musicbrainz.writer")
local status = require("beat-musicbrainz.status")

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
---@field title string # The local album or track being matched
---@field artist string
---@field progress mb.Progress? # What the search is doing; nil once it has finished or failed
---@field final boolean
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

	local title, artist
	if kind == "track" then
		local track = library:track(id)
		if track == nil then return nil end
		title, artist = track.title, track.artist
	else
		local album = library:album(id)
		if album == nil or #album.tracks == 0 then return nil end
		title, artist = album.title, album.artist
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
		title = title,
		artist = artist,
		progress = { phase = kind == "track" and "recordings" or "releases" },
		final = false,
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
	return message.type == "musicbrainz:progress" and type(message.token) == "number" and type(message.progress) == "table"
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

---@param app beat.App
---@param overlayInstance beat.OverlayInstance<beat.OverlayState>
---@param message beat.AnyMessage
---@return boolean
function overlay.update(app, overlayInstance, message)
	local state = overlayInstance.state --[[@as mb.OverlayState]]
	if isProgress(message) then
		if message.token ~= state.token then return false end
		state.progress = message.progress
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
		state.final = message.final == true
		if state.final then state.progress = nil end
		state.error = nil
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
		state.progress = nil
		state.error = message.message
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
				local writeChanges = writer.changesFor(preview, app.services.library.current)
				if coverPath ~= nil then writeChanges = writer.withCover(writeChanges, coverPath) end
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
---@field titleH number
---@field artistH number
---@field statusH number
---@field spinnerSize number
---@field sectionH number
---@field candidateH number
---@field candidateCover number
---@field candidateTextWidth number
---@field scoreWidth number
---@field metaH number
---@field metaGap number
---@field detailCover number
---@field detailTextWidth number
---@field detailTitleH number
---@field fieldH number
---@field fieldColumns number
---@field fieldColumnWidth number
---@field trackH number
---@field numberWidth number
---@field lengthWidth number
---@field trackTitleWidth number
---@field localTitleWidth number
---@field cellGap number
---@field checkboxH number
---@field actionsH number
---@field blockTitleH number
---@field diffH number
---@field title wonderland.StyleBuilder
---@field artist wonderland.StyleBuilder
---@field statusText wonderland.StyleBuilder
---@field statusBusy wonderland.StyleBuilder
---@field error wonderland.StyleBuilder
---@field statusRow wonderland.StyleBuilder
---@field section wonderland.StyleBuilder
---@field candidateTitle wonderland.StyleBuilder
---@field metaRow wonderland.StyleBuilder
---@field candidateRow wonderland.StyleBuilder
---@field candidateRowSelected wonderland.StyleBuilder
---@field candidateRowHover wonderland.StyleBuilder
---@field detailTitle wonderland.StyleBuilder
---@field detailArtist wonderland.StyleBuilder
---@field fieldLabel wonderland.StyleBuilder
---@field fieldValue wonderland.StyleBuilder
---@field fieldRow wonderland.StyleBuilder
---@field trackRow wonderland.StyleBuilder
---@field trackTitle wonderland.StyleBuilder
---@field localTitle wonderland.StyleBuilder
---@field localMissing wonderland.StyleBuilder
---@field headTitle wonderland.StyleBuilder
---@field headLocal wonderland.StyleBuilder
---@field unmatchedTitle wonderland.StyleBuilder
---@field blockRow wonderland.StyleBuilder
---@field blockDivider wonderland.StyleBuilder
---@field blockTop wonderland.StyleBuilder
---@field diffEmpty wonderland.StyleBuilder
---@field halfDivider wonderland.StyleBuilder
---@field showPill boolean # Whether candidate rows have room for the type pill; the same for every row
---@field bodyWrap table<number, { wrap: wonderland.StyleBuilder, edge: wonderland.StyleBuilder }> # By body height: the body's box and the hairline under it when it scrolls further
---@field blockBox table<number, wonderland.StyleBuilder> # By block height
---@field blockLeadH number # The hairline and the room above a track's subheading
---@field blockTitle wonderland.StyleBuilder
---@field blockTitleDanger wonderland.StyleBuilder
---@field blockNote wonderland.StyleBuilder
---@field diffKey wonderland.StyleBuilder
---@field diffBefore wonderland.StyleBuilder
---@field diffAfter wonderland.StyleBuilder
---@field diffBeforeChanged wonderland.StyleBuilder
---@field diffAfterChanged wonderland.StyleBuilder
---@field diffHeaderKey wonderland.StyleBuilder
---@field diffHeaderValue wonderland.StyleBuilder
---@field diffRow wonderland.StyleBuilder
---@field checkboxNote wonderland.StyleBuilder
---@field disabledCheck wonderland.StyleBuilder
---@field disabledButtonLabel wonderland.StyleBuilder
---@field actions wonderland.StyleBuilder
---@field backdrop wonderland.StyleBuilder
---@field scoreColumn wonderland.StyleBuilder
---@field candidateColumn wonderland.StyleBuilder
---@field summaryRight wonderland.StyleBuilder
---@field summaryScoreRow wonderland.StyleBuilder
---@field summaryMeta wonderland.StyleBuilder
---@field fieldCell wonderland.StyleBuilder
---@field sectionSpacer wonderland.StyleBuilder
---@field headerTitleRow wonderland.StyleBuilder
---@field headerSpacer wonderland.StyleBuilder
---@field coverRow wonderland.StyleBuilder
---@field coverLabel wonderland.StyleBuilder
---@field coverLabelDisabled wonderland.StyleBuilder
---@field coverNoteRow wonderland.StyleBuilder
---@field disabledCheckBox wonderland.StyleBuilder
---@field disabledButton table<number, wonderland.StyleBuilder> # By width
---@field unmatchedNote wonderland.StyleBuilder
---@field numberSpacer wonderland.StyleBuilder
---@field faceMeasure table<mb.Face, wonderland.StyleBuilder> # Right-aligned faces without a width, for measuring
---@field faceSize table<mb.Face, number>
---@field faceBuild table<mb.Face, fun(width: number): wonderland.StyleBuilder>
---@field faceSized table<mb.Face, table<number, wonderland.StyleBuilder>> # By face, then ink width
---@field numberBox wonderland.StyleBuilder
---@field lengthBox wonderland.StyleBuilder
---@field metaMeasure wonderland.StyleBuilder # A meta piece's face without a width, for measuring
---@field metaText table<number, wonderland.StyleBuilder> # By width: a meta piece sized to its text
---@field pill table<number, wonderland.StyleBuilder> # By width: the box of a pill
---@field pillText table<number, wonderland.StyleBuilder> # By width: a pill's label
---@field statusLabel table<number, wonderland.StyleBuilder> # By width: the status label beside the spinner

---@alias mb.Face "success"|"warning"|"muted"|"mapped"|"number"|"headNumber"|"length"|"localLength"|"headLength"|"blockNumber"

---@type mb.Face[]
local FACES = { "success", "warning", "muted", "mapped", "number", "headNumber", "length", "localLength", "headLength", "blockNumber" }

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
	local pad = theme:px(18)
	local gap = theme:px(12)
	local content = width - pad * 2
	local titleH = math.floor(theme:type("xl") * 1.3)
	local artistH = theme:px(20)
	local statusH = theme:px(22)
	local sectionH = math.floor(theme:type("lg") * 1.4)
	local candidateH = theme:px(56)
	local candidateCover = theme:px(40)
	local rowPad = theme:px(8)
	local rowGap = theme:px(12)
	local scoreWidth = theme:px(52)
	local candidateTextWidth = content - rowPad * 2 - candidateCover - scoreWidth - rowGap * 2
	local metaH = theme:px(18)
	local detailCover = theme:px(104)
	local detailTextWidth = content - detailCover - theme:px(14)
	local detailTitleH = math.floor(theme:type("md") * 1.4)
	local fieldH = theme:px(17)
	local fieldColumns = detailTextWidth >= theme:px(380) and 2 or 1
	local cellGap = theme:px(8)
	local fieldColumnWidth = math.floor((detailTextWidth - cellGap * (fieldColumns - 1)) / fieldColumns)
	local fieldLabelWidth = theme:px(58)
	local trackH = theme:px(24)
	local numberWidth = theme:px(28)
	local lengthWidth = theme:px(40)
	-- Five cells and the hairline between the release half and the file half, each with a gap.
	local cellsLeft = content - numberWidth - lengthWidth * 2 - cellGap * 5 - theme:px(1)
	local trackTitleWidth = math.floor(cellsLeft * 0.55)
	local localTitleWidth = cellsLeft - trackTitleWidth
	local blockTitleH = theme:px(24)
	local diffH = theme:px(18)
	local diffKeyWidth = theme:px(92)
	local diffValueWidth = math.max(theme:px(40), math.floor((content - diffKeyWidth - cellGap * 2) / 2))

	local function rowStyle()
		return sty():row():w(content):h(candidateH):pad(0, rowPad, 0, rowPad):gap(rowGap):align("center"):radius(theme:radius("md"))
	end
	-- Numbers that line up on their right edge: the text box is as wide as its ink and sits at the
	-- end of a fixed-width cell, since a text's own automatic width fills the cell from the left.
	---@type table<mb.Face, { size: string, weight: string?, colour: string }>
	local faceSpecs = {
		success = { size = "md", weight = "bold", colour = "success" },
		warning = { size = "md", weight = "bold", colour = "warning" },
		muted = { size = "md", weight = "bold", colour = "muted" },
		mapped = { size = "xs", colour = "faint" },
		number = { size = "xs", colour = "faint" },
		headNumber = { size = "xs", weight = "semibold", colour = "faint" },
		length = { size = "xs", colour = "muted" },
		localLength = { size = "xs", colour = "faint" },
		headLength = { size = "xs", weight = "semibold", colour = "faint" },
		blockNumber = { size = "base", weight = "semibold", colour = "faint" }
	}
	---@type table<mb.Face, wonderland.StyleBuilder>
	local faceMeasure = {}
	---@type table<mb.Face, number>
	local faceSize = {}
	---@type table<mb.Face, fun(width: number): wonderland.StyleBuilder>
	local faceBuild = {}
	---@type table<mb.Face, table<number, wonderland.StyleBuilder>>
	local faceSized = {}
	for _, face in ipairs(FACES) do
		local spec = faceSpecs[face]
		local size = theme:type(spec.size)
		local weight = spec.weight or "regular"
		faceMeasure[face] = theme:s():text(size):weight(weight)
		faceSize[face] = size
		faceBuild[face] = function(inkWidth)
			return theme:s():w(inkWidth):text(size):weight(weight):fg(theme:color(spec.colour))
		end
		faceSized[face] = {}
	end

	record = {
		width = width,
		windowWidth = window.width,
		windowHeight = window.height,
		content = content,
		pad = pad,
		gap = gap,
		titleH = titleH,
		artistH = artistH,
		statusH = statusH,
		spinnerSize = theme:px(16),
		sectionH = sectionH,
		candidateH = candidateH,
		candidateCover = candidateCover,
		candidateTextWidth = candidateTextWidth,
		scoreWidth = scoreWidth,
		metaH = metaH,
		metaGap = theme:px(10),
		detailCover = detailCover,
		detailTextWidth = detailTextWidth,
		detailTitleH = detailTitleH,
		fieldH = fieldH,
		fieldColumns = fieldColumns,
		fieldColumnWidth = fieldColumnWidth,
		trackH = trackH,
		numberWidth = numberWidth,
		lengthWidth = lengthWidth,
		trackTitleWidth = trackTitleWidth,
		localTitleWidth = localTitleWidth,
		cellGap = cellGap,
		checkboxH = theme:px(28),
		actionsH = theme:px(34),
		blockTitleH = blockTitleH,
		diffH = diffH,
		title = theme:s():w(content - theme:px(40)):h(titleH):text(theme:type("xl")):weight("bold"):fg(theme:color("text")):ellipsis(),
		artist = theme:s():w(content):h(artistH):text(theme:type("base")):fg(theme:color("muted")):ellipsis(),
		statusText = theme:s():w(content):h(statusH):text(theme:type("sm")):fg(theme:color("muted")):ellipsis(),
		statusBusy = theme:s():text(theme:type("sm")):weight("semibold"):fg(theme:color("warning")):ellipsis(),
		error = theme:s():w(content):h(statusH):text(theme:type("sm")):fg(theme:color("danger")):ellipsis(),
		statusRow = sty():row():w(content):h(statusH):gap(theme:px(8)):align("center"),
		section = theme:s():w(content):h(sectionH):text(theme:type("lg")):weight("bold"):fg(theme:color("text")),
		candidateTitle = theme:s():w(candidateTextWidth):h(theme:px(20)):text(theme:type("sm")):weight("semibold"):fg(theme:color("text")):ellipsis(),
		metaRow = sty():row():w(candidateTextWidth):h(metaH):gap(theme:px(10)):align("center"),
		candidateRow = rowStyle(),
		candidateRowHover = rowStyle():bg(theme:color("hover")),
		candidateRowSelected = rowStyle():bg(theme:color("accent", 0.14)):border(theme:px(1), theme:color("accent", 0.7)),
		detailTitle = theme:s():w(detailTextWidth):h(detailTitleH):text(theme:type("md")):weight("bold"):fg(theme:color("text")):ellipsis(),
		detailArtist = theme:s():w(detailTextWidth):h(theme:px(20)):text(theme:type("sm")):fg(theme:color("muted")):ellipsis(),
		fieldLabel = theme:s():w(fieldLabelWidth):h(fieldH):text(theme:type("xs")):fg(theme:color("faint")):ellipsis(),
		fieldValue = theme:s():w(fieldColumnWidth - fieldLabelWidth - theme:px(6)):h(fieldH):text(theme:type("xs")):fg(theme:color("text")):ellipsis(),
		fieldRow = sty():row():w(detailTextWidth):h(fieldH):gap(cellGap),
		trackRow = sty():row():w(content):h(trackH):gap(cellGap):align("center"),
		trackTitle = theme:s():w(trackTitleWidth):text(theme:type("sm")):fg(theme:color("text")):ellipsis(),
		localTitle = theme:s():w(localTitleWidth):text(theme:type("sm")):fg(theme:color("muted")):ellipsis(),
		localMissing = theme:s():w(localTitleWidth):text(theme:type("sm")):fg(theme:color("faint")):italic():ellipsis(),
		headTitle = theme:s():w(trackTitleWidth):text(theme:type("xs")):weight("semibold"):fg(theme:color("faint")),
		headLocal = theme:s():w(localTitleWidth):text(theme:type("xs")):weight("semibold"):fg(theme:color("faint")),
		unmatchedTitle = theme:s():w(trackTitleWidth + localTitleWidth + lengthWidth + cellGap * 3 + theme:px(1)):text(theme:type("sm")):fg(theme:color("danger")):ellipsis(),
		blockRow = sty():row():w(content):h(blockTitleH):gap(theme:px(6)):align("center"),
		blockDivider = sty():w(content):h(theme:px(1)):bg(theme:color("border")),
		blockTop = sty():w(content):h(theme:px(8)),
		blockTitle = theme:s():w(content - theme:px(40)):text(theme:type("base")):weight("semibold"):fg(theme:color("text")):ellipsis(),
		blockTitleDanger = theme:s():w(content - theme:px(40)):text(theme:type("base")):weight("semibold"):fg(theme:color("danger")):ellipsis(),
		diffEmpty = theme:s():w(diffValueWidth):h(diffH):text(theme:type("xs")):fg(theme:color("faint")),
		halfDivider = sty():w(theme:px(1)):h(trackH):bg(theme:color("border")),
		showPill = candidateTextWidth >= theme:px(400),
		bodyWrap = {},
		blockBox = {},
		blockLeadH = theme:px(1) + theme:px(8),
		blockNote = theme:s():w(content - numberWidth - cellGap):text(theme:type("xs")):fg(theme:color("muted")):ellipsis(),
		diffKey = theme:s():w(diffKeyWidth):h(diffH):text(theme:type("xs")):fg(theme:color("muted")):ellipsis(),
		diffBefore = theme:s():w(diffValueWidth):h(diffH):text(theme:type("xs")):fg(theme:color("text")):ellipsis(),
		diffAfter = theme:s():w(diffValueWidth):h(diffH):text(theme:type("xs")):fg(theme:color("text")):ellipsis(),
		diffBeforeChanged = theme:s():w(diffValueWidth):h(diffH):text(theme:type("xs")):weight("semibold"):fg(theme:color("danger")):ellipsis(),
		diffAfterChanged = theme:s():w(diffValueWidth):h(diffH):text(theme:type("xs")):weight("semibold"):fg(theme:color("success")):ellipsis(),
		diffHeaderKey = theme:s():w(diffKeyWidth):h(diffH):text(theme:type("xs")):weight("semibold"):fg(theme:color("faint")):ellipsis(),
		diffHeaderValue = theme:s():w(diffValueWidth):h(diffH):text(theme:type("xs")):weight("semibold"):fg(theme:color("faint")):ellipsis(),
		diffRow = sty():row():w(content):h(diffH):gap(cellGap):align("center"),
		checkboxNote = theme:s():text(theme:type("xs")):fg(theme:color("muted")):ellipsis(),
		disabledCheck = sty():size(theme:px(20), theme:px(20)):radius(theme:radius("sm")):bg(theme:color("hover")):border(theme:px(2), theme:color("muted")),
		disabledButtonLabel = theme:s():text(theme:type("sm")):weight("semibold"):fg(theme:color("faint")),
		actions = sty():row():w(content):h(theme:px(34)):gap(theme:px(8)):align("center"):justify("end"),
		backdrop = sty():size(window.width, window.height):offset(0, 0):z(132):column():align("center"):justify("center"):bg(theme:color("overlay")),
		scoreColumn = sty():column():w(scoreWidth):gap(theme:px(2)):align("end"):justify("center"),
		candidateColumn = sty():column():w(candidateTextWidth):gap(theme:px(2)):justify("center"),
		summaryRight = sty():column():w(detailTextWidth),
		summaryScoreRow = sty():row():w(detailTextWidth):h(theme:px(24)):gap(theme:px(10)):align("center"),
		summaryMeta = sty():row():w(detailTextWidth - scoreWidth - theme:px(10)):h(metaH):gap(theme:px(10)):align("center"),
		fieldCell = sty():row():w(fieldColumnWidth):h(fieldH):gap(theme:px(6)),
		sectionSpacer = sty():w(content):h(theme:px(10)),
		headerTitleRow = sty():row():w(content):h(titleH):align("center"):justify("space-between"),
		headerSpacer = sty():w(content):h(theme:px(6)),
		coverRow = sty():row():w(content):h(theme:px(28)):gap(theme:px(10)):align("center"),
		coverLabel = theme:s():w(theme:px(110)):text(theme:type("sm")):fg(theme:color("text")),
		coverLabelDisabled = theme:s():w(theme:px(110)):text(theme:type("sm")):fg(theme:color("muted")),
		coverNoteRow = sty():row():w(content - theme:px(160)):h(theme:px(28)):gap(theme:px(6)):align("center"),
		disabledCheckBox = sty():size(theme:px(20), theme:px(20)):row():align("center"):justify("center"),
		disabledButton = {},
		unmatchedNote = sty():row():w(content):h(diffH):gap(cellGap),
		numberSpacer = sty():w(numberWidth):h(diffH),
		faceMeasure = faceMeasure,
		faceSize = faceSize,
		faceBuild = faceBuild,
		faceSized = faceSized,
		numberBox = sty():row():w(numberWidth):h(trackH):align("center"):justify("end"),
		lengthBox = sty():row():w(lengthWidth):h(trackH):align("center"):justify("end"),
		metaMeasure = theme:s():text(theme:type("xs")),
		metaText = {},
		pill = {},
		pillText = {},
		statusLabel = {}
	}
	byKey[0] = record
	return record
end

--- A meta piece's text, as wide as the estimate of what it says: the layout's automatic width
--- fills the row rather than shrinking to the text.
---@param theme beat.Theme
---@param styles mb.Styles
---@param width number
---@return wonderland.StyleBuilder
local function metaTextStyle(theme, styles, width)
	local style = styles.metaText[width]
	if style == nil then
		style = theme:s():w(width):h(styles.metaH):text(theme:type("xs")):fg(theme:color("muted"))
		styles.metaText[width] = style
	end
	return style
end

--- A pill's label: no height of its own, so the pill's row centres the line rather than the
--- text box starting at the pill's top edge.
---@param theme beat.Theme
---@param styles mb.Styles
---@param width number
---@return wonderland.StyleBuilder
local function pillTextStyle(theme, styles, width)
	local style = styles.pillText[width]
	if style == nil then
		style = theme:s():w(width):text(theme:type("xs")):weight("semibold"):fg(theme:color("muted"))
		styles.pillText[width] = style
	end
	return style
end

---@param theme beat.Theme
---@param styles mb.Styles
---@param width number
---@return wonderland.StyleBuilder
local function pillStyle(theme, styles, width)
	local style = styles.pill[width]
	if style == nil then
		style = sty():w(width):h(styles.metaH + theme:px(2)):row():align("center"):justify("center"):radius(theme:radius("full"))
			:bg(theme:color("hover")):border(theme:px(1), theme:color("border"))
		styles.pill[width] = style
	end
	return style
end

---@param theme beat.Theme
---@param styles mb.Styles
---@param width number
---@return wonderland.StyleBuilder
local function statusLabelStyle(theme, styles, width)
	local style = styles.statusLabel[width]
	if style == nil then
		style = theme:s():w(width):h(styles.statusH):text(theme:type("sm")):fg(theme:color("muted")):ellipsis()
		styles.statusLabel[width] = style
	end
	return style
end

--- A text box exactly as wide as its ink in one of the right-aligned faces.
---@param app beat.App
---@param styles mb.Styles
---@param face mb.Face
---@param value string
---@return wonderland.Element
local function inked(app, styles, face, value)
	local ink = measure.width(app, value, styles.faceMeasure[face]) or measure.estimate(value, styles.faceSize[face], 0.5)
	local width = math.ceil(ink) + 1
	local sized = styles.faceSized[face]
	local style = sized[width]
	if style == nil then
		style = styles.faceBuild[face](width)
		sized[width] = style
	end
	return text(value):style(style)
end

--- A cell whose text sits against its right edge.
---@param app beat.App
---@param styles mb.Styles
---@param box wonderland.StyleBuilder
---@param face mb.Face
---@param value string
---@return wonderland.Element
local function rightCell(app, styles, box, face, value)
	if value == "" then return div():style(box) end
	return div():style(box):children({ inked(app, styles, face, value) })
end

---@param ms number?
---@return string
local function fmtMs(ms)
	if ms == nil then return "" end
	local total = math.floor(ms / 1000)
	return string.format("%d:%02d", math.floor(total / 60), total % 60)
end

---@param seconds number?
---@return string
local function fmtSeconds(seconds)
	if seconds == nil then return "" end
	local total = math.floor(seconds)
	return string.format("%d:%02d", math.floor(total / 60), total % 60)
end

--- The release's formats: one medium's name, or each distinct one with how many there are.
---@param candidate mb.Candidate
---@return string?
local function formatText(candidate)
	local order, counts = {}, {}
	for _, medium in ipairs(candidate.mediums) do
		local format = medium.format ~= nil and medium.format ~= "" and medium.format or "Unknown"
		if counts[format] == nil then
			order[#order + 1] = format
			counts[format] = 0
		end
		counts[format] = counts[format] + 1
	end
	if #order == 0 then return nil end
	local parts = {}
	for at, format in ipairs(order) do
		local count = counts[format]
		parts[at] = count > 1 and (tostring(count) .. "× " .. format) or format
	end
	return table.concat(parts, ", ")
end

---@param candidate mb.Candidate
---@return string?
local function typeText(candidate)
	local primary = candidate.releaseGroupType
	if primary == nil or primary == "" then return nil end
	if #candidate.secondaryTypes > 0 then return primary .. ", " .. table.concat(candidate.secondaryTypes, ", ") end
	return primary
end

---@param count number?
---@return string?
local function tracksText(count)
	if count == nil or count <= 0 then return nil end
	return tostring(count) .. (count == 1 and " track" or " tracks")
end

---@param candidate mb.Candidate
---@return string?
local function yearText(candidate)
	if candidate.year ~= nil then return tostring(candidate.year) end
	if candidate.date ~= nil and candidate.date ~= "" then return candidate.date:sub(1, 4) end
	return nil
end

---@param value string?
---@return boolean
local function present(value)
	return value ~= nil and value ~= ""
end

--- A row of separate meta pieces, each sized to its text with a gap between, and a pill for the
--- last one when asked; pieces that do not fit the width are left off rather than overflowing.
---@param app beat.App
---@param theme beat.Theme
---@param styles mb.Styles
---@param pieces string[]
---@param pill string?
---@param rowStyle wonderland.StyleBuilder
---@param width number
---@return wonderland.Element
local function metaRow(app, theme, styles, pieces, pill, rowStyle, width)
	local size = theme:type("xs")
	---@param value string
	---@return number
	local function inkWidth(value)
		local measured = measure.width(app, value, styles.metaMeasure) or measure.estimate(value, size, 0.5)
		return math.ceil(measured) + theme:px(2)
	end
	local row = div():style(rowStyle)
	local used = 0
	for _, piece in ipairs(pieces) do
		local pieceWidth = inkWidth(piece)
		local next = used + (used > 0 and styles.metaGap or 0) + pieceWidth
		if next > width then return row end
		used = next
		row:children({ text(piece):style(metaTextStyle(theme, styles, pieceWidth)) })
	end
	if pill ~= nil then
		local labelWidth = inkWidth(pill)
		local pillWidth = labelWidth + theme:px(14)
		if used + (used > 0 and styles.metaGap or 0) + pillWidth <= width then
			row:children({
				div():style(pillStyle(theme, styles, pillWidth)):children({ text(pill):style(pillTextStyle(theme, styles, labelWidth)) })
			})
		end
	end
	return row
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

--- A spinner with what is happening beside it; a backoff reads in the warning colour.
---@param app beat.App
---@param theme beat.Theme
---@param styles mb.Styles
---@param label string
---@param busy boolean
---@return wonderland.Element
local function spinnerRow(app, theme, styles, label, busy)
	local labelWidth = styles.content - styles.spinnerSize - theme:px(8)
	return div():style(styles.statusRow):children({
		spinner.view(app, styles.spinnerSize, theme:color(busy and "warning" or "accent")),
		text(label):style(busy and styles.statusBusy or statusLabelStyle(theme, styles, labelWidth))
	})
end

--- A score in its tier's colour, with the mapped track count under it, both against the right edge.
---@param app beat.App
---@param styles mb.Styles
---@param candidate mb.Candidate
---@param threshold number
---@return wonderland.Element
local function scoreColumn(app, styles, candidate, threshold)
	local children = {
		inked(app, styles, status.scoreTier(candidate.score, threshold), string.format("%d%%", math.floor(candidate.score + 0.5)))
	}
	if not candidate.loading and candidate.totalTracks > 0 then
		children[2] = inked(app, styles, "mapped", string.format("%d/%d", candidate.matchedTracks, candidate.totalTracks))
	end
	return div():style(styles.scoreColumn):children(children)
end

---@class mb.Field
---@field label string
---@field value string

---@param candidate mb.Candidate
---@return mb.Field[]
local function detailFields(candidate)
	---@type mb.Field[]
	local fields = {}
	---@param label string
	---@param value string?
	local function put(label, value)
		if value ~= nil and value ~= "" then fields[#fields + 1] = { label = label, value = value } end
	end
	put("Released", present(candidate.date) and candidate.date or yearText(candidate))
	put("Country", candidate.country)
	put("Format", formatText(candidate))
	put("Type", typeText(candidate))
	put("Label", candidate.label)
	put("Catalog", candidate.catalogNumber)
	put("Barcode", candidate.barcode)
	put("Status", candidate.status)
	put("Genre", candidate.genre)
	return fields
end

--- The cover, title, artist and score line every view of a release starts with; with `fields`,
--- the release's metadata as a label/value grid under them.
---@param app beat.App
---@param ctx beat.ui.Context
---@param theme beat.Theme
---@param styles mb.Styles
---@param candidate mb.Candidate
---@param threshold number
---@param coverPath string?
---@param withFields boolean
---@return wonderland.Element
---@return number
local function releaseSummary(app, ctx, theme, styles, candidate, threshold, coverPath, withFields)
	local right = div():style(styles.summaryRight)
	right:children({
		text(candidate.title ~= "" and candidate.title or "Untitled"):style(styles.detailTitle),
		text(candidate.artist):style(styles.detailArtist)
	})
	local rightHeight = styles.detailTitleH + theme:px(20)

	local scoreRow = div():style(styles.summaryScoreRow)
	local scoreText = string.format("%d%%", math.floor(candidate.score + 0.5))
	scoreRow:children({ inked(app, styles, status.scoreTier(candidate.score, threshold), scoreText) })
	local pieces = {
		string.format("%d of %d tracks mapped", candidate.matchedTracks, candidate.totalTracks),
		string.format("Titles %d%%", math.floor(candidate.titleSimilarity * 100 + 0.5))
	}
	scoreRow:children({ metaRow(app, theme, styles, pieces, nil, styles.summaryMeta, styles.detailTextWidth - styles.scoreWidth) })
	right:children({ scoreRow })
	rightHeight = rightHeight + theme:px(24)

	if withFields then
		local fields = detailFields(candidate)
		local columns = styles.fieldColumns
		local rows = math.ceil(#fields / columns)
		if rows > 0 then
			local grid = div():style(sty():column():w(styles.detailTextWidth):h(rows * styles.fieldH + theme:px(6)):pad(theme:px(6), 0, 0, 0))
			for row = 1, rows do
				local line = div():style(styles.fieldRow)
				for column = 1, columns do
					local field = fields[(row - 1) * columns + column]
					if field ~= nil then
						line:children({
							div():style(styles.fieldCell):children({
								text(field.label):style(styles.fieldLabel),
								text(field.value):style(styles.fieldValue)
							})
						})
					end
				end
				grid:children({ line })
			end
			right:children({ grid })
			rightHeight = rightHeight + rows * styles.fieldH + theme:px(6)
		end
	end

	local height = math.max(styles.detailCover, rightHeight)
	local element = div()
		:style(sty():row():w(styles.content):h(height):gap(theme:px(14)):align("start"))
		:children({ coverBox(app, ctx, theme, coverPath, styles.detailCover, theme:radius("md")), right })
	return element, height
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
---@field key string
---@field before string
---@field after string
---@field beforeChanged boolean
---@field afterChanged boolean

--- A track's block on the confirm step: a hairline, a little room, and the number and title as
--- one subheading line; the caller adds `rowsHeight` of rows under it.
---@param app beat.App
---@param styles mb.Styles
---@param content number
---@param index number
---@param title string
---@param danger boolean
---@param rowsHeight number
---@return wonderland.Element
---@return number
local function trackBlock(app, styles, content, index, title, danger, rowsHeight)
	local blockHeight = styles.blockLeadH + styles.blockTitleH + rowsHeight
	local box = styles.blockBox[blockHeight]
	if box == nil then
		box = sty():column():w(content):h(blockHeight)
		styles.blockBox[blockHeight] = box
	end
	local block = div():style(box)
	block:children({
		div():style(styles.blockDivider),
		div():style(styles.blockTop),
		div():style(styles.blockRow):children({
			inked(app, styles, "blockNumber", tostring(index)),
			text(title):style(danger and styles.blockTitleDanger or styles.blockTitle)
		})
	})
	return block, blockHeight
end

--- One track's tag table: its number and title as the block's heading, then a row for each field
--- with a value on either side. Fields the file and the release both leave empty are left out.
---@param app beat.App
---@param preview mb.TrackPreview
---@param index number
---@param styles mb.Styles
---@param content number
---@return wonderland.Element
---@return number
local function diffBlock(app, preview, index, styles, content)
	local changesByField = {}
	for _, change in ipairs(preview.changes) do changesByField[change.field] = change end
	---@type mb.DiffRow[]
	local rows = {}
	for _, spec in ipairs(DIFF_FIELDS) do
		local change = changesByField[spec.key]
		local beforeText, afterText = "", ""
		local beforeChanged, afterChanged = false, false
		if change ~= nil then
			if change.before ~= "" then
				beforeText = "- " .. change.before
				beforeChanged = true
			end
			if change.after ~= "" then
				afterText = "+ " .. change.after
				afterChanged = true
			end
		else
			local afterValue = valueOfChange(preview.tagChanges, spec.key)
			if afterValue ~= nil and afterValue ~= "" then
				-- Unchanged: the same value on both sides in normal text, so the table reads as the
				-- file already having it rather than Before being empty.
				beforeText = afterValue
				afterText = afterValue
			end
		end
		if beforeText ~= "" or afterText ~= "" then
			-- An empty side reads as a faint dash so the columns stay legible.
			if beforeText == "" then beforeText = "–" end
			if afterText == "" then afterText = "–" end
			rows[#rows + 1] = {
				key = spec.label,
				before = beforeText,
				after = afterText,
				beforeChanged = beforeChanged,
				afterChanged = afterChanged
			}
		end
	end

	local block, blockHeight = trackBlock(app, styles, content, index, preview.localTitle, false, #rows * styles.diffH)
	for _, row in ipairs(rows) do
		local beforeStyle = row.beforeChanged and styles.diffBeforeChanged or styles.diffBefore
		local afterStyle = row.afterChanged and styles.diffAfterChanged or styles.diffAfter
		block:children({
			div():style(styles.diffRow):children({
				text(row.key):style(styles.diffKey),
				text(row.before):style(row.before == "–" and styles.diffEmpty or beforeStyle),
				text(row.after):style(row.after == "–" and styles.diffEmpty or afterStyle)
			})
		})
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
	local styles = stylesFor(theme, ctx:panelWidth(720), window)
	local threshold = status.threshold(app.services.settings:plugin("musicbrainz").minConfidence)
	local width = styles.width
	local content = styles.content
	local pad = styles.pad
	local gap = styles.gap
	local bodyGap = theme:px(6)
	local sectionGap = theme:px(14)
	local maxPanelHeight = math.min(theme:px(700), math.max(theme:px(240), window.height - theme:px(16)))

	local _, selectedCandidate = selectedOf(state)
	local bodyChildren = {}
	local bodyHeights = {}
	-- Items that belong with the one after them (a heading, the space above it): the visible part
	-- of the body never ends on one of these, so no heading is left alone at the fold.
	---@type table<number, boolean>
	local keepWithNext = {}

	---@param element wonderland.Element
	---@param height number
	---@param keep boolean?
	local function add(element, height, keep)
		bodyChildren[#bodyChildren + 1] = element
		bodyHeights[#bodyHeights + 1] = height
		if keep then keepWithNext[#bodyChildren] = true end
	end

	--- A section heading, set apart from what came before by more than the rows inside a section.
	---@param label string
	local function section(label)
		if #bodyChildren > 0 then
			add(div():style(styles.sectionSpacer), sectionGap, true)
		end
		add(text(label):style(styles.section), styles.sectionH, true)
	end

	if state.step == "choose" then
		if #state.candidates > 0 then
			section("Candidates")
			local rows = {}
			local rowGap = theme:px(4)
			local localArtist = state.artist:lower()
			for index, candidate in ipairs(state.candidates) do
				local selected = candidate.id == state.selectedId
				local pieces = {}
				if candidate.artist ~= "" and candidate.artist:lower() ~= localArtist then pieces[#pieces + 1] = candidate.artist end
				local year = yearText(candidate)
				if year ~= nil then pieces[#pieces + 1] = year end
				if present(candidate.country) then pieces[#pieces + 1] = candidate.country end
				local format = formatText(candidate)
				if format ~= nil then pieces[#pieces + 1] = format end
				local tracks = tracksText(candidate.trackCount)
				if tracks ~= nil then pieces[#pieces + 1] = tracks end
				local column = div()
					:style(styles.candidateColumn)
					:children({
						text(candidate.title ~= "" and candidate.title or "Untitled"):style(styles.candidateTitle),
						metaRow(app, theme, styles, pieces, styles.showPill and typeText(candidate) or nil, styles.metaRow, styles.candidateTextWidth)
					})
				local select = { type = "musicbrainz:select", custom = true, index = index }
				rows[#rows + 1] = div()
					:style(selected and styles.candidateRowSelected or styles.candidateRow)
					:hover(selected and styles.candidateRowSelected or styles.candidateRowHover)
					:onClick(select)
					:children({
						coverBox(app, ctx, theme, candidate.coverPath, styles.candidateCover, theme:radius("sm")),
						column,
						scoreColumn(app, styles, candidate, threshold)
					})
			end
			local blockHeight = #rows * styles.candidateH + math.max(0, #rows - 1) * rowGap
			add(div():style(sty():column():w(content):h(blockHeight):gap(rowGap)):children(rows), blockHeight)
		end

		if selectedCandidate ~= nil and not selectedCandidate.loading then
			section("Selected release")
			local summary, summaryHeight = releaseSummary(app, ctx, theme, styles, selectedCandidate, threshold, selectedCandidate.coverPath, true)
			add(summary, summaryHeight)

			section("Tracks")
			add(div():style(styles.trackRow):children({
				rightCell(app, styles, styles.numberBox, "headNumber", "#"),
				text("Release"):style(styles.headTitle),
				rightCell(app, styles, styles.lengthBox, "headLength", "Length"),
				div():style(styles.halfDivider),
				text("Your file"):style(styles.headLocal),
				rightCell(app, styles, styles.lengthBox, "headLength", "Length")
			}), styles.trackH, true)
			local multiDisc = #selectedCandidate.mediums > 1
			for _, track in ipairs(selectedCandidate.tracks) do
				local number = track.number ~= nil and tostring(track.number) or ""
				if multiDisc then number = tostring(track.disc) .. "." .. number end
				add(div():style(styles.trackRow):children({
					rightCell(app, styles, styles.numberBox, "number", number),
					text(track.title):style(styles.trackTitle),
					rightCell(app, styles, styles.lengthBox, "length", fmtMs(track.length)),
					div():style(styles.halfDivider),
					track.mapped and text(track.localTitle or ""):style(styles.localTitle) or text("Not in library"):style(styles.localMissing),
					rightCell(app, styles, styles.lengthBox, "localLength", track.mapped and fmtSeconds(track.localDuration) or "")
				}), styles.trackH)
			end
			local unmatched = 0
			for _, preview in ipairs(selectedCandidate.previews) do
				if not preview.matched then unmatched = unmatched + 1 end
			end
			if unmatched > 0 then
				section(unmatched == 1 and "1 file not matched" or (tostring(unmatched) .. " files not matched"))
				for _, preview in ipairs(selectedCandidate.previews) do
					if not preview.matched then
						add(div():style(styles.trackRow):children({
							div():style(styles.numberBox),
							text(preview.localTitle):style(styles.unmatchedTitle),
							rightCell(app, styles, styles.lengthBox, "localLength", fmtSeconds(preview.localDuration))
						}), styles.trackH)
					end
				end
			end
		end
	elseif selectedCandidate ~= nil then
		-- Confirmation page: exactly what each track and field will change to, with Back and Apply.
		local summary, summaryHeight = releaseSummary(
			app, ctx, theme, styles, selectedCandidate, threshold,
			selectedCandidate.coverFullPath or selectedCandidate.coverPath, false
		)
		add(summary, summaryHeight)

		local coverNote = nil
		local fetching = false
		if not state.coverSupported then
			coverNote = "Cover writing unavailable"
		elseif state.setCover then
			if selectedCandidate.coverFullPath ~= nil then
				coverNote = "Embedded in each file"
			elseif selectedCandidate.coverFullFailed then
				coverNote = "Cover download failed"
			else
				coverNote = "Fetching cover"
				fetching = true
			end
		else
			coverNote = "Keeps the current picture"
		end
		local checkbox
		if state.coverSupported then
			checkbox = ui.checkbox(ctx, { checked = state.setCover, onClick = TOGGLE_COVER, size = theme:px(20), target = theme:px(28) })
		else
			checkbox = div():style(styles.disabledCheckBox):children({
				div():style(styles.disabledCheck)
			})
		end
		local note = div():style(styles.coverNoteRow)
		if fetching then note:children({ spinner.view(app, theme:px(12), theme:color("accent")) }) end
		note:children({ text(coverNote):style(styles.checkboxNote) })
		add(div()
			:style(styles.coverRow)
			:children({
				checkbox,
				text("Also set cover"):style(state.coverSupported and styles.coverLabel or styles.coverLabelDisabled),
				note
			}), styles.checkboxH)

		section("Tag changes")
		add(div():style(styles.diffRow):children({
			text("Field"):style(styles.diffHeaderKey),
			text("Now"):style(styles.diffHeaderValue),
			text("After"):style(styles.diffHeaderValue)
		}), styles.diffH, true)
		for index, preview in ipairs(selectedCandidate.previews) do
			if not preview.matched then
				local block, blockHeight = trackBlock(app, styles, content, index, preview.localTitle, true, styles.diffH)
				block:children({ text("Not matched, nothing is written"):style(styles.blockNote) })
				add(block, blockHeight)
			else
				local block, blockHeight = diffBlock(app, preview, index, styles, content)
				add(block, blockHeight)
			end
		end
	end

	-- What the dialog is doing, under the header: the search's phase beside a spinner, a failure,
	-- or on the confirm step how much will change.
	local statusLine = nil
	if state.error ~= nil then
		statusLine = text(state.error):style(styles.error)
	elseif state.progress ~= nil then
		local label, busy = status.label(state.progress)
		statusLine = spinnerRow(app, theme, styles, label, busy)
	elseif selectedCandidate ~= nil and selectedCandidate.loading then
		statusLine = spinnerRow(app, theme, styles, "Loading tracks", false)
	elseif state.step == "confirm" and selectedCandidate ~= nil then
		local changed, total = 0, 0
		for _, preview in ipairs(selectedCandidate.previews) do
			total = total + 1
			if preview.matched and #preview.changes > 0 then changed = changed + 1 end
		end
		statusLine = text(string.format("%d of %d tracks will change", changed, total)):style(styles.statusText)
	elseif selectedCandidate == nil and #state.candidates > 0 then
		statusLine = text("Choose a release to review its tag changes"):style(styles.statusText)
	end

	local headerHeight = styles.titleH + styles.artistH + (statusLine ~= nil and (theme:px(6) + styles.statusH) or 0)
	local fixedWithoutBody = pad * 2 + headerHeight + styles.actionsH + gap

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
			local fits = 0
			for index, height in ipairs(bodyHeights) do
				local step = (index > 1 and bodyGap or 0) + height
				if prefix + step <= bodyMax then
					prefix = prefix + step
					fits = index
				else
					break
				end
			end
			while fits > 1 and keepWithNext[fits] do
				prefix = prefix - bodyHeights[fits] - bodyGap
				fits = fits - 1
			end
			if prefix <= 0 then prefix = math.min(contentHeight, bodyMax) end
			bodyHeight = prefix
		end
	end
	local panelHeight = fixedWithoutBody + (bodyHeight > 0 and (gap + bodyHeight) or 0)
	if panelHeight > maxPanelHeight then panelHeight = maxPanelHeight end

	local header = div():style(sty():column():w(content):h(headerHeight))
	header:children({
		div()
			:style(styles.headerTitleRow)
			:children({
				text(state.title ~= "" and state.title or "Untitled"):style(styles.title),
				ui.iconButton(ctx, { name = "close", size = theme:px(28), onClick = DISMISS })
			}),
		text(state.artist):style(styles.artist)
	})
	if statusLine ~= nil then
		header:children({ div():style(styles.headerSpacer), statusLine })
	end

	local children = { header }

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
		if offset < scrollMax then
			-- More below: a hairline in the gap under the body, placed by hand so it takes no room,
			-- says the body scrolls.
			local kept = styles.bodyWrap[bodyHeight]
			if kept == nil then
				kept = {
					wrap = sty():column():w(content):h(bodyHeight),
					edge = sty():w(content):h(theme:px(1)):bg(theme:color("border")):offset(0, bodyHeight + math.floor(gap / 2))
				}
				styles.bodyWrap[bodyHeight] = kept
			end
			children[#children + 1] = div():style(kept.wrap):children({ body, div():style(kept.edge) })
		else
			children[#children + 1] = body
		end
	end

	local canNext = state.step == "choose" and selectedCandidate ~= nil and not selectedCandidate.loading
	local coverReady = true
	if state.coverSupported and state.setCover and selectedCandidate ~= nil then
		coverReady = selectedCandidate.coverFullPath ~= nil
	end
	local tagChanges = selectedCandidate ~= nil and not selectedCandidate.loading and hasTagChanges(selectedCandidate)
	local coverChange = state.coverSupported and state.setCover and selectedCandidate ~= nil and coverReady
	local canApply = state.step == "confirm" and selectedCandidate ~= nil and not selectedCandidate.loading and coverReady and (tagChanges or coverChange)

	---@param label string
	---@param buttonWidth number
	---@return wonderland.Element
	local function disabledButton(label, buttonWidth)
		local style = styles.disabledButton[buttonWidth]
		if style == nil then
			style = sty():h(theme:px(32)):w(buttonWidth):row():align("center"):justify("center"):radius(theme:radius("sm"))
				:bg(theme:color("hover")):border(theme:px(1), theme:color("border"))
			styles.disabledButton[buttonWidth] = style
		end
		return div():style(style):children({ text(label):style(styles.disabledButtonLabel) })
	end

	local actions
	if state.step == "choose" then
		local nextControl
		if canNext then
			nextControl = ui.button(ctx, { label = "Review changes", onClick = NEXT, variant = "primary", height = theme:px(32), width = theme:px(124) })
		else
			nextControl = disabledButton("Review changes", theme:px(124))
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
			applyControl = disabledButton("Apply", theme:px(82))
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
