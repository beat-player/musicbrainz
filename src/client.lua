-- MusicBrainz lookups and matching without the app around them: the Lucene queries, the URLs, the
-- parsing of the web service's JSON, the ranking of releases and recordings and the tag changes a
-- match proposes. The service only schedules these calls; the overlay only draws what they return,
-- so every ranking rule can be tested from recorded fixtures without a window or a network.
local json = require("json")
local version = require("beat-musicbrainz.version")

local mb = {}

mb.API = "https://musicbrainz.org/ws/2/"
mb.USER_AGENT = "beat-musicbrainz/" .. version .. " ( https://github.com/bycruz/beat-musicbrainz )"
-- MusicBrainz asks for at most one request per second from a client, including retries.
mb.REQUEST_INTERVAL = 1
-- Backoff for MusicBrainz 503/429 answers: 2, 4, 8, 16, 32 s... with the total wait capped at
-- two minutes. Retry-After, when the response carries it, is honoured as a minimum delay.
mb.RETRY_BASE_SECONDS = 2
mb.RETRY_TOTAL_SECONDS = 120
mb.MAX_CANDIDATES = 5
mb.RELEASE_INCLUDES = "recordings+artist-credits+release-groups+media+labels+tags"
-- A track whose best title similarity is below this is left unmapped rather than forced onto a
-- different song that happens to share a track number.
mb.MAPPING_MIN_SIMILARITY = 0.45
-- A match is high confidence when every local track mapped and each matched title is at least this
-- similar. The service uses it to decide whether the overlay preselects the result.
mb.HIGH_CONFIDENCE_TITLE = 0.8

---@class mb.Tag
---@field name string
---@field count number

---@class mb.MediaTrack
---@field id string?
---@field title string
---@field artist string
---@field number number?
---@field disc number
---@field length number?
---@field recordingId string?

---@class mb.LabelInfo
---@field label string?
---@field catalogNumber string?

---@class mb.Medium
---@field position number
---@field format string?
---@field title string?
---@field trackCount number

---@class mb.CandidateTrack
---@field disc number
---@field number number?
---@field title string
---@field artist string
---@field length number?
---@field localTitle string?
---@field localDuration number?
---@field localNumber number?
---@field mapped boolean

---@class mb.Release
---@field id string
---@field title string
---@field artist string
---@field date string?
---@field year number?
---@field country string?
---@field status string?
---@field packaging string?
---@field disambiguation string?
---@field releaseGroupId string?
---@field releaseGroupTitle string?
---@field releaseGroupType string?
---@field secondaryTypes string[]
---@field genre string?
---@field barcode string?
---@field labelInfos mb.LabelInfo[]
---@field mediums mb.Medium[]
---@field trackCount number
---@field searchScore number?
---@field tracks mb.MediaTrack[]

---@class mb.ReleaseStub
---@field id string
---@field title string
---@field artist string
---@field date string?
---@field year number?
---@field country string?
---@field status string?
---@field disambiguation string?
---@field releaseGroupType string?
---@field trackCount number
---@field score number?

---@class mb.RecordingRelease
---@field id string
---@field title string
---@field artist string
---@field date string?
---@field year number?
---@field country string?
---@field status string?
---@field releaseGroupType string?
---@field trackCount number?
---@field trackTitle string?
---@field trackNumber number?
---@field disc number?

---@class mb.Recording
---@field id string
---@field title string
---@field artist string
---@field score number?
---@field length number?
---@field firstReleaseDate string?
---@field year number?
---@field disambiguation string?
---@field genre string?
---@field releases mb.RecordingRelease[]

---@class mb.LocalTrack
---@field id number
---@field title string
---@field artist string
---@field album string
---@field albumArtist string
---@field number number?
---@field disc number?
---@field year number?
---@field genre string?
---@field duration number?

---@class mb.LocalAlbum
---@field title string
---@field artist string
---@field year number?
---@field tracks mb.LocalTrack[]

---@class mb.MappingRow
---@field localTrack mb.LocalTrack
---@field releaseTrack mb.MediaTrack?
---@field similarity number
---@field numberMatch boolean

---@class mb.ReleaseMatch
---@field release mb.Release
---@field mapping mb.MappingRow[]
---@field mappedCount number
---@field trackCountScore number
---@field titleScore number
---@field minSimilarity number
---@field artistScore number
---@field dateScore number
---@field score number
---@field highConfidence boolean

---@class mb.ProposedTags
---@field title string?
---@field artist string?
---@field album string?
---@field albumArtist string?
---@field track number?
---@field trackCount number?
---@field disc number?
---@field date string?
---@field genre string?

---@class mb.TagChange
---@field field string
---@field label string
---@field before string
---@field after string

---@class mb.TrackPreview
---@field trackId number
---@field localTitle string
---@field matched boolean
---@field releaseTitle string?
---@field similarity number
---@field disc number?
---@field trackNumber number?
---@field localDuration number?
---@field releaseDuration number?
---@field changes mb.TagChange[]
---@field tagChanges treble.TagChanges

---@class mb.Candidate
---@field id string
---@field title string
---@field artist string
---@field date string?
---@field year number?
---@field country string?
---@field status string?
---@field disambiguation string?
---@field releaseGroupType string?
---@field trackCount number?
---@field genre string?
---@field barcode string?
---@field label string?
---@field catalogNumber string?
---@field secondaryTypes string[]
---@field mediums mb.Medium[]
---@field score number
---@field titleSimilarity number
---@field matchedTracks number
---@field totalTracks number
---@field highConfidence boolean
---@field searchScore number?
---@field previews mb.TrackPreview[]
---@field tracks mb.CandidateTrack[]
---@field coverPath string?
---@field coverFullPath string?
---@field coverFailed boolean?
---@field coverFullFailed boolean?
---@field loading boolean? # True while the release's track list is still being fetched

---@class mb.CandidateGroup
---@field items mb.Candidate[]
---@field representative mb.Candidate

-- ── query building ───────────────────────────────────────────────────────────

