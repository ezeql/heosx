import Foundation
import Testing

@testable import Heosx

@Test func commandLine() {
    #expect(HEOS.uri("system/heart_beat", [:]) == "heos://system/heart_beat")
    // Reverse key order, only & = % escaped, url last and verbatim.
    #expect(
        HEOS.uri("browse/search", ["sid": "10", "search": "a&b=c 100%", "scid": "3"])
            == "heos://browse/search?sid=10&search=a%26b%3Dc 100%25&scid=3")
    #expect(
        HEOS.uri("browse/play_stream", ["pid": "1", "url": "http://x/a.mp3?b=1&c=2"])
            == "heos://browse/play_stream?pid=1&url=http://x/a.mp3?b=1&c=2")
}

@Test func targets() throws {
    let players = [
        Player(id: 1, name: "Kitchen", model: "", ip: "10.0.0.1"),
        Player(id: 2, name: "Bedroom", model: "", ip: "10.0.0.2"),
    ]
    #expect(throws: Failure.self) { try Targets.resolve(players, [], pinned: nil) }
    #expect(try Targets.resolve(players, [], pinned: 2).label == "Bedroom")
    #expect(try Targets.resolve([players[0]], [], pinned: nil).playerID == 1)

    let group = SpeakerGroup(id: 1, name: "Home", leader: 1, members: [2])
    let target = try Targets.resolve(players, [group], pinned: nil)
    #expect(target.playerID == 1 && target.isGroup && target.description == "Home (Kitchen, Bedroom)")
    #expect(Targets.renderer(for: players[1], players, [group]).id == 1)
    // No target: the first by name.
    #expect(Targets.shown(players, nil)?.id == 2)
}

@Test func quality() {
    #expect(
        Quality.describe(.init(format: "flac", bits: 24, rate: 96000), tidal: true)
            == Quality(badge: "MAX", detail: "FLAC · 24-bit · 96 kHz"))
    #expect(Quality.describe(.init(format: "FLAC", bits: 16, rate: 44100), tidal: true)?.badge == "HIGH")
    #expect(
        Quality.describe(.init(format: "FLAC", bits: 16, rate: 44100), tidal: true)?.detail
            == "FLAC · 16-bit · 44.1 kHz")
    #expect(Quality.describe(.init(format: "AAC", rate: 44100), tidal: true)?.badge == "LOW")
    #expect(Quality.describe(.init(format: "FLAC", bits: 24, rate: 48000), tidal: false)?.badge == "Hi-Res")
    #expect(Quality.describe(.init(bits: 16), tidal: true)?.badge == "")
    #expect(Quality.describe(.init(), tidal: true) == nil)
}

@Test func rendererMetadata() {
    let answer =
        "<TrackMetaData>&lt;DIDL-Lite&gt;&lt;item&gt;&lt;dc:title&gt;Rock &amp;amp; Roll&lt;/dc:title&gt;"
        + "&lt;res bitsPerSample=&quot;24&quot; sampleFrequency=&quot;96000&quot;&gt;x&lt;/res&gt;"
        + "&lt;desc id=&quot;audioFormat&quot; nameSpace=&quot;aios&quot;&gt;FLAC&lt;/desc&gt;&lt;/item&gt;&lt;/DIDL-Lite&gt;</TrackMetaData>"
    #expect(UPnP.parseTrack(answer) == UPnP.Track(title: "Rock & Roll", format: "FLAC", bits: 24, rate: 96000))
    let position = UPnP.parseTrack("<TrackDuration>00:03:10</TrackDuration><RelTime>0:00:02.500</RelTime>")
    #expect(position.duration == 190 && position.position == 2.5)
    #expect(UPnP.seconds("NOT_IMPLEMENTED") == 0)
}

