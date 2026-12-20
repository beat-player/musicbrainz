-- The MusicBrainz client against recorded web service responses: what it asks for, how it ranks a
-- release and maps its tracks, and which tag fields a match writes. Nothing here opens the
-- network or the app.
local test = require("lde-test")
local fs = require("fs")
local mb = require("beat-musicbrainz.client")
local version = require("beat-musicbrainz.version")

---@param name string
---@return string
local function fixture(name)
	return assert(fs.read("tests/fixtures/" .. name))
end

---@return mb.LocalAlbum
local function demoAlbum()
	local titles = {
		"Daisy",
		"Toxic",
		"Deal With It",
		"Slumber Party",
		"Drunk With My Friends",
		"Little Boy",
		"Cry",
		"L8r Boi",
		"Good While It Lasted",
		"Clitoris! The Musical"
	}
	local artists = {
		"Ashnikko",
		"Ashnikko",
		"Ashnikko feat. Kelis",
		"Ashnikko feat. Princess Nokia",
		"Ashnikko",
		"Ashnikko",
		"Ashnikko feat. Grimes",
		"Ashnikko",
		"Ashnikko",
		"Ashnikko"
	}
	---@type mb.LocalTrack[]
	local tracks = {}
	for at = 1, #titles do
		tracks[at] = {
			id = at,
			title = titles[at],
			artist = artists[at],
			album = "DEMIDEVIL",
			albumArtist = "Ashnikko",
			number = at,
			disc = 1,
			year = 2021,
			genre = "Music"
		}
	end
	return { title = "DEMIDEVIL", artist = "Ashnikko", year = 2021, tracks = tracks }
end

test.it("builds the Lucene queries and URLs MusicBrainz expects", function()
	test.equal(mb.albumQuery("DEMIDEVIL", "Ashnikko"), 'release:"DEMIDEVIL" AND artist:"Ashnikko"')
	test.equal(
		mb.albumQuery("DEMIDEVIL", "Ashnikko", 10, true),
		'release:"DEMIDEVIL" AND artist:"Ashnikko" AND tracks:10'
	)
	test.equal(
		mb.albumQuery('Say "Hi"', "A\\B"),
		'release:"Say \\"Hi\\"" AND artist:"A\\\\B"'
	)
	test.equal(mb.trackQuery("Daisy", "Ashnikko"), 'recording:"Daisy" AND artist:"Ashnikko"')

	local searchUrl = mb.releaseSearchUrl(mb.albumQuery("DEMIDEVIL", "Ashnikko"), 5)
	test.equal(
		searchUrl,
		"https://musicbrainz.org/ws/2/release/?query=release%3A%22DEMIDEVIL%22%20AND%20artist%3A%22Ashnikko%22&fmt=json&limit=5"
	)
	local recordingUrl = mb.recordingSearchUrl(mb.trackQuery("Daisy", "Ashnikko"), 3)
	test.truthy(recordingUrl:find("https://musicbrainz.org/ws/2/recording/?query=", 1, true) == 1)
	test.truthy(recordingUrl:find("fmt=json&limit=3", 1, true) ~= nil)
	test.equal(
		mb.releaseUrl("00b5e504-261b-4d14-84e1-0bca2bc69501"),
		"https://musicbrainz.org/ws/2/release/00b5e504-261b-4d14-84e1-0bca2bc69501?inc=recordings+artist-credits+release-groups+media+labels+tags&fmt=json"
	)
	test.equal(
		mb.USER_AGENT,
		"beat-musicbrainz/" .. version .. " ( https://github.com/bycruz/beat-musicbrainz )"
	)
end)