---@param text string
---@return string
local function luceneEscape(text)
	local clean = text:gsub("[\r\n]+", " ")
	local escaped = clean:gsub("\\", "\\\\")
	return (escaped:gsub('"', '\\"'))
end

---@param text string
---@return string
local function urlEncode(text)
	return (text:gsub("[^A-Za-z0-9%-_%.~]", function(char)
		return string.format("%%%02X", string.byte(char))
	end))
end

--- The release query: release title and artist, and optionally the total track count to narrow a
--- search to releases that could match the whole album.
---@param album string
---@param artist string
---@param trackCount number?
---@param includeTrackCount boolean?
---@return string
function mb.albumQuery(album, artist, trackCount, includeTrackCount)
	local parts = {}
	if album ~= "" then parts[#parts + 1] = 'release:"' .. luceneEscape(album) .. '"' end
	if artist ~= "" then parts[#parts + 1] = 'artist:"' .. luceneEscape(artist) .. '"' end
	if includeTrackCount == true and trackCount ~= nil and trackCount > 0 then
		parts[#parts + 1] = "tracks:" .. tostring(math.floor(trackCount))
	end
	return table.concat(parts, " AND ")
end

--- The recording query for a single track: title and artist.
---@param title string
---@param artist string
---@return string
function mb.trackQuery(title, artist)
	local parts = {}
	if title ~= "" then parts[#parts + 1] = 'recording:"' .. luceneEscape(title) .. '"' end
	if artist ~= "" then parts[#parts + 1] = 'artist:"' .. luceneEscape(artist) .. '"' end
	return table.concat(parts, " AND ")
end

---@param query string
---@param limit number?
---@return string
function mb.releaseSearchUrl(query, limit)
	return mb.API .. "release/?query=" .. urlEncode(query) .. "&fmt=json&limit=" .. tostring(limit or mb.MAX_CANDIDATES)
end

---@param query string
---@param limit number?
---@return string
function mb.recordingSearchUrl(query, limit)
	return mb.API
		.. "recording/?query="
		.. urlEncode(query)
		.. "&fmt=json&limit="
		.. tostring(limit or mb.MAX_CANDIDATES)
end

---@param id string
---@return string
function mb.releaseUrl(id)
	return mb.API .. "release/" .. urlEncode(id) .. "?inc=" .. mb.RELEASE_INCLUDES .. "&fmt=json"
end

-- ── reading the answers ──────────────────────────────────────────────────────

---@param value unknown
---@param key string
---@return unknown
local function field(value, key)
	if type(value) ~= "table" then return nil end
	return value[key]
end

--- Whether the running beat has the cover-writing field on writeMetadata. Asked at run time
--- through the public plugin table so this lights up once the host gains it.
---@return boolean
function mb.coverWriteSupported()
	local ok, api = pcall(require, "beat")
	if not ok then return false end
	local features = field(api, "features")
	if type(features) ~= "table" then return false end
	return features["coverWrite"] == true
end

---@param value unknown
---@param key string
---@return string?
local function stringField(value, key)
	local item = field(value, key)
	if type(item) == "string" then return item end
	return nil
end

---@param value unknown
---@param key string
---@return number?
local function numberField(value, key)
	local item = field(value, key)
	if type(item) == "number" then return item end
	if type(item) == "string" then return tonumber(item) end
	return nil
end

---@param value unknown
---@return string
local function artistCredit(value)
	if type(value) ~= "table" then return "" end
	local parts = {}
	for _, item in ipairs(value) do
		if type(item) == "table" then
			local name = item["name"]
			if type(name) ~= "string" then name = stringField(item["artist"], "name") end
			if type(name) == "string" and name ~= "" then
				local joinphrase = item["joinphrase"]
				if type(joinphrase) == "string" then
					parts[#parts + 1] = name .. joinphrase
				else
					parts[#parts + 1] = name
				end
			end
		end
	end
	return table.concat(parts)
end

--- The commonest tag, which MusicBrainz's crowd uses for a genre when the release group has any.
---@param value unknown
---@return string?
local function topTag(value)
	if type(value) ~= "table" then return nil end
	local bestName, bestCount = nil, -1
	for _, item in ipairs(value) do
		if type(item) == "table" then
			local name = item["name"]
			local count = item["count"]
			local weight = type(count) == "number" and count or 0
			if type(name) == "string" and name ~= "" and weight > bestCount then
				bestName, bestCount = name, weight
			end
		end
	end
	return bestName
end

---@param date string?
---@return number?
local function yearOf(date)
	if date == nil then return nil end
	return tonumber(date:match("^(%d%d%d%d)"))
end

---@param raw unknown
---@param disc number
---@param fallbackArtist string
---@return mb.MediaTrack?
local function parseMediaTrack(raw, disc, fallbackArtist)
	if type(raw) ~= "table" then return nil end
	local recording = raw["recording"]
	local title = stringField(raw, "title") or stringField(recording, "title")
	if title == nil or title == "" then return nil end
	local artist = artistCredit(raw["artist-credit"])
	if artist == "" then artist = artistCredit(field(recording, "artist-credit")) end
	if artist == "" then artist = fallbackArtist end
	local number = nil
	local numberText = stringField(raw, "number")
	if numberText ~= nil then
		local digits = numberText:match("^%s*(%d+)%s*$")
		if digits ~= nil then number = tonumber(digits) end
	end
	-- Vinyl and other side-numbered tracks carry "A1"/"B1"; the medium's numeric position is the
	-- track number tags and local libraries expect.
	if number == nil then number = numberField(raw, "position") end
	return {
		id = stringField(raw, "id"),
		title = title,
		artist = artist,
		number = number,
		disc = disc,
		length = numberField(raw, "length") or numberField(recording, "length"),
		recordingId = stringField(recording, "id")
	}
end

---@param raw unknown
---@return mb.Release?
local function parseRelease(raw)
	if type(raw) ~= "table" then return nil end
	local id = stringField(raw, "id")
	if id == nil then return nil end
	local title = stringField(raw, "title") or ""
	local artist = artistCredit(raw["artist-credit"])
	local date = stringField(raw, "date")
	local releaseGroup = raw["release-group"]
	local genre = nil
	---@type string[]
	local secondaryTypes = {}
	if type(releaseGroup) == "table" then
		genre = topTag(releaseGroup["tags"])
		local list = releaseGroup["secondary-types"]
		if type(list) == "table" then
			for _, item in ipairs(list) do
				if type(item) == "string" then secondaryTypes[#secondaryTypes + 1] = item end
			end
		end
	end

	---@type mb.MediaTrack[]
	local tracks = {}
	---@type mb.Medium[]
	local mediums = {}
	local media = raw["media"]
	if type(media) == "table" then
		for index, medium in ipairs(media) do
			if type(medium) == "table" then
				local disc = numberField(medium, "position") or index
				local rawTracks = medium["tracks"]
				local mediumCount = 0
				if type(rawTracks) == "table" then
					for _, rawTrack in ipairs(rawTracks) do
						local track = parseMediaTrack(rawTrack, disc, artist)
						if track ~= nil then
							tracks[#tracks + 1] = track
							mediumCount = mediumCount + 1
						end
					end
				end
				mediums[#mediums + 1] = {
					position = disc,
					format = stringField(medium, "format"),
					title = stringField(medium, "title"),
					trackCount = mediumCount > 0 and mediumCount or (numberField(medium, "track-count") or 0)
				}
			end
		end
	end

	---@type mb.LabelInfo[]
	local labelInfos = {}
	local rawLabels = raw["label-info"]
	if type(rawLabels) == "table" then
		for _, item in ipairs(rawLabels) do
			if type(item) == "table" then
				local label = item["label"]
				labelInfos[#labelInfos + 1] = {
					label = stringField(label, "name"),
					catalogNumber = stringField(item, "catalog-number")
				}
			end
		end
	end
	local barcodeValue = raw["barcode"]
	local barcode = nil
	if type(barcodeValue) == "string" then barcode = barcodeValue elseif type(barcodeValue) == "number" then barcode = tostring(barcodeValue) end

	local trackCount = #tracks
	if trackCount == 0 then trackCount = numberField(raw, "track-count") or 0 end
	return {
		id = id,
		title = title,
		artist = artist,
		date = date,
		year = yearOf(date),
		country = stringField(raw, "country"),
		status = stringField(raw, "status"),
		packaging = stringField(raw, "packaging"),
		disambiguation = stringField(raw, "disambiguation"),
		releaseGroupId = stringField(releaseGroup, "id"),
		releaseGroupTitle = stringField(releaseGroup, "title"),
		releaseGroupType = stringField(releaseGroup, "primary-type"),
		secondaryTypes = secondaryTypes,
		genre = genre,
		barcode = barcode,
		labelInfos = labelInfos,
		mediums = mediums,
		trackCount = trackCount,
		searchScore = numberField(raw, "score"),
		tracks = tracks
	}
end

---@param raw unknown
---@return mb.ReleaseStub?
local function parseReleaseStub(raw)
	if type(raw) ~= "table" then return nil end
	local id = stringField(raw, "id")
	if id == nil then return nil end
	local releaseGroup = raw["release-group"]
	local date = stringField(raw, "date")
	local trackCount = numberField(raw, "track-count")
	if trackCount == nil then
		trackCount = 0
		local media = raw["media"]
		if type(media) == "table" then
			for _, medium in ipairs(media) do
				local count = numberField(medium, "track-count")
				if count ~= nil then trackCount = trackCount + count end
			end
		end
	end
	return {
		id = id,
		title = stringField(raw, "title") or "",
		artist = artistCredit(raw["artist-credit"]),
		date = date,
		year = yearOf(date),
		country = stringField(raw, "country"),
		status = stringField(raw, "status"),
		disambiguation = stringField(raw, "disambiguation"),
		releaseGroupType = stringField(releaseGroup, "primary-type"),
		trackCount = trackCount,
		score = numberField(raw, "score")
	}
end

---@param raw unknown
---@return mb.RecordingRelease?
local function parseRecordingRelease(raw)
	if type(raw) ~= "table" then return nil end
	local id = stringField(raw, "id")
	if id == nil then return nil end
	local releaseGroup = raw["release-group"]
	local trackTitle = nil
	local trackNumber = nil
	local disc = nil
	local trackCount = numberField(raw, "track-count")
	local media = raw["media"]
	if type(media) == "table" then
		for index, medium in ipairs(media) do
			if trackTitle == nil and type(medium) == "table" then
				local list = medium["track"]
				if type(list) ~= "table" then list = medium["tracks"] end
				if type(list) == "table" then
					for _, track in ipairs(list) do
						if trackTitle == nil and type(track) == "table" then
							trackTitle = stringField(track, "title")
							local numberText = stringField(track, "number")
							if numberText ~= nil then
								local digits = numberText:match("^%s*(%d+)%s*$")
								if digits ~= nil then trackNumber = tonumber(digits) end
							end
							if trackNumber == nil then trackNumber = numberField(track, "position") end
							disc = numberField(medium, "position") or index
							local mediumCount = numberField(medium, "track-count")
							if trackCount == nil and mediumCount ~= nil then trackCount = mediumCount end
						end
					end
				end
			end
		end
	end
	local date = stringField(raw, "date")
	return {
		id = id,
		title = stringField(raw, "title") or "",
		artist = artistCredit(raw["artist-credit"]),
		date = date,
		year = yearOf(date),
		country = stringField(raw, "country"),
		status = stringField(raw, "status"),
		releaseGroupType = stringField(releaseGroup, "primary-type"),
		trackCount = trackCount,
		trackTitle = trackTitle,
		trackNumber = trackNumber,
		disc = disc
	}
end

---@param raw unknown
---@return mb.Recording?
local function parseRecording(raw)
	if type(raw) ~= "table" then return nil end
	local id = stringField(raw, "id")
	if id == nil then return nil end
	local firstDate = stringField(raw, "first-release-date")
	---@type mb.RecordingRelease[]
	local releases = {}
	local rawReleases = raw["releases"]
	if type(rawReleases) == "table" then
		for _, rawRelease in ipairs(rawReleases) do
			local release = parseRecordingRelease(rawRelease)
			if release ~= nil then releases[#releases + 1] = release end
		end
	end
	return {
		id = id,
		title = stringField(raw, "title") or "",
		artist = artistCredit(raw["artist-credit"]),
		score = numberField(raw, "score"),
		length = numberField(raw, "length"),
		firstReleaseDate = firstDate,
		year = yearOf(firstDate),
		disambiguation = stringField(raw, "disambiguation"),
		genre = topTag(raw["tags"]),
		releases = releases
	}
end

---@param text string
---@return unknown?
---@return string?
local function decode(text)
	if text == "" then return nil, "MusicBrainz returned an empty response." end
	local ok, decoded = pcall(function() return json.decode(text):unpack() end)
	if not ok then return nil, "MusicBrainz returned a response that is not JSON." end
	return decoded, nil
end

---@param text string
---@return mb.ReleaseStub[]?
---@return string?
function mb.parseReleaseSearch(text)
	local decoded, err = decode(text)
	if decoded == nil then return nil, err end
	local list = field(decoded, "releases")
	if type(list) ~= "table" then return nil, "MusicBrainz returned an unexpected release search." end
	---@type mb.ReleaseStub[]
	local out = {}
	for _, raw in ipairs(list) do
		local stub = parseReleaseStub(raw)
		if stub ~= nil then out[#out + 1] = stub end
	end
	return out, nil
end

---@param text string
---@return mb.Release?
---@return string?
function mb.parseReleaseDetail(text)
	local decoded, err = decode(text)
	if decoded == nil then return nil, err end
	local release = parseRelease(decoded)
	if release == nil then return nil, "MusicBrainz returned an unexpected release." end
	return release, nil
end

---@param text string
---@return mb.Recording[]?
---@return string?
function mb.parseRecordingSearch(text)
	local decoded, err = decode(text)
	if decoded == nil then return nil, err end
	local list = field(decoded, "recordings")
	if type(list) ~= "table" then return nil, "MusicBrainz returned an unexpected recording search." end
	---@type mb.Recording[]
	local out = {}
	for _, raw in ipairs(list) do
		local recording = parseRecording(raw)
		if recording ~= nil then out[#out + 1] = recording end
	end
	return out, nil
end

-- ── similarity ───────────────────────────────────────────────────────────────

---@param text string
---@return string
local function normalize(text)
	local lower = text:lower()
	-- Turn typographic dashes into ASCII hyphens before stripping featured credits after a dash;
	-- the rest of the UTF-8 punctuation (curly quotes and apostrophes, ellipses) becomes a space
	-- because Lua's `%p` is byte-wise and would leave their UTF-8 bytes behind.
	lower = lower:gsub("\226\128\147", " - ")
	lower = lower:gsub("\226\128\148", " - ")
	lower = lower:gsub("\226\136\146", " - ")
	-- Featured credits in parentheses or brackets ("(feat. Smino)", "[with Tyga]") are not part
	-- of the song title, and neither is a trailing credit after a dash or a bare "feat.".
	local creditWords = { "feat%.?", "ft%.?", "featuring", "with" }
	for _, word in ipairs(creditWords) do
		lower = lower:gsub("%s*[%(%[]%s*" .. word .. "%s+[^%)%]]*[%)%]]", " ")
	end
	for _, word in ipairs(creditWords) do
		lower = lower:gsub("%s*%-%s*" .. word .. "%s+.*$", "")
	end
	for _, word in ipairs({ "feat%.?", "ft%.?", "featuring" }) do
		lower = lower:gsub("%s+" .. word .. "%s+.*$", "")
	end
	lower = lower:gsub("&", " and ")
	lower = lower:gsub("\226\128[\144-\191]", " ")
	lower = lower:gsub("[%p%c]", " ")
	lower = lower:gsub("%s+", " ")
	return lower:match("^%s*(.-)%s*$") or ""
end

--- The primary artist before a featured credit, so "Ashnikko" and "Ashnikko feat. Kelis" compare
--- as the same act while the full credit still counts when both sides have it.
---@param text string
---@return string
local function primaryArtist(text)
	local lower = text:lower()
	local cut = lower:find("%s+feat%.?%s+")
	if cut == nil then cut = lower:find("%s+ft%.?%s+") end
	if cut == nil then cut = lower:find("%s+featuring%s+") end
	if cut ~= nil then return normalize(lower:sub(1, cut - 1)) end
	return normalize(lower)
end

---@param a string
---@param b string
---@return number
local function levenshtein(a, b)
	local la, lb = #a, #b
	if la == 0 then return lb end
	if lb == 0 then return la end
	local previous = {}
	for j = 0, lb do previous[j] = j end
	for i = 1, la do
		local current = { [0] = i }
		local ca = a:byte(i)
		for j = 1, lb do
			local cost = ca == b:byte(j) and 0 or 1
			local deletion = (previous[j] or 0) + 1
			local insertion = (current[j - 1] or 0) + 1
			local substitution = (previous[j - 1] or 0) + cost
			local best = deletion
			if insertion < best then best = insertion end
			if substitution < best then best = substitution end
			current[j] = best
		end
		previous = current
	end
	return previous[lb] or lb
end

---@param na string
---@param nb string
---@return number
local function tokenDice(na, nb)
	local a, b = {}, {}
	for word in na:gmatch("%S+") do a[#a + 1] = word end
	for word in nb:gmatch("%S+") do b[#b + 1] = word end
	local total = #a + #b
	if total == 0 then return 1 end
	local used = {}
	local shared = 0
	for _, word in ipairs(a) do
		for index, other in ipairs(b) do
			if not used[index] and word == other then
				used[index] = true
				shared = shared + 1
				break
			end
		end
	end
	return (2 * shared) / total
end

--- How alike two titles are, in 0..1. Edit distance catches typos and punctuation; token overlap
--- keeps a title with an added remaster or featured credit from scoring as an unrelated song.
---@param a string
---@param b string
---@return number
function mb.similarity(a, b)
	local na, nb = normalize(a), normalize(b)
	if na == nb then return 1 end
	if na == "" or nb == "" then return 0 end
	local longest = math.max(#na, #nb)
	local edit = 1 - levenshtein(na, nb) / longest
	local dice = tokenDice(na, nb)
	return math.max(0, math.min(1, math.max(edit, dice)))
end

---@param a string
---@param b string
---@return number
local function artistSimilarity(a, b)
	local na, nb = normalize(a), normalize(b)
	if na == nb then return 1 end
	if na == "" or nb == "" then return 0 end
	local full = mb.similarity(na, nb)
	local primary = mb.similarity(primaryArtist(a), primaryArtist(b))
	return math.max(full, primary)
end

---@param localYear number?
---@param releaseYear number?
---@return number
local function dateScore(localYear, releaseYear)
	if localYear == nil or releaseYear == nil then return 0.5 end
	local difference = math.abs(localYear - releaseYear)
	if difference == 0 then return 1 end
	if difference <= 1 then return 0.8 end
	return math.max(0, 1 - difference / 10)
end

-- ── mapping and ranking ──────────────────────────────────────────────────────

---@param localTracks mb.LocalTrack[]
---@param releaseTracks mb.MediaTrack[]
---@return mb.MappingRow[]
local function mapTracks(localTracks, releaseTracks)
	---@type table<number, boolean>
	local used = {}
	---@type mb.MappingRow[]
	local mapping = {}

	-- Disc and track number first: tags almost always carry the release's own ordering, even when
	-- a title has been translated, shortened or had its punctuation changed.
	for at, localTrack in ipairs(localTracks) do
		local bestIndex = nil
		if localTrack.number ~= nil then
			local wantDisc = localTrack.disc or 1
			for index, releaseTrack in ipairs(releaseTracks) do
				if not used[index] and releaseTrack.number == localTrack.number and releaseTrack.disc == wantDisc then
					bestIndex = index
					break
				end
			end
			if bestIndex == nil and localTrack.disc == nil then
				for index, releaseTrack in ipairs(releaseTracks) do
					if not used[index] and releaseTrack.number == localTrack.number then
						bestIndex = index
						break
					end
				end
			end
		end
		if bestIndex ~= nil then
			used[bestIndex] = true
			local releaseTrack = assert(releaseTracks[bestIndex])
			mapping[at] = {
				localTrack = localTrack,
				releaseTrack = releaseTrack,
				similarity = mb.similarity(localTrack.title, releaseTrack.title),
				numberMatch = true
			}
		end
	end

	-- Whatever did not match a position is paired with the closest unused title, when one is close
	-- enough to be the same song.
	for at, localTrack in ipairs(localTracks) do
		if mapping[at] == nil then
			local bestIndex, bestSimilarity = nil, 0
			for index, releaseTrack in ipairs(releaseTracks) do
				if not used[index] then
					local similarity = mb.similarity(localTrack.title, releaseTrack.title)
					if similarity > bestSimilarity then
						bestIndex, bestSimilarity = index, similarity
					end
				end
			end
			if bestIndex ~= nil and bestSimilarity >= mb.MAPPING_MIN_SIMILARITY then
				used[bestIndex] = true
				mapping[at] = {
					localTrack = localTrack,
					releaseTrack = assert(releaseTracks[bestIndex]),
					similarity = bestSimilarity,
					numberMatch = false
				}
			else
				mapping[at] = {
					localTrack = localTrack,
					releaseTrack = nil,
					similarity = 0,
					numberMatch = false
				}
			end
		end
	end
	return mapping
end

--- Pair a release's tracks with a local album's and score the release on track count, every
--- track's title, artist and date.
---@param release mb.Release
---@param localAlbum mb.LocalAlbum
---@param searchScore number?
---@return mb.ReleaseMatch
function mb.matchRelease(release, localAlbum, searchScore)
	local localTracks = localAlbum.tracks
	local releaseTracks = release.tracks
	local mapping = mapTracks(localTracks, releaseTracks)

	local mappedCount = 0
	local titleSum = 0
	local minSimilarity = 1
	for _, row in ipairs(mapping) do
		if row.releaseTrack ~= nil then
			mappedCount = mappedCount + 1
			titleSum = titleSum + row.similarity
			if row.similarity < minSimilarity then minSimilarity = row.similarity end
		else
			minSimilarity = 0
		end
	end
	local localCount = #localTracks
	local releaseCount = #releaseTracks > 0 and #releaseTracks or release.trackCount
	local titleScore = localCount > 0 and titleSum / localCount or 0
	local countDifference = math.abs(localCount - releaseCount)
	local trackCountScore = 1
	if countDifference > 0 then
		local denominator = math.max(localCount, releaseCount, 1)
		trackCountScore = math.max(0, 1 - countDifference / denominator)
	end
	local localArtist = localAlbum.artist
	if localArtist == "" and localCount > 0 then localArtist = localTracks[1].albumArtist end
	local artistScore = artistSimilarity(localArtist, release.artist)
	local dateSimilarity = dateScore(localAlbum.year, release.year)
	local score = 100 * (0.30 * trackCountScore + 0.40 * titleScore + 0.20 * artistScore + 0.10 * dateSimilarity)
	local highConfidence = localCount > 0
		and mappedCount == localCount
		and releaseCount == localCount
		and minSimilarity >= mb.HIGH_CONFIDENCE_TITLE

	return {
		release = release,
		mapping = mapping,
		mappedCount = mappedCount,
		trackCountScore = trackCountScore,
		titleScore = titleScore,
		minSimilarity = minSimilarity,
		artistScore = artistScore,
		dateScore = dateSimilarity,
		score = score,
		highConfidence = highConfidence
	}
end

---@param localTrack mb.LocalTrack
---@param key string
---@return string
local function localValue(localTrack, key)
	if key == "title" then return localTrack.title or "" end
	if key == "artist" then return localTrack.artist or "" end
	if key == "album" then return localTrack.album or "" end
	if key == "albumArtist" then return localTrack.albumArtist or "" end
	if key == "track" then return localTrack.number ~= nil and tostring(localTrack.number) or "" end
	if key == "disc" then return localTrack.disc ~= nil and tostring(localTrack.disc) or "" end
	if key == "date" then return localTrack.year ~= nil and tostring(localTrack.year) or "" end
	if key == "genre" then return localTrack.genre or "" end
	return ""
end

---@type { key: string, label: string }[]
local TAG_FIELDS = {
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

---@param proposed mb.ProposedTags
---@param key string
---@return string?
local function proposedValue(proposed, key)
	if key == "title" then return proposed.title end
	if key == "artist" then return proposed.artist end
	if key == "album" then return proposed.album end
	if key == "albumArtist" then return proposed.albumArtist end
	if key == "track" then return proposed.track ~= nil and tostring(proposed.track) or nil end
	if key == "disc" then return proposed.disc ~= nil and tostring(proposed.disc) or nil end
	if key == "trackCount" then return proposed.trackCount ~= nil and tostring(proposed.trackCount) or nil end
	if key == "date" then return proposed.date end
	if key == "genre" then return proposed.genre end
	return nil
end

--- The tag changes a proposed tag set makes, and the full set to write. Fields the release has no
--- value for (no genre tag, no date) are left out rather than clearing what the file already has.
---@param localTrack mb.LocalTrack
---@param proposed mb.ProposedTags
---@return mb.TagChange[]
---@return treble.TagChanges
local function diffProposed(localTrack, proposed)
	---@type mb.TagChange[]
	local changes = {}
	for _, spec in ipairs(TAG_FIELDS) do
		local after = proposedValue(proposed, spec.key)
		if after ~= nil and after ~= "" then
			local before = localValue(localTrack, spec.key)
			if before ~= after then
				changes[#changes + 1] = { field = spec.key, label = spec.label, before = before, after = after }
			end
		end
	end
	---@type treble.TagChanges
	local tagChanges = {}
	if proposed.title ~= nil then tagChanges.title = proposed.title end
	if proposed.artist ~= nil then tagChanges.artist = proposed.artist end
	if proposed.album ~= nil then tagChanges.album = proposed.album end
	if proposed.albumArtist ~= nil then tagChanges.albumArtist = proposed.albumArtist end
	if proposed.track ~= nil then tagChanges.track = proposed.track end
	if proposed.trackCount ~= nil then tagChanges.trackCount = proposed.trackCount end
	if proposed.disc ~= nil then tagChanges.disc = proposed.disc end
	if proposed.date ~= nil then tagChanges.date = proposed.date end
	if proposed.genre ~= nil then tagChanges.genre = proposed.genre end
	return changes, tagChanges
end

---@param localTrack mb.LocalTrack
---@param proposed mb.ProposedTags
---@param releaseTitle string?
---@param similarity number
---@param disc number?
---@param trackNumber number?
---@return mb.TrackPreview
local function buildPreview(localTrack, proposed, releaseTitle, similarity, disc, trackNumber)
	local changes, tagChanges = diffProposed(localTrack, proposed)
	return {
		trackId = localTrack.id,
		localTitle = localTrack.title,
		matched = true,
		releaseTitle = releaseTitle,
		similarity = similarity,
		disc = disc,
		trackNumber = trackNumber,
		localDuration = localTrack.duration,
		releaseDuration = nil,
		changes = changes,
		tagChanges = tagChanges
	}
end

---@param localTrack mb.LocalTrack
---@return mb.TrackPreview
local function unmatchedPreview(localTrack)
	return {
		trackId = localTrack.id,
		localTitle = localTrack.title,
		matched = false,
		releaseTitle = nil,
		similarity = 0,
		disc = nil,
		trackNumber = nil,
		localDuration = localTrack.duration,
		releaseDuration = nil,
		changes = {},
		tagChanges = {}
	}
end

---@param release mb.Release
---@param match mb.ReleaseMatch
---@return mb.TrackPreview[]
local function releasePreviews(release, match)
	---@type mb.TrackPreview[]
	local previews = {}
	for at, row in ipairs(match.mapping) do
		local releaseTrack = row.releaseTrack
		if releaseTrack == nil then
			previews[at] = unmatchedPreview(row.localTrack)
		else
			---@type mb.ProposedTags
			local proposed = {
				title = releaseTrack.title,
				artist = releaseTrack.artist,
				album = release.title,
				albumArtist = release.artist,
				track = releaseTrack.number,
				trackCount = release.trackCount,
				disc = releaseTrack.disc,
				date = release.date,
				genre = release.genre
			}
			previews[at] = buildPreview(
				row.localTrack,
				proposed,
				releaseTrack.title,
				row.similarity,
				releaseTrack.disc,
				releaseTrack.number
			)
		end
	end
	return previews
end

--- The rough score a release search result earns before its track list is fetched: album title,
--- artist, total track count and year. It orders the placeholders while details load; the final
--- ranking replaces it with the full per-track score.
---@param stub mb.ReleaseStub
---@param localAlbum mb.LocalAlbum
---@return number
function mb.stubScore(stub, localAlbum)
	local localCount = #localAlbum.tracks
	local releaseCount = stub.trackCount
	local countDifference = math.abs(localCount - releaseCount)
	local countScore = 1
	if countDifference > 0 then
		countScore = math.max(0, 1 - countDifference / math.max(localCount, releaseCount, 1))
	end
	local titleMatch = mb.similarity(localAlbum.title, stub.title)
	local artistMatch = artistSimilarity(localAlbum.artist, stub.artist)
	local dateMatch = dateScore(localAlbum.year, stub.year)
	return 100 * (0.30 * countScore + 0.40 * titleMatch + 0.20 * artistMatch + 0.10 * dateMatch)
end

---@param a mb.ReleaseStub
---@param b mb.ReleaseStub
---@return boolean
local function stubAhead(a, b)
	local aScore = a.score or 0
	local bScore = b.score or 0
	return aScore > bScore
end

---@param a mb.ReleaseStub
---@param b mb.ReleaseStub
---@param localAlbum mb.LocalAlbum
---@return boolean
local function stubAheadFor(a, b, localAlbum)
	local aScore = mb.stubScore(a, localAlbum)
	local bScore = mb.stubScore(b, localAlbum)
	if math.abs(aScore - bScore) > 0.0001 then return aScore > bScore end
	return stubAhead(a, b)
end

---@param stubs mb.ReleaseStub[]
---@param localAlbum mb.LocalAlbum
---@return mb.ReleaseStub[]
function mb.rankStubs(stubs, localAlbum)
	local out = {}
	for _, stub in ipairs(stubs) do out[#out + 1] = stub end
	table.sort(out, function(a, b) return stubAheadFor(a, b, localAlbum) end)
	return out
end

--- A release search result before its track list arrives: the overlay can list it and show that
--- its details are loading, and clicking it selects it like any other candidate.
---@param stub mb.ReleaseStub
---@param localAlbum mb.LocalAlbum
---@return mb.Candidate
function mb.stubCandidate(stub, localAlbum)
	return {
		id = stub.id,
		title = stub.title,
		artist = stub.artist,
		date = stub.date,
		year = stub.year,
		country = stub.country,
		status = stub.status,
		disambiguation = stub.disambiguation,
		releaseGroupType = stub.releaseGroupType,
		trackCount = stub.trackCount,
		genre = nil,
		barcode = nil,
		label = nil,
		catalogNumber = nil,
		secondaryTypes = {},
		mediums = {},
		score = mb.stubScore(stub, localAlbum),
		titleSimilarity = 0,
		matchedTracks = 0,
		totalTracks = #localAlbum.tracks,
		highConfidence = false,
		searchScore = stub.score,
		previews = {},
		tracks = {},
		loading = true
	}
end

--- A release as the overlay lists it: its score, whether it is confident enough to preselect, and
--- the per-track previews that Apply writes.
---@param release mb.Release
---@param localAlbum mb.LocalAlbum
---@param searchScore number?
---@return mb.Candidate
function mb.releaseCandidate(release, localAlbum, searchScore)
	local match = mb.matchRelease(release, localAlbum, searchScore)
	local previews = releasePreviews(release, match)
	---@type mb.CandidateTrack[]
	local candidateTracks = {}
	local localByTrack = {}
	for _, row in ipairs(match.mapping) do
		if row.releaseTrack ~= nil then localByTrack[row.releaseTrack] = row.localTrack end
	end
	for _, releaseTrack in ipairs(release.tracks) do
		local localTrack = localByTrack[releaseTrack]
		candidateTracks[#candidateTracks + 1] = {
			disc = releaseTrack.disc,
			number = releaseTrack.number,
			title = releaseTrack.title,
			artist = releaseTrack.artist,
			length = releaseTrack.length,
			localTitle = localTrack ~= nil and localTrack.title or nil,
			localDuration = localTrack ~= nil and localTrack.duration or nil,
			localNumber = localTrack ~= nil and localTrack.number or nil,
			mapped = localTrack ~= nil
		}
	end
	local labelParts = {}
	local catalogParts = {}
	for _, info in ipairs(release.labelInfos) do
		if info.label ~= nil and info.label ~= "" then labelParts[#labelParts + 1] = info.label end
		if info.catalogNumber ~= nil and info.catalogNumber ~= "" then catalogParts[#catalogParts + 1] = info.catalogNumber end
	end
	return {
		id = release.id,
		title = release.title,
		artist = release.artist,
		date = release.date,
		year = release.year,
		country = release.country,
		status = release.status,
		disambiguation = release.disambiguation,
		releaseGroupType = release.releaseGroupType,
		secondaryTypes = release.secondaryTypes,
		trackCount = release.trackCount,
		genre = release.genre,
		barcode = release.barcode,
		label = #labelParts > 0 and table.concat(labelParts, ", ") or nil,
		catalogNumber = #catalogParts > 0 and table.concat(catalogParts, ", ") or nil,
		mediums = release.mediums,
		score = match.score,
		titleSimilarity = match.titleScore,
		matchedTracks = match.mappedCount,
		totalTracks = #localAlbum.tracks,
		highConfidence = match.highConfidence,
		searchScore = searchScore or release.searchScore,
		previews = previews,
		tracks = candidateTracks
	}
end

---@param a mb.Candidate
---@param b mb.Candidate
---@return boolean
local function candidateAhead(a, b)
	if math.abs(a.score - b.score) > 0.0001 then return a.score > b.score end
	local aSearch = a.searchScore or 0
	local bSearch = b.searchScore or 0
	if math.abs(aSearch - bSearch) > 0.0001 then return aSearch > bSearch end
	if a.title ~= b.title then return a.title < b.title end
	return a.id < b.id
end

---@param candidate mb.Candidate
---@return string?
local function tracklistKey(candidate)
	local tracks = candidate.tracks
	if tracks == nil or #tracks == 0 then return nil end
	local parts = {}
	for at, track in ipairs(tracks) do parts[at] = normalize(track.title) end
	return tostring(#parts) .. "\31" .. table.concat(parts, "\31")
end

---@param candidate mb.Candidate
---@return boolean
local function isOfficial(candidate)
	return candidate.status == "Official"
end

--- Equivalent editions: prefer an Official release, then the earliest release date, then the
--- country that appears most among the editions. Returns nil when the two are equally preferred
--- and the normal score/tie-breakers should decide.
---@param a mb.Candidate
---@param b mb.Candidate
---@param countryCount table<string, number>
---@return boolean?
local function editionAhead(a, b, countryCount)
	local aOfficial, bOfficial = isOfficial(a), isOfficial(b)
	if aOfficial ~= bOfficial then return aOfficial end
	local aMissing = a.date == nil or a.date == ""
	local bMissing = b.date == nil or b.date == ""
	if aMissing ~= bMissing then return not aMissing end
	if not aMissing and a.date ~= b.date then return assert(a.date) < assert(b.date) end
	local aCountry = a.country ~= nil and a.country ~= "" and a.country or nil
	local bCountry = b.country ~= nil and b.country ~= "" and b.country or nil
	local aCount = aCountry ~= nil and (countryCount[aCountry] or 0) or 0
	local bCount = bCountry ~= nil and (countryCount[bCountry] or 0) or 0
	if aCount ~= bCount then return aCount > bCount end
	return nil
end

---@param releases mb.Release[]
---@param localAlbum mb.LocalAlbum
---@return mb.Candidate[]
function mb.rankReleases(releases, localAlbum)
	---@type mb.Candidate[]
	local candidates = {}
	for _, release in ipairs(releases) do
		candidates[#candidates + 1] = mb.releaseCandidate(release, localAlbum, release.searchScore)
	end
	---@type table<string, mb.Candidate[]>
	local groups = {}
	---@type mb.CandidateGroup[]
	local orderedGroups = {}
	for _, candidate in ipairs(candidates) do
		local key = tracklistKey(candidate)
		if key == nil then
			orderedGroups[#orderedGroups + 1] = { items = { candidate }, representative = candidate }
		else
			local list = groups[key]
			if list == nil then
				list = {}
				groups[key] = list
			end
			list[#list + 1] = candidate
		end
	end
	for _, list in pairs(groups) do
		---@type table<string, number>
		local countryCount = {}
		for _, candidate in ipairs(list) do
			local country = candidate.country
			if country ~= nil and country ~= "" then countryCount[country] = (countryCount[country] or 0) + 1 end
		end
		table.sort(list, function(a, b)
			local preferred = editionAhead(a, b, countryCount)
			if preferred ~= nil then return preferred end
			return candidateAhead(a, b)
		end)
		local representative = assert(list[1])
		for _, candidate in ipairs(list) do
			if candidateAhead(candidate, representative) then representative = candidate end
		end
		orderedGroups[#orderedGroups + 1] = { items = list, representative = representative }
	end
	table.sort(orderedGroups, function(a, b) return candidateAhead(a.representative, b.representative) end)
	---@type mb.Candidate[]
	local out = {}
	for _, group in ipairs(orderedGroups) do
		for _, candidate in ipairs(group.items) do out[#out + 1] = candidate end
	end
	return out
end

--- The release a recording's release list says fits this track best: same album title, artist, year
--- and track number, so a single's tags come from its album rather than a compilation that also
--- holds the recording.
---@param recording mb.Recording
---@param localTrack mb.LocalTrack
---@return mb.RecordingRelease?
local function bestRecordingRelease(recording, localTrack)
	local best, bestScore = nil, -1
	for _, release in ipairs(recording.releases) do
		local albumSimilarity = localTrack.album ~= "" and mb.similarity(localTrack.album, release.title) or 0
		local localArtist = localTrack.albumArtist ~= "" and localTrack.albumArtist or localTrack.artist
		local artistMatch = artistSimilarity(localArtist, release.artist)
		local yearMatch = dateScore(localTrack.year, release.year)
		local numberMatch = 0
		if localTrack.number ~= nil and release.trackNumber ~= nil and localTrack.number == release.trackNumber then numberMatch = 1 end
		local score = 0.40 * albumSimilarity + 0.25 * artistMatch + 0.20 * yearMatch + 0.15 * numberMatch
		if score > bestScore then
			best, bestScore = release, score
		end
	end
	return best
end

---@param recording mb.Recording
---@param localTrack mb.LocalTrack
---@return mb.Candidate
function mb.recordingCandidate(recording, localTrack)
	local titleSimilarity = mb.similarity(localTrack.title, recording.title)
	local localArtist = localTrack.artist ~= "" and localTrack.artist or localTrack.albumArtist
	local artistMatch = artistSimilarity(localArtist, recording.artist)
	local score = 100 * (0.70 * titleSimilarity + 0.30 * artistMatch)
	local release = bestRecordingRelease(recording, localTrack)
	---@type mb.ProposedTags
	local proposed = {
		title = recording.title,
		artist = recording.artist ~= "" and recording.artist or nil,
		genre = recording.genre
	}
	local date = recording.firstReleaseDate
	local year = recording.year
	if release ~= nil then
		proposed.album = release.title ~= "" and release.title or nil
		proposed.albumArtist = release.artist ~= "" and release.artist or nil
		proposed.track = release.trackNumber
		proposed.trackCount = release.trackCount
		proposed.disc = release.disc
		if release.date ~= nil then
			proposed.date = release.date
			date = release.date
			year = release.year
		elseif proposed.date == nil then
			proposed.date = recording.firstReleaseDate
		end
	end
	if proposed.date == nil then proposed.date = recording.firstReleaseDate end
	local preview = buildPreview(
		localTrack,
		proposed,
		recording.title,
		titleSimilarity,
		release ~= nil and release.disc or nil,
		release ~= nil and release.trackNumber or nil
	)
	local highConfidence = titleSimilarity >= mb.HIGH_CONFIDENCE_TITLE and artistMatch >= 0.7
	return {
		id = recording.id,
		title = recording.title,
		artist = recording.artist,
		date = date,
		year = year,
		country = release ~= nil and release.country or nil,
		status = release ~= nil and release.status or nil,
		disambiguation = recording.disambiguation,
		releaseGroupType = release ~= nil and release.releaseGroupType or nil,
		trackCount = release ~= nil and release.trackCount or nil,
		genre = recording.genre,
		barcode = nil,
		label = nil,
		catalogNumber = nil,
		secondaryTypes = {},
		mediums = {},
		score = score,
		titleSimilarity = titleSimilarity,
		matchedTracks = 1,
		totalTracks = 1,
		highConfidence = highConfidence,
		searchScore = recording.score,
		previews = { preview },
		tracks = {}
	}
end

---@param recordings mb.Recording[]
---@param localTrack mb.LocalTrack
---@return mb.Candidate[]
function mb.rankRecordings(recordings, localTrack)
	---@type mb.Candidate[]
	local out = {}
	for _, recording in ipairs(recordings) do out[#out + 1] = mb.recordingCandidate(recording, localTrack) end
	table.sort(out, candidateAhead)
	return out
end

return mb
