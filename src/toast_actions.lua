-- Which MusicBrainz toasts open the review dialog when clicked: the toast service has no action
-- button of its own, so the plugin remembers the album for each auto-tag toast's timestamp and the
-- dismissToast interceptor opens the dialog instead of only dismissing the toast.
local toastActions = {}

---@type table<number, number>
local actions = {}

---@param at number
---@param albumId number
function toastActions.set(at, albumId)
	actions[at] = albumId
end

---@param at number
---@return number?
function toastActions.take(at)
	local albumId = actions[at]
	actions[at] = nil
	return albumId
end

return toastActions