test.it("reads release candidates and the chosen release from MusicBrainz JSON", function()
	local stubs = assert(mb.parseReleaseSearch(fixture("release_search.json")))
	test.equal(#stubs, 4)
	local first = assert(stubs[1])
	test.equal(first.id, "00b5e504-261b-4d14-84e1-0bca2bc69501")
	test.equal(first.title, "DEMIDEVIL")
	test.equal(first.artist, "Ashnikko")
	test.equal(first.trackCount, 10)
	test.equal(first.releaseGroupType, "Album")
	test.equal(first.year, 2021)

	local release = assert(mb.parseReleaseDetail(fixture("release_demidevil.json")))
	test.equal(release.id, first.id)
	test.equal(release.title, "DEMIDEVIL")
	test.equal(release.artist, "Ashnikko")
	test.equal(release.date, "2021-01-15")
	test.equal(release.year, 2021)
	test.equal(release.genre, "hip hop")
	test.equal(release.trackCount, 10)
	test.equal(#release.tracks, 10)
	local third = release.tracks[3]
	test.truthy(third ~= nil)
	if third ~= nil then
		test.equal(third.title, "Deal With It")
		test.equal(third.artist, "Ashnikko feat. Kelis")
		test.equal(third.disc, 1)
		test.equal(third.number, 3)
	end

	test.equal(release.barcode, "190295193195")
	test.equal(#release.mediums, 1)
	if release.mediums[1] ~= nil then
		test.equal(release.mediums[1].format, "CD")
		test.equal(release.mediums[1].trackCount, 10)
	end
	test.truthy(#release.secondaryTypes >= 1)
	if release.tracks[1] ~= nil then test.equal(release.tracks[1].length, 146523) end

	local missing, err = mb.parseReleaseSearch("not json")
	test.equal(missing, nil)
	test.truthy(err ~= nil)
end)

test.it("ranks an exact track list above a deluxe edition with the same tracks", function()
	local album = demoAlbum()
	local demidevil = assert(mb.parseReleaseDetail(fixture("release_demidevil.json")))
	local deluxe = assert(mb.parseReleaseDetail(fixture("release_deluxe.json")))

	local match = mb.matchRelease(demidevil, album)
	test.equal(match.mappedCount, 10)
	test.equal(match.highConfidence, true)
	test.equal(match.titleScore, 1)
	test.equal(match.trackCountScore, 1)
	test.truthy(math.abs(match.score - 100) < 0.001)
	test.equal(#match.mapping, 10)
	local firstMatch = assert(match.mapping[1])
	test.equal(firstMatch.numberMatch, true)
	test.equal(firstMatch.releaseTrack ~= nil and firstMatch.releaseTrack.title, "Daisy")

	local stubs = assert(mb.parseReleaseSearch(fixture("release_search.json")))
	local rankedStubs = mb.rankStubs(stubs, album)
	test.equal(#rankedStubs, 4)
	local stub = assert(rankedStubs[1])
	local placeholder = mb.stubCandidate(stub, album)
	test.equal(placeholder.loading, true)
	test.equal(placeholder.tracks and #placeholder.tracks or 0, 0)
	test.equal(placeholder.previews and #placeholder.previews or 0, 0)

	local candidates = mb.rankReleases({ deluxe, demidevil }, album)
	test.equal(#candidates, 2)
	local best = assert(candidates[1])
	local second = assert(candidates[2])
	test.equal(best.id, demidevil.id)
	test.equal(best.highConfidence, true)
	test.equal(second.id, deluxe.id)
	test.equal(second.highConfidence, false)
	test.equal(second.matchedTracks, 10)
	test.truthy(best.score > second.score)
	test.truthy(second.score > 90)
end)

test.it("maps by disc and track number first, then by title similarity", function()
	---@type mb.Release
	local release = {
		id = "release-1",
		title = "Album",
		artist = "Artist",
		labelInfos = {},
		mediums = {},
		secondaryTypes = {},
		trackCount = 3,
		tracks = {
			{ title = "Daisy", artist = "Artist", number = 1, disc = 1 },
			{ title = "Toxic", artist = "Artist", number = 2, disc = 1 },
			{ title = "Holiday", artist = "Artist", number = 3, disc = 1 }
		}
	}
	---@type mb.LocalTrack[]
	local tracks = {
		{
			id = 1,
			title = "Daisy",
			artist = "Artist",
			album = "Album",
			albumArtist = "Artist",
			number = 2,
			disc = 1
		},
		{
			id = 2,
			title = "Holiday",
			artist = "Artist",
			album = "Album",
			albumArtist = "Artist",
			number = nil,
			disc = nil
		},
		{
			id = 3,
			title = "Nowhere Song",
			artist = "Artist",
			album = "Album",
			albumArtist = "Artist",
			number = nil,
			disc = nil
		}
	}
	local match = mb.matchRelease(release, { title = "Album", artist = "Artist", year = 2020, tracks = tracks })
	test.equal(#match.mapping, 3)
	local firstRow = assert(match.mapping[1])
	test.equal(firstRow.numberMatch, true)
	test.equal(firstRow.releaseTrack ~= nil and firstRow.releaseTrack.title, "Toxic")
	test.truthy(firstRow.similarity < 1)
	local secondRow = assert(match.mapping[2])
	test.equal(secondRow.numberMatch, false)
	test.equal(secondRow.releaseTrack ~= nil and secondRow.releaseTrack.title, "Holiday")
	test.equal(secondRow.similarity, 1)
	local thirdRow = assert(match.mapping[3])
	test.equal(thirdRow.releaseTrack, nil)
	test.equal(thirdRow.similarity, 0)
	test.equal(match.mappedCount, 2)
	test.equal(match.highConfidence, false)

	---@type mb.Release
	local twoDiscs = {
		id = "release-2",
		title = "Double",
		artist = "Artist",
		labelInfos = {},
		mediums = {},
		secondaryTypes = {},
		trackCount = 2,
		tracks = {
			{ title = "Intro", artist = "Artist", number = 1, disc = 1 },
			{ title = "Outro", artist = "Artist", number = 1, disc = 2 }
		}
	}
	---@type mb.LocalTrack[]
	local discTrack = {
		{
			id = 1,
			title = "Outro",
			artist = "Artist",
			album = "Double",
			albumArtist = "Artist",
			number = 1,
			disc = 2
		}
	}
	local discMatch = mb.matchRelease(twoDiscs, { title = "Double", artist = "Artist", tracks = discTrack })
	local discRow = assert(discMatch.mapping[1])
	test.equal(discRow.numberMatch, true)
	test.equal(discRow.releaseTrack ~= nil and discRow.releaseTrack.title, "Outro")
	test.equal(discRow.releaseTrack ~= nil and discRow.releaseTrack.disc, 2)
end)

test.it("turns a release match into the tag fields written for every track", function()
	local album = demoAlbum()
	local release = assert(mb.parseReleaseDetail(fixture("release_demidevil.json")))
	local candidate = mb.releaseCandidate(release, album, 100)
	test.equal(#candidate.previews, 10)
	test.equal(candidate.highConfidence, true)
	test.equal(candidate.matchedTracks, 10)
	test.equal(candidate.totalTracks, 10)
	test.equal(candidate.genre, "hip hop")

	test.equal(#candidate.tracks, 10)
	local firstTrack = assert(candidate.tracks[1])
	test.equal(firstTrack.title, "Daisy")
	test.equal(firstTrack.length, 146523)
	test.equal(firstTrack.localTitle, "Daisy")
	test.equal(firstTrack.mapped, true)
	local localFirst = assert(album.tracks[1])
	test.equal(firstTrack.localDuration, localFirst.duration)
	test.equal(candidate.mediums[1] ~= nil and candidate.mediums[1].format, "CD")
	test.equal(candidate.barcode, "190295193195")

	local first = assert(candidate.previews[1])
	test.equal(first.matched, true)
	test.equal(first.releaseTitle, "Daisy")
	test.equal(first.disc, 1)
	test.equal(first.trackNumber, 1)
	test.equal(first.tagChanges.title, "Daisy")
	test.equal(first.tagChanges.artist, "Ashnikko")
	test.equal(first.tagChanges.album, "DEMIDEVIL")
	test.equal(first.tagChanges.albumArtist, "Ashnikko")
	test.equal(first.tagChanges.track, 1)
	test.equal(first.tagChanges.trackCount, 10)
	test.equal(first.tagChanges.disc, 1)
	test.equal(first.tagChanges.date, "2021-01-15")
	test.equal(first.tagChanges.genre, "hip hop")

	local changesByField = {}
	for _, change in ipairs(first.changes) do changesByField[change.field] = change end
	local countChange = changesByField.trackCount
	test.truthy(countChange ~= nil)
	if countChange ~= nil then
		test.equal(countChange.before, "")
		test.equal(countChange.after, "10")
	end
	local dateChange = changesByField.date
	test.truthy(dateChange ~= nil)
	if dateChange ~= nil then
		test.equal(dateChange.before, "2021")
		test.equal(dateChange.after, "2021-01-15")
	end
	local genreChange = changesByField.genre
	test.truthy(genreChange ~= nil)
	if genreChange ~= nil then
		test.equal(genreChange.before, "Music")
		test.equal(genreChange.after, "hip hop")
	end

	local third = assert(candidate.previews[3])
	test.equal(third.tagChanges.title, "Deal With It")
	test.equal(third.tagChanges.artist, "Ashnikko feat. Kelis")
	test.equal(third.tagChanges.track, 3)

	local noGenre = assert(mb.parseReleaseDetail(fixture("release_demidevil.json")))
	noGenre.genre = nil
	local withoutGenre = mb.releaseCandidate(noGenre, album)
	local preview = assert(withoutGenre.previews[1])
	test.equal(preview.tagChanges.genre, nil)
end)

test.it("ranks a single track's recordings from the artist and title query", function()
	local recordings = assert(mb.parseRecordingSearch(fixture("recording_search.json")))
	test.truthy(#recordings >= 3)
	local album = demoAlbum()
	local localTrack = assert(album.tracks[1])
	local candidates = mb.rankRecordings(recordings, localTrack)
	test.truthy(#candidates >= 1)
	local top = assert(candidates[1])
	test.equal(top.title, "Daisy")
	test.equal(top.artist, "Ashnikko")
	test.equal(top.highConfidence, true)
	test.equal(top.matchedTracks, 1)
	test.equal(top.totalTracks, 1)
	local preview = assert(top.previews[1])
	test.equal(preview.matched, true)
	test.equal(preview.tagChanges.title, "Daisy")
	test.equal(preview.tagChanges.artist, "Ashnikko")
	test.equal(preview.tagChanges.album, "DEMIDEVIL")
	test.equal(preview.tagChanges.albumArtist, "Ashnikko")
	test.equal(preview.tagChanges.track, 1)
	test.equal(preview.tagChanges.trackCount, 10)
	test.equal(preview.tagChanges.disc, 1)
	test.equal(preview.tagChanges.date, "2021-01-15")
	test.equal(preview.tagChanges.genre, "hip hop")
end)

test.it("ranks a release from thin YouTube-style album tags without dates", function()
	local release = assert(mb.parseReleaseDetail(fixture("hotpink_release.json")))
	local search = assert(mb.parseReleaseSearch(fixture("hotpink_search.json")))
	test.equal(#search, 1)
	---@type mb.LocalTrack[]
	local tracks = {}
	for at, releaseTrack in ipairs(release.tracks) do
		tracks[at] = {
			id = at,
			title = releaseTrack.title,
			artist = "Doja Cat",
			album = "Hot Pink",
			albumArtist = "",
			number = at,
			disc = 1,
			year = nil,
			genre = nil,
			duration = 180
		}
	end
	local album = { title = "Hot Pink", artist = "Doja Cat", year = nil, tracks = tracks }
	local match = mb.matchRelease(release, album)
	test.equal(match.mappedCount, 12)
	test.equal(match.highConfidence, true)
	test.truthy(math.abs(match.titleScore - 1) < 0.001)
	local candidate = mb.releaseCandidate(release, album)
	test.equal(candidate.highConfidence, true)
	test.equal(candidate.matchedTracks, 12)
	test.equal(candidate.totalTracks, 12)
	test.equal(candidate.trackCount, 12)
	test.truthy(candidate.score >= 80)
	test.equal(#candidate.tracks, 12)
	local firstCandidateTrack = assert(candidate.tracks[1])
	local firstReleaseTrack = assert(release.tracks[1])
	test.equal(firstCandidateTrack.localTitle, firstReleaseTrack.title)
	test.equal(firstCandidateTrack.mapped, true)
	test.truthy(candidate.genre ~= nil)
end)


test.it("normalises featured credits, punctuation, case and ampersands for title comparison", function()
	test.equal(mb.similarity("Won’t Bite", "Won't Bite (feat. Smino)"), 1)
	test.equal(mb.similarity("Like That – feat. Gucci Mane", "Like That"), 1)
	test.equal(mb.similarity("Like That - feat. Gucci Mane", "Like That"), 1)
	test.equal(mb.similarity("Juicy (with Tyga)", "Juicy"), 1)
	test.equal(mb.similarity("Rock & Roll", "Rock and Roll"), 1)
	test.equal(mb.similarity("Shout!", "shout"), 1)
end)

---@return mb.LocalAlbum
local function hotPinkStandardAlbum()
	local standard = assert(mb.parseReleaseDetail(fixture("hotpink_release.json")))
	---@type mb.LocalTrack[]
	local tracks = {}
	for at, track in ipairs(standard.tracks) do
		tracks[at] = {
			id = at,
			title = track.title,
			artist = "Doja Cat",
			album = "Hot Pink",
			albumArtist = "Doja Cat",
			number = at,
			disc = 1,
			year = 2019,
			genre = nil,
			duration = 180
		}
	end
	return { title = "Hot Pink", artist = "Doja Cat", year = 2019, tracks = tracks }
end

test.it("matches Hot Pink from YouTube-style titles confidently", function()
	local release = assert(mb.parseReleaseDetail(fixture("hotpink_release.json")))
	local youtubeTitles = {
		"Cyber Sex",
		"Won't Bite (feat. Smino)",
		"Rules",
		"Bottom Bitch",
		"Say So",
		"Like That - feat. Gucci Mane",
		"Talk Dirty",
		"Addiction",
		"Streets",
		"Shine",
		"Better Than Me",
		"Juicy (with Tyga)"
	}
	---@type mb.LocalTrack[]
	local tracks = {}
	for at, title in ipairs(youtubeTitles) do
		tracks[at] = {
			id = at,
			title = title,
			artist = "Doja Cat",
			album = "Hot Pink",
			albumArtist = "Doja Cat",
			number = at,
			disc = 1,
			year = 2019,
			genre = "pop rap",
			duration = 180
		}
	end
	local album = { title = "Hot Pink", artist = "Doja Cat", year = 2019, tracks = tracks }
	local match = mb.matchRelease(release, album)
	test.equal(match.mappedCount, 12)
	test.equal(match.titleScore, 1)
	test.equal(match.minSimilarity, 1)
	test.equal(match.highConfidence, true)
	local candidate = mb.releaseCandidate(release, album)
	test.equal(candidate.highConfidence, true)
	test.truthy(candidate.score >= 80)
end)

test.it("does not treat a 30-track deluxe edition as a confident match for a standard album", function()
	local standard = assert(mb.parseReleaseDetail(fixture("hotpink_release.json")))
	local deluxe = assert(mb.parseReleaseDetail(fixture("hotpink_deluxe.json")))
	---@type mb.LocalTrack[]
	local tracks = {}
	for at, track in ipairs(standard.tracks) do
		tracks[at] = {
			id = at,
			title = track.title,
			artist = "Doja Cat",
			album = "Hot Pink",
			albumArtist = "Doja Cat",
			number = at,
			disc = 1,
			year = 2019,
			duration = 180
		}
	end
	local album = { title = "Hot Pink", artist = "Doja Cat", year = 2019, tracks = tracks }
	local match = mb.matchRelease(deluxe, album)
	test.equal(match.mappedCount, 12)
	test.equal(deluxe.trackCount, 30)
	test.equal(match.highConfidence, false)
	local candidates = mb.rankReleases({ deluxe, standard }, album)
	local top = assert(candidates[1])
	test.equal(top.id, standard.id)
	test.equal(top.highConfidence, true)
	local second = assert(candidates[2])
	test.equal(second.id, deluxe.id)
	test.equal(second.highConfidence, false)
end)

test.it("prefers Official, earliest and most common country among equivalent editions", function()
	local album = hotPinkStandardAlbum()
	---@param id string
	---@param status string
	---@param date string
	---@param country string?
	---@return mb.Release
	local function edition(id, status, date, country)
		local release = assert(mb.parseReleaseDetail(fixture("hotpink_release.json")))
		release.id = id
		release.status = status
		release.date = date
		release.year = tonumber(date:sub(1, 4))
		release.country = country
		release.searchScore = 100
		return release
	end
	local releases = {
		edition("withdrawn-2019", "Withdrawn", "2019-01-01", "US"),
		edition("official-gb-2021", "Official", "2021-01-01", "GB"),
		edition("official-us-2020-c", "Official", "2020-01-01", "US"),
		edition("official-us-2020-b", "Official", "2020-01-01", "US"),
		edition("official-us-2020-a", "Official", "2020-01-01", "US"),
		edition("official-gb-2020", "Official", "2020-01-01", "GB")
	}
	local ranked = mb.rankReleases(releases, album)
	test.equal(#ranked, 6)
	local top = assert(ranked[1])
	test.equal(top.id, "official-us-2020-a", "Official earliest US edition wins the tie")
	test.equal(top.status, "Official")
	test.equal(top.date, "2020-01-01")
	test.equal(top.country, "US")
	test.equal(top.highConfidence, true)
end)
