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
local mode = { search = "hotpink_search.json", detail = "hotpink_release.json", fail = false }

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
	mode = { search = search, detail = detail, fail = false }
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
	for _ = 1, 80 do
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

test.it("auto applies a confident thin-tag album and toasts a review action", function()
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
		test.equal(#opens, 1, "clicking the toast opens the review dialog")
		local open = assert(opens[1])
		test.equal(open.overlay, "musicbrainz:match")
		test.equal(open.kind, "album")
		test.equal(open.id, album.id)
	end
end)

test.it("auto falls back to the dialog when no confident but unmatching candidate exists", function()
	setupApp()
	reset("hotpink_search.json", "release_deluxe.json")
	local album = hotPinkAlbum()
	App:act({ type = "musicbrainz:matchAlbum", albumId = album.id, auto = true })
	local done = drive(function() return #opens > 0 end)
	test.truthy(done)
	test.equal(#writes, 0)
	test.equal(#opens, 1)
	local open = assert(opens[1])
	test.equal(open.overlay, "musicbrainz:match")
	test.equal(open.kind, "album")
	test.equal(open.id, album.id)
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
