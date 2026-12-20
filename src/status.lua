-- What the match dialog says it is doing, and how a score reads against the preselect threshold.
-- Both are plain functions of the service's progress and the live setting so the dialog, the
-- service and the tests agree on them without a window.
local status = {}

---@alias mb.Phase "releases"|"recordings"|"details"

---@class mb.Progress
---@field phase mb.Phase
---@field done number?
---@field total number?
---@field retrySeconds number? # Seconds left of a 503/429 backoff; nil when no backoff is waiting

-- The default preselect threshold, as the settings card and the service both fall back to it.
status.DEFAULT_THRESHOLD = 80
-- How far below the threshold a score still reads as a near miss rather than unlikely.
status.WARNING_BAND = 15

--- The threshold a stored setting value means: a number or numeric string clamped to 0-100.
---@param value unknown
---@return number
function status.threshold(value)
	local number = nil
	if type(value) == "number" then
		number = value
	elseif type(value) == "string" then
		number = tonumber(value)
	end
	if number == nil then number = status.DEFAULT_THRESHOLD end
	if number < 0 then number = 0 elseif number > 100 then number = 100 end
	return math.floor(number + 0.5)
end

---@alias mb.ScoreTier "success"|"warning"|"muted"

--- The colour token a score is drawn in. Scores below the warning band are muted rather than
--- danger: a long candidate list is mostly unlikely editions, and a column of red would read as
--- failures when nothing has gone wrong.
---@param score number
---@param threshold number
---@return mb.ScoreTier
function status.scoreTier(score, threshold)
	local rounded = math.floor(score + 0.5)
	if rounded >= threshold then return "success" end
	if rounded >= threshold - status.WARNING_BAND then return "warning" end
	return "muted"
end

--- The label beside the spinner, and whether it is a backoff (which the dialog shows in warning
--- colour). The busy text appears only while a backoff is actually counting down.
---@param progress mb.Progress
---@return string
---@return boolean
function status.label(progress)
	if progress.retrySeconds ~= nil then
		local seconds = math.max(1, math.ceil(progress.retrySeconds))
		return "MusicBrainz is busy, retrying in " .. tostring(seconds) .. " s", true
	end
	if progress.phase == "recordings" then return "Searching recordings", false end
	if progress.phase == "details" then
		if progress.total ~= nil and progress.total > 0 then
			return string.format("Loading tracks %d of %d", math.min((progress.done or 0) + 1, progress.total), progress.total), false
		end
		return "Loading tracks", false
	end
	return "Searching releases", false
end

return status
