-- Which MusicBrainz toasts open the review dialog when clicked: the toast service has no action
-- button of its own, so the plugin remembers the album for each auto-tag toast's timestamp and the
-- dismissToast interceptor opens the dialog instead of only dismissing the toast.
local toastActions = {}

---@type table<number, unknown>
local actions = {}

---@param at number
---@param action unknown # The message to send when the toast is clicked
function toastActions.set(at, action)
	actions[at] = action
end

---@param at number
---@return unknown
function toastActions.take(at)
	local action = actions[at]
	actions[at] = nil
	return action
end

return toastActions
