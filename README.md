<img src="site/public/icon.png" width="96" alt="">

# Heosx

A native macOS app (SwiftUI) for Denon/HEOS speakers: a port of the web UI of
[heos-ui](https://github.com/ezeql/heos-ui) (heoscli-go), with the HEOS
protocol that [goheos](https://github.com/ezeql/goheos) speaks written in
Swift. No dependencies beyond the SDK.

<img src="docs/screenshot.png" width="480" alt="Heosx playing a TIDAL track in MAX quality on a group of two speakers, with its artwork, position, transport controls and volume">

Website: <https://heosx.chech.app>

It plays links (direct audio, SoundCloud, anything yt-dlp knows), searches and
browses TIDAL, Deezer and SoundCloud through the HEOS account (artists, albums,
tracks, playlists, the services' own libraries, HEOS playlists and media
servers), plays HEOS favorites and what played lately,
shows what the playing track really is (`MAX · FLAC · 24-bit · 96 kHz`), seeks
over UPnP, shuffles and repeats, shows and edits the speaker's queue, sets
volume and mute within the limit set in the HEOS app, groups speakers any way,
keeps playlists of links, and signs the HEOS account in and out. The media keys
and Now Playing in Control Center drive it too.

State lives in `~/.config/heoscli/`, in the same files and formats heoscli and
heos-ui use: `config.toml` (only the `host` line is touched), `playlists.json`,
`searches.json` and `soundcloud_client_id`.

## Install

```sh
brew install ezeql/personal/heosx
ln -sf "$(brew --prefix)/opt/heosx/Heosx.app" /Applications/Heosx.app
```

Homebrew builds it from source, so Xcode has to be installed, and brings
ffmpeg along. The link puts it in Applications, where upgrades follow it.

## Run from source

```sh
make run    # build, bundle into .build/debug/Heosx.app, run with logs here
make test   # unit tests, then the app end to end against a simulated speaker
make lint   # swift-format, then SwiftLint in Docker
make tla    # the state machines' TLA+ models, checked by tla-checker (Rust)
make format # rewrite the layout with swift-format
make app CONFIG=release && cp -R .build/release/Heosx.app /Applications
```

Needs macOS 15 and Xcode (and Rust's cargo for `make tla`, which builds the checker once). `ffmpeg` (`brew install ffmpeg`) is needed for most
SoundCloud tracks, `yt-dlp` only for links from other sites. Both are found on
`PATH` and in Homebrew's directories, so the app works when opened from Finder.

On macOS:

- **Local Network** (System Settings → Privacy & Security): allow Heosx, or the
  terminal you run it from, or discovery finds nothing.
- **Firewall**, when it is on: allow incoming connections for Heosx. The speaker
  fetches converted SoundCloud tracks from it.

## How it works

| File | What it does |
|---|---|
| `HEOS.swift` | The CLI protocol on port 1255: one command on the wire at a time, replies matched by name and echoed ids, events, debounce, heartbeat, reconnect with backoff. |
| `Network.swift` | Discovery (Denon SSDP target, then a /24 sweep of port 1255), the remembered host, and UPnP: seek, the track's DIDL-Lite for quality and position, and the volume limit. |
| `Links.swift` | Link resolution (SoundCloud's web-player API, yt-dlp fallback) and the HLS conversion: ffmpeg writes a CBR MP3 whose size is known up front, served under `/stream/` with byte ranges. |
| `Store.swift` | The shared files: playlists, search cache. |
| `Model.swift` | State kept current by events, target resolution, position, quality badge, queue, favorites and history, every action. |
| `Remote.swift` | The Mac's side: media keys and Now Playing, Space for play/pause, and reconnecting on wake or when the network comes back. |
| `Views.swift`, `Tabs.swift` | The window, the Playback menu, and the Search, Queue, Speakers, Playlists and Account tabs. |

Every state machine is an enum, with its transitions in one place: the
connection (`HEOS.Link`: idle, connecting, open, retrying, closed), the app's
(`AppModel.Status`: searching, connecting, online, reconnecting, rediscovering,
failed), where searches go (`SearchScope`: loading a service's kinds of search,
or ready), the HLS conversion (`Conversion.Phase`), the cover handed to Now
Playing, the position clock, what is loading (`Loadable`), and which question a
view has open. After 15 seconds of failed retries the app looks for the speakers
again, since a power cut can give them new addresses.

The ones where order matters, because commands, answers and clicks overlap, are
modelled in TLA+ under `tla/` and checked by `make tla`:

| Spec | What it checks |
|---|---|
| `HEOSClient` | No socket left open, a command never gets an earlier command's late reply, one command on the wire, closed is for good, every command returns. |
| `Playing` | The last click is what plays, the screen shows what plays, a converted link that plays keeps its conversion, and no ffmpeg runs for nothing. |
| `SearchScope` | A search only goes out with a kind of search the chosen service offers. |
| `Volume` | One level on the wire per speaker, and the speaker lands where the slider was left. |

Each spec has its fixes as flags in its `.cfg`; setting one to `FALSE` shows the
bug it closed as a counterexample.

Keys: Space plays and pauses, ⌘→ and ⌘← skip, ⌘↑ and ⌘↓ set the volume (all
of them leave a field being typed in alone), ⌘F searches.

Which speaker the controls act on: the one picked under Speakers, otherwise the
biggest group, otherwise the only speaker. The Account tab picks the device the app
talks through (each keeps its own HEOS sign-in), and the next start remembers it.

## Not supported

Same as heos-ui: identifying tracks by listening, sets and live streams,
feeding a whole playlist (Play plays its first track). The phone/web access of
heos-ui is not part of this app.
