import Foundation
import Network

// Turning a pasted link into something the speaker can fetch. A direct audio
// URL plays as-is, a SoundCloud link is resolved here, and anything else goes
// to yt-dlp when it is installed. A SoundCloud track that only offers HLS, as
// most do now, is converted on this Mac by ffmpeg and served to the speaker.

struct TrackInfo: Sendable {
    var title = ""
    var artist = ""
    var image = ""
    var duration = 0.0  // seconds; 0 when unknown
    var streamURL = ""  // what the speaker fetches
    var hls: String?  // or, when it cannot fetch anything, a playlist to convert here
}

enum LinkError: LocalizedError, Equatable {
    case notATrack, noStream, needsFFmpeg

    var errorDescription: String? {
        switch self {
        case .notATrack: "That is a set/playlist; only single tracks can be played for now"
        case .noStream: "SoundCloud offers no stream of that kind for this track"
        case .needsFFmpeg:
            "This track is only offered as HLS, which the speaker cannot play by itself: "
                + "install ffmpeg (brew install ffmpeg) so this Mac can convert it"
        }
    }
}

enum Resolver {
    /// Plain http(s) audio, which the firmware fetches without help.
    static func directlyPlayable(_ link: String) -> Bool {
        guard let url = URL(string: link), ["http", "https"].contains(url.scheme?.lowercased()) else { return false }
        return ["mp3", "aac", "m4a", "flac", "wav", "ogg"].contains(url.pathExtension.lowercased())
    }

    static func resolve(_ link: String, soundcloud: SoundCloud) async throws -> TrackInfo {
        if directlyPlayable(link) {
            let name = URL(string: link).map(\.lastPathComponent).flatMap { $0.isEmpty ? nil : $0 } ?? link
            return TrackInfo(title: name, streamURL: link)
        }
        guard SoundCloud.owns(link) else { return try await ytdlp(link) }
        do {
            return try await fromSoundCloud(link, soundcloud)
        } catch LinkError.notATrack {
            // A playlist is a playlist however it is resolved.
            throw LinkError.notATrack
        } catch let refused {
            // yt-dlp gets a turn, but its "not installed" would only hide the
            // reason SoundCloud said no.
            do { return try await ytdlp(link) } catch {
                switch refused {
                case LinkError.needsFFmpeg: throw refused
                case LinkError.noStream:
                    throw Failure("This track is only offered encrypted, which cannot be played here")
                default: throw Failure("Could not resolve the link: \(refused.localizedDescription)")
                }
            }
        }
    }

    private static func fromSoundCloud(_ link: String, _ soundcloud: SoundCloud) async throws -> TrackInfo {
        let track = try await soundcloud.resolve(link)
        var info = TrackInfo(title: track.title, artist: track.artist, image: track.artwork, duration: track.duration)
        do {
            info.streamURL = try await soundcloud.stream(track, over: "progressive")
            return info
        } catch LinkError.noStream {
            // No MP3 to hand over: most tracks are HLS only now.
            guard let playlist = try? await soundcloud.stream(track, over: "hls") else { throw LinkError.noStream }
            guard Tools.find("ffmpeg") != nil else { throw LinkError.needsFFmpeg }
            info.hls = playlist
            return info
        }
    }

    /// yt-dlp for every other site, preferring a progressive http format the
    /// firmware can fetch on its own.
    static func ytdlp(_ link: String) async throws -> TrackInfo {
        let override = ProcessInfo.processInfo.environment["HEOS_UI_YTDLP"].map { URL(filePath: $0) }
        guard let binary = override ?? Tools.find("yt-dlp") else {
            throw Failure("yt-dlp is not installed, so this link cannot be resolved")
        }
        let (status, output, errors) = try await Tools.run(
            binary,
            [
                "--no-download", "--no-warnings", "--no-playlist",
                "-f", "http_mp3*/http*/bestaudio[protocol^=http]/best[protocol^=http]",
                "-J", "--", link,  // "--": a link starting with a dash is still a link
            ])
        guard status == 0 else {
            let reason = String(decoding: errors, as: UTF8.self).split(separator: "\n").first.map(String.init) ?? ""
            throw Failure("Could not resolve the link: \(reason.isEmpty ? "yt-dlp failed" : reason)")
        }
        struct Answer: Decodable {
            var title: String?, uploader: String?, artist: String?, thumbnail: String?
            var duration: Double?, url: String?, `protocol`: String?, _type: String?
        }
        guard let answer = try? JSONDecoder().decode(Answer.self, from: output) else {
            throw Failure("Could not read what yt-dlp resolved")
        }
        if answer._type == "playlist" { throw LinkError.notATrack }
        guard let url = answer.url, answer.protocol?.hasPrefix("http") == true else {
            throw Failure(
                "This source only offers a stream the speaker cannot fetch directly (\(answer.protocol ?? "none"))")
        }
        return TrackInfo(
            title: answer.title ?? link, artist: answer.artist ?? answer.uploader ?? "",
            image: answer.thumbnail ?? "", duration: answer.duration ?? 0, streamURL: url)
    }
}