@Test func configHostLine() {
    #expect(Discovery.withHost("", "10.0.0.1") == "host = \"10.0.0.1\"\n")
    #expect(Discovery.withHost("proxy_port = 8090", "10.0.0.1") == "proxy_port = 8090\nhost = \"10.0.0.1\"\n")
    #expect(
        Discovery.withHost("host = \"1.2.3.4\"\nproxy_port = 8090\n", "10.0.0.1")
            == "host = \"10.0.0.1\"\nproxy_port = 8090\n")
}

@Test func ssdpReplies() {
    let reply =
        "HTTP/1.1 200 OK\r\nST: urn:schemas-denon-com:device:ACT-Denon:1\r\nLOCATION: http://192.168.1.6:60006/upnp/desc/aios_device/aios_device.xml\r\n\r\n"
    #expect(Discovery.replyHost(reply) == "192.168.1.6")
    #expect(Discovery.replyHost("HTTP/1.1 200 OK\r\nST: urn:schemas-denon-com:device:ACT-Denon:1\r\n\r\n") == "")
    #expect(Discovery.replyHost("HTTP/1.1 200 OK\r\nST: upnp:rootdevice\r\n\r\n") == nil)
}

@Test func byteRanges() {
    #expect(StreamServer.byteRange(nil, size: 100)! == (0..<100, false))
    #expect(StreamServer.byteRange("bytes=10-19", size: 100)! == (10..<20, true))
    #expect(StreamServer.byteRange("bytes=90-", size: 100)! == (90..<100, true))
    #expect(StreamServer.byteRange("bytes=-10", size: 100)! == (90..<100, true))
    #expect(StreamServer.byteRange("bytes=50-500", size: 100)! == (50..<100, true))
    #expect(StreamServer.byteRange("bytes=100-", size: 100) == nil)
    #expect(StreamServer.byteRange("bytes=20-10", size: 100) == nil)
}

@Test func clockDiscountsPauses() {
    let start = Date(timeIntervalSince1970: 0)
    var clock = PlaybackClock(duration: 60, started: start)
    #expect(clock.position(at: start.addingTimeInterval(10)) == 10)
    clock.sync(playing: false, at: start.addingTimeInterval(10))
    #expect(clock.position(at: start.addingTimeInterval(30)) == 10)
    clock.sync(playing: true, at: start.addingTimeInterval(30))
    #expect(clock.position(at: start.addingTimeInterval(35)) == 15)
    clock.anchor(50, at: start.addingTimeInterval(35))
    #expect(clock.position(at: start.addingTimeInterval(100)) == 60)  // capped at the length
}

@MainActor @Test func playlistsShareHeoscliSchema() throws {
    let file = FileManager.default.temporaryDirectory.appending(path: "heosx-test-\(UUID()).json")
    defer { try? FileManager.default.removeItem(at: file) }
    try Data(
        #"{"playlists": {"Mix": [{"url": "https://a/1.mp3", "title": "", "artist": null, "duration": 61, "image": null}, {"url": ""}]}}"#
            .utf8
    )
    .write(to: file)
    let library = Library(file: file)
    #expect(library.all.map(\.name) == ["Mix"])
    #expect(library.all[0].items == [PlaylistItem(url: "https://a/1.mp3", title: "https://a/1.mp3", duration: 61)])
    try library.add("mix", PlaylistItem(url: "https://a/2.mp3", title: "Two"))
    #expect(throws: Failure.self) { try library.add("Mix", PlaylistItem(url: "https://a/2.mp3", title: "Two")) }
    try library.move("Mix", from: [1], to: 0)
    // Saved with nulls spelled out, as the Python tool writes them.
    let saved = try #require(String(data: Data(contentsOf: file), encoding: .utf8))
    #expect(saved.contains(#""artist" : null"#))
    #expect(Library(file: file).all[0].items.map(\.title) == ["Two", "https://a/1.mp3"])
}

