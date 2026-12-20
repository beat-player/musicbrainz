# beat-musicbrainz

MusicBrainz tag matching for [beat](https://github.com/bycruz/beat).

## Install

Download `beat-musicbrainz.lua` from the [latest release](https://github.com/bycruz/beat-musicbrainz/releases/latest) into beat's plugins folder (Settings → Plugins → Open folder), or use beat's **Install from URL** with the release asset URL. Restart beat or switch the plugin on in Settings → Plugins.

## Usage

- Right-click an album → **Match on MusicBrainz**, or right-click a track → **Match on MusicBrainz**.
- The dialog has two steps. First choose a candidate: each has its cover art (loaded from the Cover Art Archive and cached), metadata (artist, date, country, label/catalog number, format, barcode, status/type, track counts) and the selected release's full track list with track durations beside the local files' durations. A high-confidence match (every track mapped to a similar title) is preselected, and a selected release's details show a loading state while they arrive.
- **Review changes** opens a confirmation page showing a per-track diff: each changed field shows the old value in red (`- old`) and the new value in green (`+ new`), while unchanged key fields stay in normal text. **Back** and **Apply** stay at the bottom; nothing is written before Apply, and Apply is disabled when nothing would change. **Also set cover** is enabled when beat supports cover writing (`beat.features.coverWrite`), embedding the release front cover in every written file, and is otherwise shown disabled with a note.
- **Apply** writes title, artist, album, album artist, track, track count, disc, date and genre (from the release group's tags, when present) with beat's metadata writer.
- Settings → Plugins has a **MusicBrainz** card setting the minimum score (default 80%) a high-confidence match needs to be preselected.

The plugin asks MusicBrainz for at most one request per second and identifies itself as `beat-musicbrainz/<version> ( https://github.com/bycruz/beat-musicbrainz )`, as MusicBrainz requires.

## Development

The plugin is built with [lde](https://lde.sh). Tests use recorded MusicBrainz JSON fixtures and need no network.

```sh
lde test
lye check
lde bundle --outfile beat-musicbrainz.lua
```

`lde.json` lists beat as a dev dependency for tests and types. A clean `lde bundle` (without installing dev dependencies) produces a small bundle that uses beat's host modules at run time; run tests after removing `target/` if you need to rebuild that small bundle locally.
