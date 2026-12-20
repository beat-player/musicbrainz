-- Turning a matched candidate into writeMetadata messages. Shared by the overlay's Apply button and
-- the automatic matchAlbum path so both write the same fields, keep an already matching
-- TRACKTOTAL in place and attach the front cover when the host can embed it.
local trebleAudio = require("treble.audio")

local writer = {}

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

---@param preview mb.TrackPreview
---@param library beat.Library?
---@return mb.TagChanges
function writer.changesFor(preview, library)
	local changes = preview.tagChanges
	local skipTrackCount = false
	if changes.trackCount ~= nil and library ~= nil then
		local track = library:track(preview.trackId)
		if track ~= nil then
			local ok, existing = pcall(trebleAudio.tags, track.path)
			if ok and existing ~= nil and existing.trackCount == changes.trackCount then skipTrackCount = true end
		end
	end
	-- Keep an existing matching TRACKTOTAL in place: a Vorbis writer that kept comments where they
	-- were would put a total before TRACKNUMBER, where a reader could clear it.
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
function writer.withCover(changes, coverPath)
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

--- Writes every matched track of a candidate through the callback that sends each message.
---@param emit fun(message: unknown)
---@param library beat.Library?
---@param candidate mb.Candidate
---@param coverPath string?
---@return number written
function writer.apply(emit, library, candidate, coverPath)
	local written = 0
	for _, preview in ipairs(candidate.previews) do
		if preview.matched then
			local changes = writer.changesFor(preview, library)
			if coverPath ~= nil then changes = writer.withCover(changes, coverPath) end
			local shouldWrite = #preview.changes > 0 or coverPath ~= nil
			if shouldWrite and next(changes) ~= nil then
				emit({ type = "writeMetadata", trackIds = { preview.trackId }, changes = changes })
				written = written + 1
			end
		end
	end
	return written
end

return writer