enum Tools {
    /// An app opened from Finder gets a bare PATH, so Homebrew's places are
    /// searched as well.
    static let path =
        (ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin")
        + ":/opt/homebrew/bin:/usr/local/bin"

    static func find(_ name: String) -> URL? {
        path.split(separator: ":").map { URL(filePath: String($0)).appending(path: name) }
            .first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    static func run(_ binary: URL, _ arguments: [String]) async throws -> (Int32, Data, Data) {
        try await Task.detached {
            let process = Process()
            process.executableURL = binary
            process.arguments = arguments
            process.environment = ProcessInfo.processInfo.environment.merging(["PATH": path]) { $1 }
            let output = Pipe()
            let errors = Pipe()
            process.standardOutput = output
            process.standardError = errors
            try process.run()
            // ponytail: stdout drains first; stderr past 64 KiB would stall it, which yt-dlp never writes.
            let out = output.fileHandleForReading.readDataToEndOfFile()
            let err = errors.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return (process.terminationStatus, out, err)
        }.value
    }
}

// MARK: - SoundCloud

/// Enough of the API SoundCloud's own web player uses to resolve a link and
/// find a stream. It wants a client_id compiled into the player's JavaScript,
/// which rotates every few weeks: it is cached, and re-read once refused.
actor SoundCloud {
    struct Track: Sendable {
        let title: String
        let artist: String
        let artwork: String
        let duration: Double
        let transcodings: [Transcoding]
    }

    struct Transcoding: Decodable, Sendable {
        struct Format: Decodable, Sendable { let `protocol`: String? }
        let url: String
        let snipped: Bool?
        let format: Format?
    }

    private static let api = "https://api-v2.soundcloud.com"
    // The private API answers a browser; these are the web player's requests.
    private static let userAgent =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) "
        + "AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0 Safari/537.36"
    private let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 20
        return URLSession(configuration: configuration)
    }()
    private var clientID: String?
    private let idFile = Config.url("soundcloud_client_id")

    static func owns(_ link: String) -> Bool {
        guard let host = URL(string: link)?.host?.lowercased() else { return false }
        return host == "soundcloud.com" || host.hasSuffix(".soundcloud.com")
    }

    func resolve(_ link: String) async throws -> Track {
        struct Answer: Decodable {
            struct User: Decodable { let username: String? }
            struct Publisher: Decodable { let artist: String? }
            struct Media: Decodable { let transcodings: [Transcoding]? }
            let kind: String?, id: Int?, title: String?, duration: Int?, fullDuration: Int?, artworkUrl: String?
            let user: User?, publisherMetadata: Publisher?, media: Media?
        }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let answer = try decoder.decode(Answer.self, from: try await get(Self.api + "/resolve", ["url": link]))
        guard answer.kind == "track", answer.id != nil else { throw LinkError.notATrack }
        // A preview shortens duration; full_duration keeps the real length.
        let milliseconds = max(answer.fullDuration ?? 0, answer.duration ?? 0)
        let artist = answer.publisherMetadata?.artist.flatMap { $0.isEmpty ? nil : $0 } ?? answer.user?.username ?? ""
        return Track(
            title: answer.title ?? link, artist: artist,
            artwork: (answer.artworkUrl ?? "").replacingOccurrences(of: "-large.", with: "-t500x500."),
            duration: Double(milliseconds) / 1000, transcodings: answer.media?.transcodings ?? [])
    }

    /// Where the stream over protocol ("progressive" or "hls") lives, a full
    /// track preferred over a snippet. An encrypted one never matches.
    func stream(_ track: Track, over wanted: String) async throws -> String {
        let matching = track.transcodings.filter { $0.format?.protocol == wanted }
        guard let chosen = matching.first(where: { $0.snipped != true }) ?? matching.first else {
            throw LinkError.noStream
        }
        struct Answer: Decodable { let url: String? }
        guard let url = try JSONDecoder().decode(Answer.self, from: try await get(chosen.url, [:])).url, !url.isEmpty
        else {
            throw LinkError.noStream
        }
        return url
    }

