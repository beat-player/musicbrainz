-- The message kinds this plugin sends through the app: the overlay asks the service to search or
-- cancels a search it left, and the service reports progress, candidates, covers or a failure
-- back to the overlay. Every one is `custom` because the app does not own their types.
---@class mb.SearchMessage: beat.CustomMessage
---@field const type "musicbrainz:search"
---@field custom true
---@field token number
---@field kind "album"|"track"
---@field id number

---@class mb.CancelMessage: beat.CustomMessage
---@field const type "musicbrainz:cancel"
---@field custom true
---@field token number

---@class mb.ProgressMessage: beat.CustomMessage
---@field const type "musicbrainz:progress"
---@field custom true
---@field token number
---@field progress mb.Progress

---@class mb.CandidatesMessage: beat.CustomMessage
---@field const type "musicbrainz:candidates"
---@field custom true
---@field token number
---@field candidates mb.Candidate[]
---@field selectedId string?
---@field final boolean?

---@class mb.CoverMessage: beat.CustomMessage
---@field const type "musicbrainz:cover"
---@field custom true
---@field token number
---@field id string
---@field kind "thumb"|"full"
---@field path string?

---@class mb.ErrorMessage: beat.CustomMessage
---@field const type "musicbrainz:error"
---@field custom true
---@field token number
---@field message string

---@class mb.SelectMessage: beat.CustomMessage
---@field const type "musicbrainz:select"
---@field custom true
---@field index number

---@class mb.NextMessage: beat.CustomMessage
---@field const type "musicbrainz:next"
---@field custom true

---@class mb.BackMessage: beat.CustomMessage
---@field const type "musicbrainz:back"
---@field custom true

---@class mb.ToggleCoverMessage: beat.CustomMessage
---@field const type "musicbrainz:toggleCover"
---@field custom true

---@class mb.ApplyMessage: beat.CustomMessage
---@field const type "musicbrainz:apply"
---@field custom true

---@class mb.MatchAlbumMessage: beat.MessageFields
---@field const type "musicbrainz:matchAlbum"
---@field albumId number
---@field auto boolean
---@field source string?

return {}
