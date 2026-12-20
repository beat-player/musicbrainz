-- The MusicBrainz service: it takes a search request from the overlay, schedules the web service
-- calls through beat's shared HTTP service at most once a second, keeps the search's candidates
-- together as their releases and cover art arrive, and hands the overlay the ranked result or the
-- reason there is none. All of the matching rules live in `beat-musicbrainz.client`; this is the
-- queue, the cover cache and the messages around them.
local fs = require("fs")
local path = require("path")
local paths = require("beat.paths")
local mb = require("beat-musicbrainz.client")

---@class mb.Job
---@field url string
---@field token number
---@field retries number
---@field onResponse fun(job: mb.Job, response: beat.HttpResponse)

---@class mb.Batch
---@field kind "album"|"track"
---@field token number
---@field album mb.LocalAlbum?
---@field track mb.LocalTrack?
---@field total number
---@field done number
---@field stubs mb.ReleaseStub[]
---@field releases mb.Release[]
---@field candidates mb.Candidate[]

---@class mb.Service: beat.ServiceInstance
---@field http beat.HttpService
---@field library beat.LibraryService
---@field settings beat.SettingsService
---@field emit fun(message: beat.AnyMessage)
---@field queue mb.Job[]
---@field inflight beat.HttpHandle?
---@field nextAt number
---@field now number
---@field activeToken number?
---@field batch mb.Batch?
local Service = {}
Service.__index = Service
Service.needs = { "http", "library", "settings", "emit" }

---@param deps { http: beat.HttpService, library: beat.LibraryService, settings: beat.SettingsService, emit: fun(message: beat.AnyMessage) }
---@return mb.Service
function Service.new(deps)
	return setmetatable({
		http = deps.http,
		library = deps.library,
		settings = deps.settings,
		emit = deps.emit,
		queue = {},
		nextAt = 0,
		now = 0
	}, Service)
end

---@param track beat.Track
---@return mb.LocalTrack
local function snapshotTrack(track)
	return {
		id = track.id,
		title = track.title,
		artist = track.artist,
		album = track.album,
		albumArtist = track.albumArtist,
		number = track.number,
		disc = track.disc,
		year = track.year,
		genre = track.genre,
		duration = track.duration
	}
end

---@param album beat.Album
---@return mb.LocalAlbum
local function snapshotAlbum(album)
	---@type mb.LocalTrack[]
	local tracks = {}
	for at, track in ipairs(album.tracks) do tracks[at] = snapshotTrack(track) end
	return { title = album.title, artist = album.artist, year = album.year, tracks = tracks }
end

---@param response beat.HttpResponse
---@return string
local function httpError(response)
	if response.status == 0 then
		return "Couldn't reach MusicBrainz: " .. (response.error or "network error")
	end
	if response.status == 503 or response.status == 429 then
		return "MusicBrainz is rate limiting requests (HTTP " .. tostring(response.status) .. "). Try again shortly."
	end
	return "MusicBrainz answered HTTP " .. tostring(response.status) .. "."
end

---@param response beat.HttpResponse
---@return boolean
local function failed(response)
	return response.status == 0 or response.error ~= nil or response.status < 200 or response.status >= 300
end

---@param id string
---@param kind "thumb"|"full"
---@return string
local function coverCacheFile(id, kind)
	return path.join(path.join(paths.directory(), "musicbrainz-covers"), id .. "-" .. kind .. ".img")
end

---@param token number
---@param text string
function Service:progress(token, text)
	if self.activeToken ~= token then return end
	self.emit({ type = "musicbrainz:progress", custom = true, token = token, text = text })
end

---@param token number
---@param message string
function Service:fail(token, message)
	if self.activeToken ~= token then return end
	self.queue = {}
	self.batch = nil
	if self.inflight ~= nil then
		self.inflight:cancel()
		self.inflight = nil
	end
	self.activeToken = nil
	self.emit({ type = "musicbrainz:error", custom = true, token = token, message = message })
end

function Service:reset()
	if self.inflight ~= nil then
		self.inflight:cancel()
		self.inflight = nil
	end
	self.queue = {}
	self.batch = nil
	self.activeToken = nil
end