    /// One API call. A refused client_id is the one failure worth retrying.
    private func get(_ endpoint: String, _ query: [String: String]) async throws -> Data {
        for attempt in 0..<2 {
            let id = try await currentID()
            guard var components = URLComponents(string: endpoint) else { throw Failure("SoundCloud: bad address") }
            let items =
                (components.queryItems ?? [])
                + query.merging(["client_id": id]) { $1 }.map { URLQueryItem(name: $0, value: $1) }
            components.percentEncodedQuery = items.map { "\(Self.form($0.name))=\(Self.form($0.value ?? ""))" }.joined(
                separator: "&")
            var request = URLRequest(url: components.url!)
            request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            let (data, response) = try await session.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            switch status {
            case 200: return data
            case 401, 403:
                forget(id)
                if attempt == 0 { continue }
                throw Failure("SoundCloud refused the client_id (HTTP \(status))")
            default:
                throw Failure("SoundCloud: HTTP \(status) from \(endpoint.split(separator: "?")[0])")
            }
        }
        throw Failure("SoundCloud refused the client_id")
    }

    private static func form(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(.init(charactersIn: "-._~"))) ?? value
    }

    private func currentID() async throws -> String {
        if let clientID { return clientID }
        let stored = ((try? String(contentsOf: idFile, encoding: .utf8)) ?? "").trimmingCharacters(
            in: .whitespacesAndNewlines)
        if stored.count == 32, stored.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) {
            clientID = stored
            return stored
        }
        let found = try await scrape()
        clientID = found
        try? Config.write(Data((found + "\n").utf8), to: idFile)
        return found
    }

    private func forget(_ id: String) {
        guard clientID == id else { return }
        clientID = nil
        try? FileManager.default.removeItem(at: idFile)
    }

    /// The id out of the player's bundles, four at a time from the last: it
    /// sits in one of the last ones far more often than the first.
    private func scrape() async throws -> String {
        guard let home = await plain("https://soundcloud.com/") else {
            throw Failure("SoundCloud: could not read the home page")
        }
        let assets = matches(#"https://[a-z0-9\-]+\.sndcdn\.com/assets/[^"'\s]+\.js"#, home)
        guard !assets.isEmpty else { throw Failure("SoundCloud: the home page listed no player bundles") }
        for batch in stride(from: assets.count, to: 0, by: -4).map({ assets[max($0 - 4, 0)..<$0] }) {
            let found = await withTaskGroup(of: String?.self) { group in
                for asset in batch {
                    group.addTask {
                        await self.plain(asset).flatMap { match(#"client_id["'\s:=]{1,4}([A-Za-z0-9]{32})"#, $0) }
                    }
                }
                for await id in group where id != nil {
                    group.cancelAll()
                    return id
                }
                return nil
            }
            if let found { return found }
        }
        throw Failure("SoundCloud: no client_id in any player bundle")
    }

    private func plain(_ address: String) async -> String? {
        guard let url = URL(string: address) else { return nil }
        var request = URLRequest(url: url)
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await session.data(for: request),
            (response as? HTTPURLResponse)?.statusCode == 200
        else { return nil }
        return String(decoding: data, as: UTF8.self)
    }
}

// MARK: - HLS, converted here

/// The speaker will not follow an HLS playlist, so ffmpeg turns it into a
/// constant-bitrate MP3, about fifteen times faster than it plays, and the
/// speaker reads the file from here while it is still being written. CBR makes
/// the size known before the first byte exists: the speaker sees an ordinary
/// file, with a length and byte ranges for seeking.
final class StreamServer: @unchecked Sendable {
    /// Not listening until the first conversion; from then on, one listener,
    /// which every caller waits on while it starts.
    private enum Listening {
        case idle
        case listening(Task<NWListener, Error>)
    }

    private let lock = NSLock()
    private var listening = Listening.idle
    /// By the click that started each: the one playing, and any newer one on
    /// its way to the speaker. One is stopped once a later click plays, or
    /// when its own click fails.
    private var conversions: [Int: Conversion] = [:]

    /// 192 kbit/s. Without ID3 or Xing headers a CBR stream is nothing but frames.
    static let bytesPerSecond = 192_000 / 8

    /// The port the speaker reaches this Mac on, listening on first use.
    func port() async throws -> UInt16 {
        let starting: Task<NWListener, Error> = lock.withLock {
            if case .listening(let task) = listening { return task }
            let serve: @Sendable (NWConnection) -> Void = { [weak self] in self?.serve($0) }
            let task = Task { try await Self.listen(serve) }
            listening = .listening(task)
            return task
        }
        do {
            return try await starting.value.port?.rawValue ?? 0
        } catch {
            lock.withLock { listening = .idle }  // the next conversion tries again
            throw error
        }
    }

    private static func listen(_ serve: @escaping @Sendable (NWConnection) -> Void) async throws -> NWListener {
        let listener = try NWListener(using: .tcp)
        listener.newConnectionHandler = serve
        let once = Once()
        try await withCheckedThrowingContinuation { (ready: CheckedContinuation<Void, Error>) in
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready: once { ready.resume() }
                case .failed(let error): once { ready.resume(throwing: error) }
                default: break
                }
            }
            listener.start(queue: .global())
        }
        return listener
    }

    /// Starts converting playlist and returns the id it is served under. What
    /// plays meanwhile keeps its own conversion until this one plays.
    func begin(playlist: String, duration: Double, click: Int) throws -> String {
        guard duration > 0 else { throw Failure("This track has no known length, which converting it needs") }
        guard let ffmpeg = Tools.find("ffmpeg") else { throw LinkError.needsFFmpeg }
        let id = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let file = FileManager.default.temporaryDirectory.appending(path: "heosx-\(id).mp3")
        let process = Process()
        process.executableURL = ffmpeg
        process.arguments = [
            "-nostdin", "-loglevel", "error", "-i", playlist, "-vn", "-map_metadata", "-1",
            "-c:a", "libmp3lame", "-b:a", "192k",
            // Bare frames: a header would throw the size off, and an empty
            // length field in one can stop a hardware player.
            "-id3v2_version", "0", "-write_id3v1", "0", "-write_xing", "0",
            "-f", "mp3", "-y", file.path,
        ]
        let conversion = Conversion(
            id: id, file: file, size: Int(duration * Double(Self.bytesPerSecond)), process: process)
        process.terminationHandler = { conversion.finish(failed: $0.terminationStatus != 0) }
        // The speaker asks for it before ffmpeg is done probing the playlist,
        // a second or more: it must find a file, empty for now, to wait on.
        FileManager.default.createFile(atPath: file.path, contents: nil)
        try process.run()
        lock.withLock { conversions[click] = conversion }
        return id
    }

    /// The click plays: conversions for earlier ones are over.
    func settle(on click: Int) {
        stop { $0 < click }
    }

    /// The click failed: its conversion has no one to serve.
    func stop(click: Int) {
        stop { $0 == click }
    }

    func stop() {
        stop { _ in true }
    }

    private func stop(_ which: (Int) -> Bool) {
        let over = lock.withLock {
            let over = conversions.filter { which($0.key) }
            for click in over.keys { conversions[click] = nil }
            return over.values
        }
        for conversion in over { conversion.stop() }
    }

    private func conversion(_ path: String) -> Conversion? {
        lock.withLock { conversions.values.first { path == "/stream/\($0.id).mp3" } }
    }

    // A minimal HTTP/1.1 server: one GET or HEAD per connection, one byte range.
    private func serve(_ connection: NWConnection) {
        connection.start(queue: .global())
        Task {
            defer { connection.cancel() }
            guard let head = await Self.head(connection) else { return }
            let lines = head.components(separatedBy: "\r\n")
            let request = lines[0].split(separator: " ").map(String.init)
            var headers: [String: String] = [:]
            for line in lines.dropFirst() {
                guard let colon = line.firstIndex(of: ":") else { continue }
                headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(
                    in: .whitespaces)
            }
            guard request.count >= 2, ["GET", "HEAD"].contains(request[0]), let conversion = conversion(request[1])
            else {
                _ = await Self.send(
                    connection, Data("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8))
                return
            }
            guard let (range, partial) = Self.byteRange(headers["range"], size: conversion.size) else {
                _ = await Self.send(
                    connection,
                    Data(
                        "HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */\(conversion.size)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                            .utf8))
                return
            }
            var response = partial ? "HTTP/1.1 206 Partial Content\r\n" : "HTTP/1.1 200 OK\r\n"
            response +=
                "Content-Type: audio/mpeg\r\nAccept-Ranges: bytes\r\nContent-Length: \(range.count)\r\nConnection: close\r\n"
            if partial {
                response += "Content-Range: bytes \(range.lowerBound)-\(range.upperBound - 1)/\(conversion.size)\r\n"
            }
            guard await Self.send(connection, Data((response + "\r\n").utf8)), request[0] == "GET",
                let reader = try? FileHandle(forReadingFrom: conversion.file)
            else { return }
            defer { try? reader.close() }

            var position = range.lowerBound
            while position < range.upperBound {
                // The phase before the size: once finished, what is written is all there will be.
                let phase = conversion.phase
                let written = conversion.written
                let chunk: Data
                if position < written {
                    try? reader.seek(toOffset: UInt64(position))
                    guard
                        let read = try? reader.read(
                            upToCount: min(1 << 16, written - position, range.upperBound - position)),
                        !read.isEmpty
                    else { return }
                    chunk = read
                } else {
                    switch phase {
                    case .failed:
                        return  // hours of silence would read as a silent speaker; a cut connection stops it
                    case .finished:
                        // ffmpeg came up short of the promised size: zeros, which decoders skip.
                        chunk = Data(count: min(1 << 16, range.upperBound - position))
                    case .converting:
                        // ponytail: polls for ffmpeg output every 50 ms; it runs 15x real time, so rarely waits.
                        try? await Task.sleep(for: .milliseconds(50))
                        continue
                    }
                }
                guard await Self.send(connection, chunk) else { return }
                position += chunk.count
            }
        }
    }

    /// The requested bytes and whether that is a range, or nil when it cannot
    /// be satisfied. Only the first range of a list is served.
    static func byteRange(_ header: String?, size: Int) -> (Range<Int>, Bool)? {
        guard let header, header.hasPrefix("bytes=") else { return (0..<size, false) }
        let first = header.dropFirst(6).split(separator: ",").first ?? ""
        let bounds = first.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard bounds.count == 2 else { return nil }
        if bounds[0].isEmpty {
            guard let suffix = Int(bounds[1]), suffix > 0 else { return nil }
            return (max(size - suffix, 0)..<size, true)
        }
        guard let start = Int(bounds[0]), start < size else { return nil }
        let end = bounds[1].isEmpty ? size - 1 : min(Int(bounds[1]) ?? -1, size - 1)
        guard end >= start else { return nil }
        return (start..<(end + 1), true)
    }

    private static func head(_ connection: NWConnection) async -> String? {
        var data = Data()
        while data.count < 16_384 {
            let chunk: Data? = await withCheckedContinuation { done in
                connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, complete, error in
                    done.resume(returning: error != nil || (complete && data == nil) ? nil : data ?? Data())
                }
            }
            guard let chunk else { return nil }
            data.append(chunk)
            if let end = data.range(of: Data("\r\n\r\n".utf8)) {
                return String(decoding: data[..<end.lowerBound], as: UTF8.self)
            }
        }
        return nil
    }

    private static func send(_ connection: NWConnection, _ data: Data) async -> Bool {
        await withCheckedContinuation { done in
            connection.send(content: data, completion: .contentProcessed { done.resume(returning: $0 == nil) })
        }
    }
}

/// One conversion: the file ffmpeg writes, and how far ffmpeg got.
final class Conversion: @unchecked Sendable {
    /// Writing, then done for good one way or the other. Stopping it counts
    /// as failing: whoever still reads must not get padding for it.
    enum Phase: Equatable { case converting, finished, failed }

    let id: String
    let file: URL
    /// What the speaker is told: the duration at the bitrate.
    let size: Int
    private let process: Process
    private let lock = NSLock()
    private var current = Phase.converting

    init(id: String, file: URL, size: Int, process: Process) {
        self.id = id
        self.file = file
        self.size = size
        self.process = process
    }

    var phase: Phase { lock.withLock { current } }
    var written: Int { (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int) ?? 0 }

    /// The first ending sticks: ffmpeg exiting after a stop is still a stop.
    func finish(failed: Bool) {
        lock.withLock {
            guard current == .converting else { return }
            current = failed ? .failed : .finished
        }
    }

    func stop() {
        finish(failed: true)
        if process.isRunning { process.terminate() }
        try? FileManager.default.removeItem(at: file)
    }
}
