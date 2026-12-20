-- The MusicBrainz service: it takes a search request from the overlay, schedules the web service
-- calls through beat's shared HTTP service at most once a second, keeps the search's candidates
-- together as their releases and cover art arrive, and hands the overlay the ranked result or the
-- reason there is none. All of the matching rules live in `beat-musicbrainz.client`; this is the
-- queue, the cover cache and the messages around them.
local fs = require("fs")
local path = require("path")
local paths = require("beat.paths")
local mb = require("beat-musicbrainz.client")
local writer = require("beat-musicbrainz.writer")
local toastActions = require("beat-musicbrainz.toast_actions")
local status = require("beat-musicbrainz.status")

---@class mb.Job
---@field url string
---@field token number
---@field retries number
---@field retryWaitTotal number?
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
---@field albumId number?
---@field auto boolean?
---@field notify boolean?
---@field source string?

---@class mb.PendingAuto
---@field token number
---@field albumId number
---@field albumTitle string
---@field candidate mb.Candidate

---@class mb.Service: beat.ServiceInstance
---@field http beat.HttpService
---@field library beat.LibraryService
---@field settings beat.SettingsService
---@field toasts beat.ToastsService
---@field emit fun(message: unknown)
---@field queue mb.Job[]
---@field inflight beat.HttpHandle?
---@field nextAt number
---@field now number
---@field activeToken number?
---@field batch mb.Batch?
---@field pendingAuto mb.PendingAuto?
---@field nextToken number
---@field phase mb.Progress? # What the dialog's search is doing, without any backoff
---@field retryUntil number? # When the 503/429 backoff being waited out ends
---@field shownRetry number? # The whole seconds of that backoff the dialog was last told
---@field downloads number # Cover downloads under way
local Service = {}
Service.__index = Service
Service.needs = { "http", "library", "settings", "toasts", "emit" }

