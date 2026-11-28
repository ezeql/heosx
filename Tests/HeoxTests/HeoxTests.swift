import Foundation
import Testing

@testable import Heox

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

@Test func messages() throws {
    let line = Data(
        #"{"heos":{"command":"system/check_account","result":"success","message":"signed_in&un=me%40x.com"}}"#.utf8)
    let message = try #require(HEOSMessage(line: line))
    #expect(message.ok)
    #expect(message.params == ["signed_in": "", "un": "me@x.com"])

    let failed = try #require(
        HEOSMessage(
            line: Data(
                #"{"heos":{"command":"browse/search","result":"fail","message":"eid=12&text=System error&syserrno=-1063"}}"#
                    .utf8)))
    #expect(!failed.ok)
    #expect(failed.int("syserrno") == -1063)
    #expect(HEOSError.failed(command: "", id: 12, text: "", system: -1063).isAuthentication)
    #expect(!HEOSError.failed(command: "", id: 2, text: "", system: nil).isAuthentication)

    let event = try #require(
        HEOSMessage(
            line: Data(
                #"{"heos":{"command":"event/player_volume_changed","message":"pid=5&level=30.0&mute=off"}}"#.utf8)))
    #expect(event.ok && event.int("level") == 30)
}

@Test func repliesAreMatchedByTheIdsTheyEcho() throws {
    let reply = try #require(
        HEOSMessage(
            line: Data(#"{"heos":{"command":"player/get_volume","result":"success","message":"pid=1&level=10"}}"#.utf8))
    )
    #expect(HEOS.answers(reply, command: "player/get_volume", params: ["pid": "1"]))
    #expect(!HEOS.answers(reply, command: "player/get_volume", params: ["pid": "2"]))
    #expect(!HEOS.answers(reply, command: "player/get_mute", params: ["pid": "1"]))
    let search = try #require(
        HEOSMessage(line: Data(#"{"heos":{"command":"browse/search","message":"sid=10&search=a%26b"}}"#.utf8)))
    #expect(HEOS.answers(search, command: "browse/search", params: ["sid": "10", "search": "a&b"]))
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

@Test func links() {
    #expect(Resolver.directlyPlayable("https://example.com/a/track.MP3"))
    #expect(!Resolver.directlyPlayable("https://soundcloud.com/dj/set"))
    #expect(!Resolver.directlyPlayable("ftp://example.com/a.mp3"))
    #expect(SoundCloud.owns("https://m.soundcloud.com/dj/set"))
    #expect(!SoundCloud.owns("https://notsoundcloud.com/x"))
}

@MainActor @Test func playlistsShareHeoscliSchema() throws {
    let file = FileManager.default.temporaryDirectory.appending(path: "heox-test-\(UUID()).json")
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
