# Heox

A native macOS app (SwiftUI) for Denon/HEOS speakers: a port of the web UI of
[heos-ui](https://github.com/ezeql/heos-ui) (heoscli-go), with the HEOS
protocol that [goheos](https://github.com/ezeql/goheos) speaks written in
Swift. No dependencies beyond the SDK.

<img src="docs/screenshot.png" width="480" alt="Heox playing a TIDAL track in MAX quality on a group of two speakers, with its artwork, position, transport controls and volume">

Website: <https://heox.chech.app>

It plays links (direct audio, SoundCloud, anything yt-dlp knows), searches
TIDAL through the HEOS account, shows what the playing track really is
(`MAX · FLAC · 24-bit · 96 kHz`), seeks over UPnP, sets volume and mute, groups
and ungroups, keeps playlists of links, and signs the HEOS account in and out.

State lives in `~/.config/heoscli/`, in the same files and formats heoscli and
heos-ui use: `config.toml` (only the `host` line is touched), `playlists.json`,
`searches.json` and `soundcloud_client_id`.

## Install

```sh
brew install ezeql/personal/heox
ln -sf "$(brew --prefix)/opt/heox/Heox.app" /Applications/Heox.app
```

Homebrew builds it from source, so Xcode has to be installed, and brings
ffmpeg along. The link puts it in Applications, where upgrades follow it.

## Run from source

```sh
make run    # build, bundle into .build/debug/Heox.app, run with logs here
make test   # swift test
make lint   # swift-format, then SwiftLint in Docker
make format # rewrite the layout with swift-format
make app CONFIG=release && cp -R .build/release/Heox.app /Applications
```

Needs macOS 15 and Xcode. `ffmpeg` (`brew install ffmpeg`) is needed for most
SoundCloud tracks, `yt-dlp` only for links from other sites. Both are found on
`PATH` and in Homebrew's directories, so the app works when opened from Finder.

On macOS:

- **Local Network** (System Settings → Privacy & Security): allow Heox, or the
  terminal you run it from, or discovery finds nothing.
- **Firewall**, when it is on: allow incoming connections for Heox. The speaker
  fetches converted SoundCloud tracks from it.

## How it works

| File | What it does |
|---|---|
| `HEOS.swift` | The CLI protocol on port 1255: one command in flight, replies matched by name and echoed ids, events, debounce, heartbeat, reconnect with backoff. |
| `Network.swift` | Discovery (Denon SSDP target, then a /24 sweep of port 1255), the remembered host, and UPnP: seek and the track's DIDL-Lite for quality. |
| `Links.swift` | Link resolution (SoundCloud's web-player API, yt-dlp fallback) and the HLS conversion: ffmpeg writes a CBR MP3 whose size is known up front, served under `/stream/` with byte ranges. |
| `Store.swift` | The shared files: playlists, search cache. |
| `Model.swift` | State kept current by events, target resolution, position clock, quality badge, every action. |
| `Views.swift` | The window. |

Which speaker the controls act on: the one picked under Speakers, otherwise the
biggest group, otherwise the only speaker. The Account tab picks the device the app
talks through (each keeps its own HEOS sign-in), and the next start remembers it.

## Not supported

Same as heos-ui: identifying tracks by listening, sets and live streams,
feeding a whole playlist (Play plays its first track). The phone/web access of
heos-ui is not part of this app.