@Test func readingsDoNotCountPauses() {
    let start = Date(timeIntervalSince1970: 0)
    let reading = Reading(position: 10, duration: 100, at: start)
    #expect(reading.position(at: start.addingTimeInterval(5), playing: true) == 15)
    #expect(reading.position(at: start.addingTimeInterval(5), playing: false) == 10)
    // Paused at 5 s in: the position holds there however long the pause.
    let paused = reading.rebased(at: start.addingTimeInterval(5), wasPlaying: true)
    #expect(paused.position(at: start.addingTimeInterval(60), playing: false) == 15)
    // Playing again at 60 s: it runs from there, not from before the pause.
    let resumed = paused.rebased(at: start.addingTimeInterval(60), wasPlaying: false)
    #expect(resumed.position(at: start.addingTimeInterval(62), playing: true) == 17)
    #expect(resumed.position(at: start.addingTimeInterval(500), playing: true) == 100)  // never past the end
}

@Test func queueMovesBecomeDestinationIDs() {
    // The first moved entry's 1-based place once the move is done.
    #expect(QueueItem.destination(moving: [0], to: 3) == 3)
    #expect(QueueItem.destination(moving: [3], to: 0) == 1)
    #expect(QueueItem.destination(moving: [1, 2], to: 5) == 4)
    var items = (1...5).map { QueueItem(id: $0, song: "\($0)") }
    items.move(fromOffsets: [1, 2], toOffset: 5)
    #expect(items.firstIndex { $0.id == 2 }! + 1 == 4)
}

/// What services list, in the shapes seen from TIDAL, Deezer and HEOS itself.
@Test func entries() {
    let album = Entry(
        [
            "container": "yes", "type": "playlist", "cid": "LIBPLAYLIST-1", "playable": "yes",
            "name": "Justice %26 Daft Punk Live",
        ], source: 10, at: 0)
    #expect(album?.name == "Justice & Daft Punk Live")
    #expect(
        album?.kind
            == .folder(Folder(source: 10, cid: "LIBPLAYLIST-1", name: "Justice & Daft Punk Live", playable: true)))
    let artist = Entry(
        ["container": "yes", "type": "artist", "cid": "LIBARTIST-8847", "playable": "no", "name": "Daft Punk"],
        source: 10, at: 1)
    #expect(artist?.kind == .folder(Folder(source: 10, cid: "LIBARTIST-8847", name: "Daft Punk")))
    let song = Entry(
        [
            "container": "no", "mid": "20115559", "type": "song", "playable": "yes", "name": "Giorgio by Moroder",
            "artist": "Daft Punk", "album": "Random Access Memories",
        ], source: 10, parent: "LIBALBUM-20115556", at: 2)
    #expect(song?.kind == .track(mid: "20115559") && song?.parent == "LIBALBUM-20115556")
    #expect(song?.detail == "Daft Punk · Random Access Memories")
    #expect(
        Entry(["mid": "s9", "type": "station", "name": "Radio"], source: 1026, parent: "STATIONS", at: 0)?.kind
            == .station(mid: "s9"))
    #expect(
        Entry(["name": "NAS", "type": "heos_server", "sid": 123_456], source: 1024, at: 0)?.kind
            == .folder(Folder(source: 123_456, name: "NAS")))
    #expect(Entry(["name": "100% Hits", "mid": "1"], source: 5, at: 0)?.name == "100% Hits")
    #expect(Entry(["name": "No id", "container": "no"], source: 5, at: 0) == nil)
    #expect(Entry.favorite(["name": "Jazz", "mid": "s1", "type": "station"], at: 2)?.kind == .preset(3))
    #expect(Entry.favorite(["name": "Folder", "container": "yes", "cid": "x"], at: 0) == nil)
    // Cached tracks come back as the search listed them.
    let hit = Hit(song!, service: "TIDAL")
    #expect(hit?.mid == "20115559" && Entry(hit!, at: 4).kind == .track(mid: "20115559"))
    #expect(Hit(album!, service: "TIDAL") == nil)
}
