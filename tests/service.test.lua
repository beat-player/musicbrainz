-- The musicbrainz:matchAlbum message other plugins send: auto=false opens the review dialog,
-- auto=true applies a confident match immediately (with a toast whose click opens the review
-- dialog) or falls back to the dialog, and errors become toasts. The HTTP service is replaced with
-- a fixture responder so no network is used.
local test = require("lde-test")
local fs = require("fs")
local path = require("path")
local paths = require("beat.paths")
local Library = require("beat.music.library")
local App = require("beat.app")
local beat = require("beat")
local mb = require("beat-musicbrainz.client")
local plugin = require("beat-musicbrainz")
local status = require("beat-musicbrainz.status")

local configDirectory = os.tmpname() .. "-beat-mb-service"
os.remove(configDirectory)
fs.mkdirAll(configDirectory)
local realDirectory = paths.directory
paths.directory = function() return configDirectory end

test.afterEach(function()
	if App.services ~= nil and App.services.playback ~= nil then App.services.playback.player:close() end
	fs.delete(paths.file("settings.json"))
end)

test.afterAll(function()
	paths.directory = realDirectory
	fs.rmdir(configDirectory)
end)

---@param name string
---@return string
local function fixture(name)
	return assert(fs.read("tests/fixtures/" .. name))
end

---@type beat.WriteMetadataMessage[]
local writes = {}
---@type beat.OpenMessage[]
local opens = {}
---@param value unknown
---@param key string
---@return unknown
local function fieldOf(value, key)
	if type(value) ~= "table" then return nil end
	return value[key]
end

---@type beat.HttpRequest[]
local pendingRequests = {}
---@type beat.HttpDownload[]
local pendingDownloads = {}
---@class TestHttpResponse: beat.HttpResponse
---@field headers table<string, string>?

---@class TestMode
---@field search string
---@field detail string
---@field fail boolean
---@field fail503 boolean?
---@field failCount number?
---@field retryAfter string?
---@field requests number?
---@field requestTicks number[]?
local mode = { search = "hotpink_search.json", detail = "hotpink_release.json", fail = false }
local clock = 0

---@type beat.HttpHandle
local fakeHandle = { cancel = function() end }