---@param deps { http: beat.HttpService, library: beat.LibraryService, settings: beat.SettingsService, toasts: beat.ToastsService, emit: fun(message: unknown) }
---@return mb.Service
function Service.new(deps)
	return setmetatable({
		http = deps.http,
		library = deps.library,
		settings = deps.settings,
		toasts = deps.toasts,
		emit = deps.emit,
		queue = {},
		nextAt = 0,
		now = 0,
		nextToken = 0,
		downloads = 0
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
		return "MusicBrainz is still busy (HTTP " .. tostring(response.status) .. ")."
	end
	return "MusicBrainz answered HTTP " .. tostring(response.status) .. "."
end

---@param value unknown
---@param key string
---@return unknown
local function field(value, key)
	if type(value) ~= "table" then return nil end
	return value[key]
end

--- Retry-After from a response's headers, in seconds, when beat provides them for this request.
---@param response beat.HttpResponse
---@return number?
local function retryAfterSeconds(response)
	local headers = field(response, "headers")
	if type(headers) ~= "table" then return nil end
	for key, value in pairs(headers) do
		if type(key) == "string" and key:lower() == "retry-after" and type(value) == "string" then
			local seconds = value:match("^%s*(%d+)%s*$") or value:match("^%s*(%d+%.%d+)%s*$")
			if seconds ~= nil then return tonumber(seconds) end
		end
	end
	return nil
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

--- Whether the active search belongs to the dialog; an automatic match reports nothing until it ends.
---@return boolean
function Service:forDialog()
	return self.activeToken ~= nil and (self.batch == nil or self.batch.notify ~= true)
end

---@param token number
---@param retrySeconds number?
function Service:emitProgress(token, retrySeconds)
	local phase = self.phase
	if phase == nil or self.activeToken ~= token or not self:forDialog() then return end
	---@type mb.Progress
	local progress = { phase = phase.phase, done = phase.done, total = phase.total, retrySeconds = retrySeconds }
	self.emit({ type = "musicbrainz:progress", custom = true, token = token, progress = progress })
end

---@param token number
---@param phase mb.Phase
---@param done number?
---@param total number?
function Service:progress(token, phase, done, total)
	if self.activeToken ~= token then return end
	self.phase = { phase = phase, done = done, total = total }
	self:emitProgress(token, nil)
end

---@param text string
function Service:toastError(text)
	self.toasts:show(text, "error")
end

---@param text string
---@param action unknown
function Service:toastErrorWithAction(text, action)
	self.toasts:show(text, "error")
	local toast = self.toasts.list[#self.toasts.list]
	if toast ~= nil then toastActions.set(toast.at, action) end
end

---@param token number
---@param message string
function Service:fail(token, message)
	if self.activeToken ~= token then return end
	local notify = self.batch ~= nil and self.batch.notify == true
	local auto = self.batch ~= nil and self.batch.auto == true
	local albumId = self.batch ~= nil and self.batch.albumId or nil
	local source = self.batch ~= nil and self.batch.source or nil
	self.queue = {}
	self.batch = nil
	if self.inflight ~= nil then
		self.inflight:cancel()
		self.inflight = nil
	end
	self.activeToken = nil
	if notify and auto and albumId ~= nil then
		self:toastErrorWithAction(message .. " Try again.", {
			type = "musicbrainz:matchAlbum",
			albumId = albumId,
			auto = true,
			source = source
		})
	elseif notify then
		self:toastError(message)
	end
	self.emit({ type = "musicbrainz:error", custom = true, token = token, message = message })
end

function Service:reset()
	if self.inflight ~= nil then
		self.inflight:cancel()
		self.inflight = nil
	end
	self.queue = {}
	self.batch = nil
	self.pendingAuto = nil
	self.activeToken = nil
	self.phase = nil
	self.retryUntil = nil
	self.shownRetry = nil
end

---@param token number
---@param url string
---@param onResponse fun(job: mb.Job, response: beat.HttpResponse)
local function enqueue(self, token, url, onResponse)
	self.queue[#self.queue + 1] = { url = url, token = token, retries = 0, onResponse = onResponse }
end

---@return number
function Service:minConfidence()
	return status.threshold(self.settings:plugin("musicbrainz").minConfidence)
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
		self:coverFinished(token, id, kind, nil)
		return
	end
	fs.mkdirAll(path.dirname(dest))
	self.downloads = self.downloads + 1
	local okCall = pcall(function()
		self.http:download({
			url = url,
			path = dest,
			onDone = function(ok)
				self.downloads = math.max(0, self.downloads - 1)
				if self.activeToken ~= token then return end
				if ok then
					self:coverFinished(token, id, kind, dest)
				elseif index < #urls then
					self:downloadCover(token, id, kind, index + 1, dest)
				else
					self:coverFinished(token, id, kind, nil)
				end
			end
		})
	end)
	if not okCall then
		self.downloads = math.max(0, self.downloads - 1)
		self:coverFinished(token, id, kind, nil)
	end
end

---@param token number
---@param id string
---@param kind "thumb"|"full"
---@param path string?
function Service:coverFinished(token, id, kind, path)
	if token == self.activeToken then
		self.emit({ type = "musicbrainz:cover", custom = true, token = token, id = id, kind = kind, path = path })
	end
	local pending = self.pendingAuto
	if kind == "full" and pending ~= nil and pending.token == token and pending.candidate.id == id then
		self.pendingAuto = nil
		if token == self.activeToken then
			self:completeAutoApply(token, pending.albumId, pending.albumTitle, pending.candidate, path)
		end
	end
end

---@param token number
---@param id string
---@param kind "thumb"|"full"
---@param dest string
function Service:ensureCover(token, id, kind, dest)
	if fs.isfile(dest) then
		self:coverFinished(token, id, kind, dest)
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

---@class mb.StartOptions
---@field auto boolean
---@field source string?

---@param token number
---@param kind "album"|"track"
---@param id number
---@param opts mb.StartOptions?
function Service:start(token, kind, id, opts)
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
		self:progress(token, "recordings")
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
		candidates = {},
		albumId = album.id,
		auto = opts ~= nil and opts.auto == true,
		notify = opts ~= nil,
		source = opts ~= nil and opts.source or nil
	}
	self:progress(token, "releases")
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
	self:progress(token, "details", 0, total)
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
		self:progress(token, "details", batch.done, batch.total)
		self:emitCandidates(token, batch, nil, false)
		return
	end
	self.phase = nil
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
	local albumId = batch.albumId
	local albumTitle = batch.album ~= nil and batch.album.title or "album"
	if albumTitle == "" and candidates[1] ~= nil then albumTitle = candidates[1].title end
	if batch.notify == true and batch.auto == true then
		self.batch = nil
		local top = candidates[1]
		if top ~= nil and albumId ~= nil and top.highConfidence and top.score >= self:minConfidence() then
			self:tryAutoApply(token, albumId, albumTitle, top)
		elseif albumId ~= nil then
			self.toasts:show(albumTitle .. ": choose a MusicBrainz match")
			local toast = self.toasts.list[#self.toasts.list]
			if toast ~= nil then
				toastActions.set(toast.at, { type = "open", overlay = "musicbrainz:match", kind = "album", id = albumId })
			end
		end
		return
	end
	batch.candidates = candidates
	self:emitCandidates(token, batch, selectedId, true)
	self.batch = nil
end

---@param token number
---@param albumId number
---@param albumTitle string
---@param candidate mb.Candidate
function Service:tryAutoApply(token, albumId, albumTitle, candidate)
	local coverPath = nil
	if mb.coverWriteSupported() then
		coverPath = candidate.coverFullPath
		if coverPath == nil and not candidate.coverFullFailed then
			local full = coverCacheFile(candidate.id, "full")
			if fs.isfile(full) then
				coverPath = full
			else
				self.pendingAuto = { token = token, albumId = albumId, albumTitle = albumTitle, candidate = candidate }
				return
			end
		end
	end
	self:completeAutoApply(token, albumId, albumTitle, candidate, coverPath)
end

---@param token number
---@param albumId number
---@param albumTitle string
---@param candidate mb.Candidate
---@param coverPath string?
function Service:completeAutoApply(token, albumId, albumTitle, candidate, coverPath)
	if token ~= self.activeToken then return end
	writer.apply(function(message) self.emit(message) end, self.library.current, candidate, coverPath)
	self.toasts:show("Tagged " .. albumTitle .. " from MusicBrainz")
	self.pendingAuto = nil
	self.activeToken = nil
end

---@param message mb.MatchAlbumMessage
function Service:matchAlbum(message)
	local albumId = message.albumId
	if type(albumId) ~= "number" then
		self:toastError("MusicBrainz match needs an album id.")
		return
	end
	local library = self.library.current
	if library == nil then
		self:toastError("The library is not loaded yet.")
		return
	end
	local album = library:album(albumId)
	if album == nil or #album.tracks == 0 then
		self:toastError("That album is no longer in the library.")
		return
	end
	if message.auto ~= true then
		self.emit({ type = "open", overlay = "musicbrainz:match", kind = "album", id = albumId })
		return
	end
	self:reset()
	self.nextToken = self.nextToken - 1
	local token = self.nextToken
	self:start(token, "album", albumId, { auto = true, source = message.source })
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
		local retryAfter = retryAfterSeconds(response) or 0
		local delay = math.max(mb.RETRY_BASE_SECONDS * (2 ^ job.retries), retryAfter)
		local waited = job.retryWaitTotal or 0
		local remaining = mb.RETRY_TOTAL_SECONDS - waited
		if remaining > 0 then
			if delay > remaining then delay = remaining end
			job.retries = job.retries + 1
			job.retryWaitTotal = waited + delay
			table.insert(self.queue, 1, job)
			self.nextAt = math.max(self.nextAt, self.now + delay)
			-- The dialog counts the backoff down; an automatic match retries silently.
			self.retryUntil = self.nextAt
			self.shownRetry = math.ceil(self.nextAt - self.now)
			self:emitProgress(job.token, self.shownRetry)
			return
		end
	end
	job.onResponse(job, response)
end

---@param now number
---@return boolean?
---@return (boolean|number)?
---@return boolean?
function Service:step(now)
	self.now = now
	if self.activeToken == nil then return nil end
	-- The dialog's spinner is a canvas: while its search or a cover is under way the frame is
	-- repainted at the display's rate, without building the view again.
	local spinning = self:forDialog() and (self.batch ~= nil or self.downloads > 0)
	if self.inflight ~= nil then
		if spinning then return nil, true, true end
		return nil, 0.1
	end
	local job = self.queue[1]
	if job == nil then
		if spinning then return nil, true, true end
		return nil
	end
	if now < self.nextAt then
		local retryUntil = self.retryUntil
		if retryUntil ~= nil then
			local seconds = math.ceil(retryUntil - now)
			if seconds ~= self.shownRetry then
				self.shownRetry = seconds
				self:emitProgress(job.token, seconds)
			end
		end
		if spinning then return nil, true, true end
		return nil, math.max(0.01, self.nextAt - now)
	end
	table.remove(self.queue, 1)
	if job.token ~= self.activeToken then return nil end
	if self.retryUntil ~= nil then
		-- The backoff is over and the request goes again: back to saying what is being fetched.
		self.retryUntil = nil
		self.shownRetry = nil
		self:emitProgress(job.token, nil)
	end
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
	if spinning then return nil, true, true end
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

---@param self mb.Service
---@param message mb.MatchAlbumMessage
---@return nil
local function onMatchAlbum(self, message)
	self:matchAlbum(message)
	return nil
end

Service.on = {
	["musicbrainz:search"] = onSearch,
	["musicbrainz:cancel"] = onCancel,
	["musicbrainz:matchAlbum"] = onMatchAlbum
}

function Service:close()
	self:reset()
end

return Service
