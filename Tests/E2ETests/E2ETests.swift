import AppKit
import Foundation
import Network
import Testing

/// The app as people run it, the bundle `make app` builds, against a speaker
/// that lives in this test: it goes straight to the speaker it remembers,
/// loads, shows the track (in Control Center too), follows events, and comes
/// back when the speaker hangs up.
@Test(.timeLimit(.minutes(1))) func aSessionWithASpeaker() async throws {
    let speaker = try await Speaker.listen()
    defer { speaker.stop() }
    let app = try launch()
    defer {
        app.terminate()
        app.waitUntilExit()
    }

    /// Waits until the speaker has been asked `command` that many times, or the app is gone.
    func asked(_ command: String, times: Int = 1, within seconds: TimeInterval = 10) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while speaker.count(command) < times {
            try #require(app.isRunning, "the app quit (a crash report is in ~/Library/Logs/DiagnosticReports)")
            try #require(Date() < deadline, "never asked \(command) \(times)×; asked: \(speaker.log)")
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    // A freshly signed binary can take a while to launch: macOS checks it first.
    try await asked("player/get_now_playing_media", within: 30)
    // The cover reaches Now Playing a tick or two later, on MediaPlayer's own queue.
    try await Task.sleep(for: .seconds(4))
    try #require(app.isRunning, "the app quit showing the first track")

    speaker.play("Second")
    speaker.send("event/player_now_playing_changed", "pid=1")
    try await asked("player/get_now_playing_media", times: 2)

    for (event, message) in [
        ("event/player_state_changed", "pid=1&state=pause"),
        ("event/player_now_playing_progress", "pid=1&cur_pos=61000&duration=200000"),
        ("event/player_volume_changed", "pid=1&level=42&mute=off"),
        ("event/repeat_mode_changed", "pid=1&repeat=on_all"),
        ("event/shuffle_mode_changed", "pid=1&shuffle=on"),
    ] {
        speaker.send(event, message)
    }
    speaker.send("event/players_changed", "")
    try await asked("player/get_players", times: 2)

    speaker.hangUp()
    try await asked("system/register_for_change_events", times: 2)
    try await asked("player/get_now_playing_media", times: 4)
    try await Task.sleep(for: .seconds(2))
    #expect(app.isRunning)
}

/// The app with a home of its own, where heoscli's config remembers the
/// speaker here, so the user's own files are neither read nor written.
private func launch() throws -> Process {
    let root = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
    let binary = root.appending(path: ".build/debug/Heosx.app/Contents/MacOS/Heosx")
    try #require(FileManager.default.isExecutableFile(atPath: binary.path), "no app bundle: run make test")
    let home = FileManager.default.temporaryDirectory.appending(path: "heosx-e2e-\(UUID())")
    let config = home.appending(path: ".config/heoscli")
    try FileManager.default.createDirectory(at: config, withIntermediateDirectories: true)
    try Data("host = \"127.0.0.1\"\n".utf8).write(to: config.appending(path: "config.toml"))
    let process = Process()
    process.executableURL = binary
    process.environment = ProcessInfo.processInfo.environment.merging(["HOME": home.path]) { $1 }
    try process.run()
    return process
}

/// One HEOS player playing one song, on 127.0.0.1:1255 where the app looks
/// for it, keeping a log of every command it is sent.
final class Speaker: @unchecked Sendable {
    private let listener: NWListener
    private let lock = NSLock()
    private var connections: [NWConnection] = []
    private var commands: [String] = []
    private var song = "First"

    private init(_ listener: NWListener) { self.listener = listener }

    static func listen() async throws -> Speaker {
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: 1255)
        let speaker = Speaker(try NWListener(using: parameters))
        speaker.listener.newConnectionHandler = { [weak speaker] in speaker?.accept($0) }
        speaker.listener.start(queue: .global())
        for _ in 0..<100 where speaker.listener.state != .ready {
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(speaker.listener.state == .ready, "port 1255 is taken on this Mac")
        return speaker
    }

    var log: [String] { lock.withLock { commands } }
    func count(_ command: String) -> Int { log.count { $0 == command } }
    func play(_ title: String) { lock.withLock { song = title } }

    func send(_ event: String, _ message: String) {
        let line = Self.line(["heos": ["command": event, "message": message]])
        for connection in lock.withLock({ connections }) {
            connection.send(content: line, completion: .idempotent)
        }
    }

    func hangUp() {
        lock.withLock {
            for connection in connections { connection.cancel() }
            connections = []
        }
    }

    func stop() {
        hangUp()
        listener.cancel()
    }

    private func accept(_ connection: NWConnection) {
        lock.withLock { connections.append(connection) }
        connection.start(queue: .global())
        receive(connection, pending: "")
    }

    private func receive(_ connection: NWConnection, pending: String) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, done, error in
            guard let self else { return }
            var lines = (pending + String(decoding: data ?? Data(), as: UTF8.self)).components(separatedBy: "\r\n")
            let rest = lines.removeLast()
            for line in lines where !line.isEmpty {
                connection.send(content: answer(line), completion: .idempotent)
            }
            if !done && error == nil { receive(connection, pending: rest) }
        }
    }

    /// Success for everything, echoing what was sent as the speaker does,
    /// with the player's details where the app asks for them.
    private func answer(_ line: String) -> Data {
        let parts = line.dropFirst("heos://".count).split(separator: "?", maxSplits: 1).map(String.init)
        let command = parts.first ?? ""
        var message = parts.count > 1 ? parts[1] : ""
        var payload: Any?
        lock.withLock { commands.append(command) }
        switch command {
        case "player/get_players":
            payload = [["name": "E2E Speaker", "pid": 1, "model": "Simulated", "ip": "127.0.0.1"]]
        case "player/get_now_playing_media":
            payload = [
                "type": "song", "song": lock.withLock { song }, "artist": "Heosx", "album": "End to End",
                "image_url": Self.cover, "mid": "1", "sid": 1, "qid": 1,
            ]
        case "player/get_play_state": message += "&state=play"
        case "player/get_play_mode": message += "&repeat=off&shuffle=off"
        case "player/get_volume": message += "&level=30"
        case "player/get_mute": message += "&state=off"
        case "system/check_account": message = "signed_out"
        default: break
        }
        var reply: [String: Any] = ["heos": ["command": command, "result": "success", "message": message]]
        if let payload { reply["payload"] = payload }
        return Self.line(reply)
    }

    private static func line(_ json: [String: Any]) -> Data {
        ((try? JSONSerialization.data(withJSONObject: json)) ?? Data()) + Data("\r\n".utf8)
    }

    /// A real PNG, so the app has an image to hand Now Playing.
    private static let cover: String = {
        let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 8, pixelsHigh: 8, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
        let png = bitmap?.representation(using: .png, properties: [:]) ?? Data()
        return "data:image/png;base64," + png.base64EncodedString()
    }()
}
