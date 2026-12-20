-- MusicBrainz matching for beat's plugins folder: an album and a track menu entry open the match
-- dialog, the service searches and ranks through the app's HTTP service, and the dialog writes the
-- chosen tags through beat's own writeMetadata message.
local beat = require("beat")
local version = require("beat-musicbrainz.version")
local service = require("beat-musicbrainz.service")
local overlay = require("beat-musicbrainz.overlay")
local settings = require("beat-musicbrainz.settings")
local toastActions = require("beat-musicbrainz.toast_actions")

return beat.plugin({
	name = "musicbrainz",
	version = version,
	author = "beat",
	description = "Matches album and track tags against MusicBrainz",
	requires = { core = "^1.0.0", library = "^1.0.0", metadata = "^1.0.0" },
	setup = function(handle)
		handle.service("musicbrainz:service", service)
		handle.overlay("musicbrainz:match", overlay)
		handle.settings(settings.definition)

		handle.action({
			menu = "album",
			title = "Match on MusicBrainz",
			icon = "search",
			order = 70,
			message = function(ctx)
				local album = assert(ctx.album)
				return { type = "open", overlay = "musicbrainz:match", kind = "album", id = album.id }
			end
		})
		handle.action({
			menu = "track",
			title = "Match on MusicBrainz",
			icon = "search",
			order = 70,
			message = function(ctx)
				local track = assert(ctx.track)
				return { type = "open", overlay = "musicbrainz:match", kind = "track", id = track.id }
			end
		})
		handle.intercept("dismissToast", function(message, app, proceed)
			proceed(message)
			if type(message.at) == "number" then
				local albumId = toastActions.take(message.at)
				if albumId ~= nil then
					app:act({ type = "open", overlay = "musicbrainz:match", kind = "album", id = albumId })
				end
			end
		end)
	end
})