---@param token number
---@param url string
---@param onResponse fun(job: mb.Job, response: beat.HttpResponse)
local function enqueue(self, token, url, onResponse)
	self.queue[#self.queue + 1] = { url = url, token = token, retries = 0, onResponse = onResponse }
end

---@return number
function Service:minConfidence()
	local values = self.settings:plugin("musicbrainz")
	local value = values.minConfidence
	local number = nil
	if type(value) == "number" then
		number = value
	elseif type(value) == "string" then
		number = tonumber(value)
	end
	if number == nil then number = 80 end
	if number < 0 then number = 0 elseif number > 100 then number = 100 end
	return number
end

---@param candidates mb.Candidate[]
---@return string?
function Service:preselectId(candidates)
	local threshold = self:minConfidence()
	for _, candidate in ipairs(candidates) do
		if candidate.highConfidence and candidate.score >= threshold then return candidate.id end
	end
	return nil
end

---@param token number
---@param id string
---@param kind "thumb"|"full"
---@param index number
---@param dest string
function Service:downloadCover(token, id, kind, index, dest)
	local urls
	if kind == "thumb" then
		urls = { "https://coverartarchive.org/release/" .. id .. "/front-250" }
	else
		urls = {
			"https://coverartarchive.org/release/" .. id .. "/front-1200",
			"https://coverartarchive.org/release/" .. id .. "/front",
			"https://coverartarchive.org/release/" .. id .. "/front-500"
		}
	end
	local url = urls[index]
	if url == nil then
		if token == self.activeToken then
			self.emit({ type = "musicbrainz:cover", custom = true, token = token, id = id, kind = kind, path = nil })
		end
		return
	end
	fs.mkdirAll(path.dirname(dest))
	local okCall = pcall(function()
		self.http:download({
			url = url,
			path = dest,
			onDone = function(ok)
				if self.activeToken ~= token then return end
				if ok then
					self.emit({ type = "musicbrainz:cover", custom = true, token = token, id = id, kind = kind, path = dest })
				elseif index < #urls then
					self:downloadCover(token, id, kind, index + 1, dest)
				else
					self.emit({ type = "musicbrainz:cover", custom = true, token = token, id = id, kind = kind, path = nil })
				end
			end
		})
	end)
	if not okCall then
		if token == self.activeToken then
			self.emit({ type = "musicbrainz:cover", custom = true, token = token, id = id, kind = kind, path = nil })
		end
	end
end

---@param token number
---@param id string
---@param kind "thumb"|"full"
---@param dest string
function Service:ensureCover(token, id, kind, dest)
	if fs.isfile(dest) then
		if token == self.activeToken then
			self.emit({ type = "musicbrainz:cover", custom = true, token = token, id = id, kind = kind, path = dest })
		end
		return
	end
	self:downloadCover(token, id, kind, 1, dest)
end

---@param token number
---@param batch mb.Batch
---@param selectedId string?
---@param final boolean
function Service:emitCandidates(token, batch, selectedId, final)
	local copy = {}
	for at, candidate in ipairs(batch.candidates) do copy[at] = candidate end
	self.emit({
		type = "musicbrainz:candidates",
		custom = true,
		token = token,
		candidates = copy,
		selectedId = selectedId,
		final = final
	})
end

---@param token number
---@param kind "album"|"track"
---@param id number
function Service:start(token, kind, id)
	self:reset()
	self.activeToken = token
	local library = self.library.current
	if library == nil then
		self:fail(token, "The library is not loaded yet.")
		return
	end
	if kind == "track" then
		local track = library:track(id)
		if track == nil then
			self:fail(token, "This track is no longer in the library.")
			return
		end
		local localTrack = snapshotTrack(track)
		self.batch = {
			kind = "track",
			token = token,
			album = nil,
			track = localTrack,
			total = 0,
			done = 0,
			stubs = {},
			releases = {},
			candidates = {}
		}
		self:progress(token, "Searching recordings…")
		enqueue(self, token, mb.recordingSearchUrl(mb.trackQuery(track.title, track.artist), mb.MAX_CANDIDATES), function(job, response)
			self:onRecordingSearch(job, response)
		end)
		return
	end

	local album = library:album(id)
	if album == nil or #album.tracks == 0 then
		self:fail(token, "This album is no longer in the library.")
		return
	end
	local localAlbum = snapshotAlbum(album)
	self.batch = {
		kind = "album",
		token = token,
		album = localAlbum,
		track = nil,
		total = 0,
		done = 0,
		stubs = {},
		releases = {},
		candidates = {}
	}
	self:progress(token, "Searching releases…")
	local query = mb.albumQuery(album.title, album.artist, #album.tracks, false)
	enqueue(self, token, mb.releaseSearchUrl(query, mb.MAX_CANDIDATES), function(job, response)
		self:onReleaseSearch(job, response)
	end)
end

---@param job mb.Job
---@param response beat.HttpResponse
function Service:onReleaseSearch(job, response)
	local batch = self.batch
	if batch == nil or batch.token ~= job.token or batch.kind ~= "album" or batch.album == nil then return end
	if failed(response) then
		self:fail(job.token, httpError(response))
		return
	end
	local stubs, err = mb.parseReleaseSearch(response.body or "")
	if stubs == nil then
		self:fail(job.token, err or "MusicBrainz returned an unexpected release search.")
		return
	end
	local album = batch.album
	if #stubs == 0 then
		self:fail(job.token, 'No releases matched "' .. album.title .. '" by ' .. album.artist .. ".")
		return
	end
	local sorted = mb.rankStubs(stubs, album)
	local total = math.min(#sorted, mb.MAX_CANDIDATES)
	batch.total = total
	batch.done = 0
	for index = 1, total do
		local stub = sorted[index]
		if stub ~= nil then
			batch.stubs[index] = stub
			batch.candidates[index] = mb.stubCandidate(stub, album)
		end
	end
	local first = batch.candidates[1]
	local token = job.token
	self:emitCandidates(token, batch, first ~= nil and first.id or nil, false)
	for index = 1, total do
		local stub = batch.stubs[index]
		if stub ~= nil then
			enqueue(self, token, mb.releaseUrl(stub.id), function(detailJob, detailResponse)
				self:onReleaseDetail(detailJob, detailResponse, stub)
			end)
		end
	end
end

---@param job mb.Job
---@param response beat.HttpResponse
---@param stub mb.ReleaseStub
function Service:onReleaseDetail(job, response, stub)
	local batch = self.batch
	if batch == nil or batch.token ~= job.token or batch.kind ~= "album" or batch.album == nil then return end
	if failed(response) then
		self:fail(job.token, httpError(response))
		return
	end
	local release, err = mb.parseReleaseDetail(response.body or "")
	if release == nil then
		self:fail(job.token, err or "MusicBrainz returned an unexpected release.")
		return
	end
	release.searchScore = stub.score
	batch.releases[#batch.releases + 1] = release
	local index = nil
	for at, candidateStub in ipairs(batch.stubs) do
		if candidateStub.id == stub.id then
			index = at
			break
		end
	end
	local token = job.token
	if index ~= nil then
		local candidate = mb.releaseCandidate(release, batch.album, stub.score)
		local thumb = coverCacheFile(stub.id, "thumb")
		if fs.isfile(thumb) then candidate.coverPath = thumb end
		if mb.coverWriteSupported() then
			local full = coverCacheFile(stub.id, "full")
			if fs.isfile(full) then candidate.coverFullPath = full end
		end
		batch.candidates[index] = candidate
		self:ensureCover(token, stub.id, "thumb", thumb)
		if mb.coverWriteSupported() then
			self:ensureCover(token, stub.id, "full", coverCacheFile(stub.id, "full"))
		end
	end
	batch.done = batch.done + 1
	if batch.done < batch.total then
		self:emitCandidates(token, batch, nil, false)
		return
	end
	local candidates = mb.rankReleases(batch.releases, batch.album)
	for _, candidate in ipairs(candidates) do
		local thumb = coverCacheFile(candidate.id, "thumb")
		if fs.isfile(thumb) then candidate.coverPath = thumb end
		if mb.coverWriteSupported() then
			local full = coverCacheFile(candidate.id, "full")
			if fs.isfile(full) then candidate.coverFullPath = full end
		end
	end
	local selectedId = self:preselectId(candidates)
	batch.candidates = candidates
	self:emitCandidates(token, batch, selectedId, true)
	self.batch = nil
end

---@param job mb.Job
---@param response beat.HttpResponse
function Service:onRecordingSearch(job, response)
	local batch = self.batch
	if batch == nil or batch.token ~= job.token or batch.kind ~= "track" or batch.track == nil then return end
	if failed(response) then
		self:fail(job.token, httpError(response))
		return
	end
	local recordings, err = mb.parseRecordingSearch(response.body or "")
	if recordings == nil then
		self:fail(job.token, err or "MusicBrainz returned an unexpected recording search.")
		return
	end
	if #recordings == 0 then
		local track = batch.track
		self:fail(job.token, 'No recordings matched "' .. track.title .. '" by ' .. track.artist .. ".")
		return
	end
	local candidates = mb.rankRecordings(recordings, batch.track)
	local selectedId = self:preselectId(candidates)
	local token = job.token
	batch.candidates = candidates
	self:emitCandidates(token, batch, selectedId, true)
	self.batch = nil
end

---@param job mb.Job
---@param response beat.HttpResponse
function Service:finish(job, response)
	self.inflight = nil
	if job.token ~= self.activeToken then return end
	if response.status == 503 or response.status == 429 then
		job.retries = job.retries + 1
		if job.retries <= mb.RATE_LIMIT_RETRIES then
			table.insert(self.queue, 1, job)
			self.nextAt = math.max(self.nextAt, self.now + 2)
			self:progress(job.token, "MusicBrainz is busy, retrying…")
			return
		end
	end
	job.onResponse(job, response)
end

---@param now number
---@return boolean?
---@return number?
function Service:step(now)
	self.now = now
	if self.activeToken == nil then return nil end
	if self.inflight ~= nil then return nil, 0.1 end
	local job = self.queue[1]
	if job == nil then return nil end
	if now < self.nextAt then return nil, math.max(0.01, self.nextAt - now) end
	table.remove(self.queue, 1)
	if job.token ~= self.activeToken then return nil end
	self.nextAt = now + mb.REQUEST_INTERVAL
	self.inflight = self.http:request({
		url = job.url,
		headers = {
			["User-Agent"] = mb.USER_AGENT,
			["Accept"] = "application/json"
		},
		onDone = function(response)
			self:finish(job, response)
		end
	})
	return nil, 0.1
end

---@param self mb.Service
---@param message mb.SearchMessage
---@return nil
local function onSearch(self, message)
	self:start(message.token, message.kind, message.id)
	return nil
end

---@param self mb.Service
---@param message mb.CancelMessage
---@return nil
local function onCancel(self, message)
	if message.token == self.activeToken then self:reset() end
	return nil
end

Service.on = {
	["musicbrainz:search"] = onSearch,
	["musicbrainz:cancel"] = onCancel
}

function Service:close()
	self:reset()
end

return Service