---@type beat.Service
local fakeHttpModule = {
	needs = {},
	on = {},
	new = function()
		return {
			request = function(_, request)
				table.insert(pendingRequests, request)
				mode.requests = (mode.requests or 0) + 1
				if mode.requestTicks ~= nil then mode.requestTicks[#mode.requestTicks + 1] = clock end
				return fakeHandle
			end,
			download = function(_, download)
				table.insert(pendingDownloads, download)
				return fakeHandle
			end
		}
	end
}

local testPlugin = beat.plugin({
	name = "mb_test",
	version = "1.0.0",
	setup = function(handle)
		handle.replace("service:http", fakeHttpModule)
		handle.intercept("writeMetadata", function(message, _, _)
			if message.type == "writeMetadata" then
				writes[#writes + 1] = message
			end
		end)
		handle.intercept("open", function(message, _, _)
			if message.type == "open" then opens[#opens + 1] = message end
		end)
	end
})

---@return beat.Library
local function hotPinkLibrary()
	local release = assert(mb.parseReleaseDetail(fixture("hotpink_release.json")))
	local library = Library.new("/tmp/beat-musicbrainz-hotpink")
	for at, track in ipairs(release.tracks) do
		library:add(
			{
				format = "Opus",
				sampleRate = 48000,
				channels = 2,
				duration = 180,
				hasPicture = false,
				tags = { title = track.title, artist = "Doja Cat", album = "Hot Pink", track = at }
			},
			{
				path = "/tmp/beat-musicbrainz-hotpink/" .. at .. ".opus",
				dir = "/tmp/beat-musicbrainz-hotpink",
				name = at .. ".opus",
				ext = "opus"
			},
			nil
		)
	end
	library:finish()
	return library
end

---@param search string
---@param detail string
local function reset(search, detail)
	writes = {}
	opens = {}
	pendingRequests = {}
	pendingDownloads = {}
	mode = { search = search, detail = detail, fail = false, requests = 0 }
end

---@return beat.App
local function setupApp()
	App:init({ scan = false, plugins = { testPlugin, plugin } })
	App.services.library.current = hotPinkLibrary()
	return App
end

---@return beat.Album
local function hotPinkAlbum()
	local current = assert(App.services.library.current)
	local album = current.albums[1]
	assert(album ~= nil)
	return album
end

local function flushHttp()
	local requests = pendingRequests
	pendingRequests = {}
	for _, request in ipairs(requests) do
		if mode.fail then
			request.onDone({ status = 0, error = "network down" })
		elseif mode.fail503 or (mode.failCount or 0) > 0 then
			if not mode.fail503 then mode.failCount = (mode.failCount or 0) - 1 end
			local headers = mode.retryAfter ~= nil and { ["Retry-After"] = mode.retryAfter } or nil
			---@type TestHttpResponse
			local response = { status = 503, body = '{"error":"The MusicBrainz server is currently busy."}', headers = headers }
			request.onDone(response)
		elseif request.url:find("/release/?query=", 1, true) ~= nil then
			request.onDone({ status = 200, body = fixture(mode.search) })
		elseif request.url:find("/release/", 1, true) ~= nil then
			request.onDone({ status = 200, body = fixture(mode.detail) })
		else
			request.onDone({ status = 404, body = "" })
		end
	end
	local downloads = pendingDownloads
	pendingDownloads = {}
	for _, download in ipairs(downloads) do
		fs.mkdirAll(path.dirname(download.path))
		fs.write(download.path, "fake-image")
		if download.onDone ~= nil then download.onDone(true) end
	end
end

---@param untilFn fun(): boolean
---@return boolean
local function drive(untilFn)
	local owner = assert(App.owners["musicbrainz:matchAlbum"])
	local service = owner.service
	local now = 100
	for _ = 1, 300 do
		clock = now
		flushHttp()
		if service.step ~= nil then service:step(now) end
		if untilFn() then return true end
		now = now + 1
	end
	return untilFn()
end

test.it("opens the review dialog immediately when auto is false", function()
	setupApp()
	reset("hotpink_search.json", "hotpink_release.json")
	local album = hotPinkAlbum()
	App:act({ type = "musicbrainz:matchAlbum", albumId = album.id, auto = false, source = "ytdl" })
	test.equal(#opens, 1)
	local open = assert(opens[1])
	test.equal(open.overlay, "musicbrainz:match")
	test.equal(open.kind, "album")
	test.equal(open.id, album.id)
	test.equal(#writes, 0)
	test.equal(#pendingRequests, 0)
end)

test.it("auto applies a confident thin-tag album and clicking the toast opens nothing", function()
	setupApp()
	reset("hotpink_search.json", "hotpink_release.json")
	local album = hotPinkAlbum()
	local release = assert(mb.parseReleaseDetail(fixture("hotpink_release.json")))
	App:act({ type = "musicbrainz:matchAlbum", albumId = album.id, auto = true, source = "ytdl" })
	local done = drive(function() return #writes >= 12 or #opens > 0 end)
	test.truthy(done, "the automatic match finished")
	test.equal(#opens, 0, "no dialog is opened for a confident match")
	test.equal(#writes, 12)
	for at, message in ipairs(writes) do
		test.equal(#message.trackIds, 1)
		local id = message.trackIds[1]
		local track = assert(album.tracks[id])
		local changes = message.changes
		test.equal(changes.title, track.title)
		local releaseTrack = assert(release.tracks[at])
		test.equal(changes.artist, releaseTrack.artist)
		test.equal(changes.album, "Hot Pink")
		test.equal(changes.albumArtist, "Doja Cat")
		test.equal(changes.track, at)
		test.equal(changes.trackCount, 12)
		test.equal(changes.date, "2020-02-28")
		test.truthy(changes.genre ~= nil)
		if mb.coverWriteSupported() then
			test.truthy(fieldOf(changes, "cover") ~= nil, "the cover path is attached when the host supports it")
		end
	end

	local tagged = nil
	for _, toast in ipairs(App.services.toasts.list) do
		if toast.text == "Tagged Hot Pink from MusicBrainz" then tagged = toast end
	end
	test.truthy(tagged ~= nil, "the tagged toast was shown")
	if tagged ~= nil then
		App:act({ type = "dismissToast", at = tagged.at })
		test.equal(#opens, 0, "clicking the success toast only dismisses it")
	end
end)

test.it("auto toasts a review action without opening the dialog when no confident match exists", function()
	setupApp()
	reset("hotpink_search.json", "release_deluxe.json")
	local album = hotPinkAlbum()
	App:act({ type = "musicbrainz:matchAlbum", albumId = album.id, auto = true })
	local done = drive(function() return #opens > 0 or #App.services.toasts.list > 0 end)
	test.truthy(done)
	test.equal(#writes, 0)
	test.equal(#opens, 0, "auto mode does not open the dialog uninvited")
	local toast = App.services.toasts.list[#App.services.toasts.list]
	test.truthy(toast ~= nil)
	if toast ~= nil then
		test.equal(toast.text, "Hot Pink: choose a MusicBrainz match")
		App:act({ type = "dismissToast", at = toast.at })
		test.equal(#opens, 1, "clicking the toast opens the dialog")
		local open = assert(opens[1])
		test.equal(open.overlay, "musicbrainz:match")
		test.equal(open.kind, "album")
		test.equal(open.id, album.id)
	end
end)

test.it("turns an automatic match network failure into a toast without writing anything", function()
	setupApp()
	reset("hotpink_search.json", "hotpink_release.json")
	mode.fail = true
	local album = hotPinkAlbum()
	App:act({ type = "musicbrainz:matchAlbum", albumId = album.id, auto = true })
	local done = drive(function()
		return #App.services.toasts.list > 0
	end)
	test.truthy(done)
	test.equal(#writes, 0)
	test.equal(#opens, 0)
	local toast = App.services.toasts.list[#App.services.toasts.list]
	test.truthy(toast ~= nil)
	if toast ~= nil then
		test.equal(toast.tone, "error")
		test.truthy(toast.text:find("Couldn't reach MusicBrainz", 1, true) ~= nil)
	end
end)


test.it("auto retries 503 twice and applies when MusicBrainz answers", function()
	setupApp()
	reset("hotpink_search.json", "hotpink_release.json")
	mode.failCount = 2
	local album = hotPinkAlbum()
	App:act({ type = "musicbrainz:matchAlbum", albumId = album.id, auto = true, source = "ytdl" })
	local done = drive(function() return #writes >= 12 or #opens > 0 or #App.services.toasts.list > 0 end)
	test.truthy(done, "the automatic match finished")
	test.equal(#opens, 0, "a busy server opens no dialog")
	test.equal(#writes, 12, "the match was applied after the retries")
	test.equal(mode.requests, 4, "the search retried twice before the detail request")
end)

test.it("auto retries 503 forever silently then toasts a Try again action and no dialog", function()
	setupApp()
	reset("hotpink_search.json", "hotpink_release.json")
	mode.fail503 = true
	local album = hotPinkAlbum()
	App:act({ type = "musicbrainz:matchAlbum", albumId = album.id, auto = true, source = "ytdl" })
	local done = drive(function() return #App.services.toasts.list > 0 end)
	test.truthy(done, "the automatic match gave up after the backoff")
	test.equal(#opens, 0, "the dialog never opens just because the server was busy")
	test.equal(#writes, 0)
	test.equal(mode.requests, 7, "one request plus six backoffs, capped at two minutes")
	local toast = App.services.toasts.list[#App.services.toasts.list]
	test.truthy(toast ~= nil)
	if toast ~= nil then
		test.equal(toast.tone, "error")
		test.truthy(toast.text:find("Try again", 1, true) ~= nil)
		mode.fail503 = false
		App:act({ type = "dismissToast", at = toast.at })
		local retried = drive(function() return #writes >= 12 or #opens > 0 or #App.services.toasts.list > 1 end)
		test.truthy(retried, "the Try again action sent the match message again")
		test.equal(#writes, 12, "the retried automatic match applied")
		test.equal(#opens, 0)
	end
end)

---@param value unknown
---@return value is mb.Progress
local function isProgress(value)
	return type(value) == "table" and type(value.phase) == "string"
end

---@param value unknown
---@return value is mb.Service
local function isMbService(value)
	return type(value) == "table" and type(value.emit) == "function" and type(value.step) == "function"
end

---@return mb.Service
local function mbService()
	local service = assert(App.owners["musicbrainz:search"]).service
	assert(isMbService(service))
	return service
end

test.it("tells the dialog what it fetches and says busy only while a 503 backoff waits", function()
	setupApp()
	reset("hotpink_search.json", "hotpink_release.json")
	mode.failCount = 1
	mode.retryAfter = "3"
	local album = hotPinkAlbum()
	local service = mbService()
	local emit = service.emit
	---@type mb.Progress[]
	local seen = {}
	local finished = false
	service.emit = function(message)
		local progress = fieldOf(message, "progress")
		if fieldOf(message, "type") == "musicbrainz:progress" and isProgress(progress) then
			seen[#seen + 1] = progress
		elseif fieldOf(message, "type") == "musicbrainz:candidates" and fieldOf(message, "final") == true then
			finished = true
		end
		emit(message)
	end
	App:act({ type = "musicbrainz:search", custom = true, token = 4242, kind = "album", id = album.id })
	local done = drive(function() return finished end)
	service.emit = emit
	test.truthy(done, "the search finished after the backoff")
	local labels = {}
	local busy = {}
	for at, progress in ipairs(seen) do
		local label, isBusy = status.label(progress)
		labels[at] = label
		busy[at] = isBusy
	end
	test.equal(labels[1], "Searching releases")
	test.falsy(busy[1])
	local backoff = {}
	for at, isBusy in ipairs(busy) do
		if isBusy then backoff[#backoff + 1] = labels[at] end
	end
	test.truthy(#backoff >= 1, "the backoff was reported")
	test.equal(backoff[1], "MusicBrainz is busy, retrying in 3 s", "Retry-After counts down from its seconds")
	local lastBusy = 0
	for at, isBusy in ipairs(busy) do
		if isBusy then lastBusy = at end
	end
	test.equal(labels[lastBusy + 1], "Searching releases", "the retry goes back to saying what is fetched")
	test.falsy(busy[#busy], "nothing busy once the server answered")
	local sawDetails = false
	for _, label in ipairs(labels) do
		if label:find("Loading tracks", 1, true) == 1 then sawDetails = true end
	end
	test.truthy(sawDetails, "release details read as loading tracks")
end)

test.it("says nothing busy when MusicBrainz answers at once", function()
	setupApp()
	reset("hotpink_search.json", "hotpink_release.json")
	local album = hotPinkAlbum()
	local service = mbService()
	local emit = service.emit
	local busyCount = 0
	local finished = false
	service.emit = function(message)
		local progress = fieldOf(message, "progress")
		if fieldOf(message, "type") == "musicbrainz:progress" and isProgress(progress) then
			local _, isBusy = status.label(progress)
			if isBusy then busyCount = busyCount + 1 end
		elseif fieldOf(message, "type") == "musicbrainz:candidates" and fieldOf(message, "final") == true then
			finished = true
		end
		emit(message)
	end
	App:act({ type = "musicbrainz:search", custom = true, token = 4343, kind = "album", id = album.id })
	local done = drive(function() return finished end)
	service.emit = emit
	test.truthy(done)
	test.equal(busyCount, 0)
end)

test.it("honours Retry-After when MusicBrainz answers 503", function()
	setupApp()
	reset("hotpink_search.json", "hotpink_release.json")
	mode.failCount = 1
	mode.retryAfter = "5"
	mode.requestTicks = {}
	local album = hotPinkAlbum()
	App:act({ type = "musicbrainz:matchAlbum", albumId = album.id, auto = true, source = "ytdl" })
	local done = drive(function() return #writes >= 12 or #opens > 0 end)
	test.truthy(done)
	test.equal(#writes, 12)
	local ticks = assert(mode.requestTicks)
	test.truthy(#ticks >= 2)
	if #ticks >= 2 then
		test.truthy(ticks[2] - ticks[1] >= 5, "the retry waited at least Retry-After seconds")
	end
end)
