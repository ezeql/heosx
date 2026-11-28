import Foundation
import Observation

struct NowPlaying: Equatable, Sendable {
    var song = "", artist = "", album = "", image = "", mediaID = ""
    var sourceID: Int?
    /// Milliseconds, as HEOS reports them; positionAt is when.
    var position = 0
    var positionAt: Date?
    var duration = 0

    init() {}

    init(_ data: [String: Any]) {
        song = data.str("song")
        artist = data.str("artist")
        album = data.str("album")
        image = data.str("image_url")
        mediaID = data.str("mid")
        sourceID = data.int("sid")
    }
}

struct Player: Identifiable, Equatable, Sendable {
    let id: Int
    var name: String
    var model: String
    var ip: String
    var state = "unknown"
    var volume = 0
    var muted = false
    var now = NowPlaying()
    var playing: Bool { state == "play" }
}

struct SpeakerGroup: Identifiable, Equatable, Sendable {
    let id: Int  // always the leader's pid
    var name: String
    var leader: Int
    var members: [Int]
    var volume = 0
    var muted = false
}

struct Source: Identifiable, Equatable, Sendable {
    let id: Int
    var name: String
    var available: Bool
    var account: String
}

/// Where the music plays. A group plays through its leader's pid: there is no
/// group/play_stream, and the group behaves as a single zone.
struct Target: Equatable {
    var playerID: Int
    var label: String
    var groupID: Int?
    var memberNames: [String] = []
    var isGroup: Bool { groupID != nil }
    var description: String {
        isGroup && !memberNames.isEmpty ? "\(label) (\(memberNames.joined(separator: ", ")))" : label
    }
}

enum Targets {
    /// The speaker picked, or with none picked the biggest group (what most
    /// people want for multiroom), or else the only speaker there is.
    static func resolve(_ players: [Player], _ groups: [SpeakerGroup], pinned: Int?) throws -> Target {
        guard !players.isEmpty else { throw Failure("The HEOS system reported no speakers") }
        if let pinned {
            guard let player = players.first(where: { $0.id == pinned }) else {
                throw Failure("The speaker you picked is gone. Pick another one under Speakers.")
            }
            return Target(playerID: player.id, label: player.name)
        }
        if let group = groups.max(by: { $0.members.count < $1.members.count }) {
            let names = ([group.leader] + group.members).compactMap { id in players.first { $0.id == id }?.name }
            return Target(playerID: group.leader, label: group.name, groupID: group.id, memberNames: names)
        }
        if players.count == 1 { return Target(playerID: players[0].id, label: players[0].name) }
        throw Failure("There are several speakers and none are grouped. Pick one under Speakers.")
    }

    /// Whose playback to show: the target's, or with none the speaker that is
    /// playing, or the first by name.
    static func shown(_ players: [Player], _ target: Target?) -> Player? {
        if let target, let player = players.first(where: { $0.id == target.playerID }) { return player }
        let playing = players.filter(\.playing)
        return (playing.isEmpty ? players : playing).min { $0.name < $1.name }
    }

    /// The renderer that knows what shown plays: its group leader's.
    static func renderer(for shown: Player, _ players: [Player], _ groups: [SpeakerGroup]) -> Player {
        guard let group = groups.first(where: { $0.leader == shown.id || $0.members.contains(shown.id) }),
            let leader = players.first(where: { $0.id == group.leader })
        else { return shown }
        return leader
    }
}

/// Times what this app started, for URL streams the firmware cannot time,
/// discounting pauses. A position the speaker confirms replaces the estimate.
struct PlaybackClock {
    var duration: Double  // seconds; 0 when unknown
    var started = Date()
    var pausedSince: Date?
    var pausedTotal: TimeInterval = 0

    mutating func sync(playing: Bool, at now: Date = Date()) {
        if playing, let since = pausedSince {
            pausedTotal += now.timeIntervalSince(since)
            pausedSince = nil
        } else if !playing, pausedSince == nil {
            pausedSince = now
        }
    }

    mutating func anchor(_ position: Double, at now: Date = Date()) {
        started = now.addingTimeInterval(-position)
        pausedTotal = 0
        if pausedSince != nil { pausedSince = now }
    }

    func position(at now: Date = Date()) -> Double {
        let paused = pausedTotal + (pausedSince.map { now.timeIntervalSince($0) } ?? 0)
        let elapsed = max(now.timeIntervalSince(started) - paused, 0)
        return duration > 0 ? min(elapsed, duration) : elapsed
    }
}

/// How the playing track is encoded, badged the way the TIDAL app does it.
struct Quality: Equatable {
    var badge: String
    var detail: String

    /// TIDAL's tiers: MAX is lossless above CD quality, HIGH lossless at CD
    /// quality, LOW lossy. Nil when the speaker said nothing.
    static func describe(_ track: UPnP.Track, tidal: Bool) -> Quality? {
        let format = track.format.uppercased()
        var parts: [String] = []
        if !format.isEmpty { parts.append(format) }
        if track.bits > 0 { parts.append("\(track.bits)-bit") }
        if track.rate > 0 {
            let khz = Double(track.rate) / 1000
            parts.append((khz == khz.rounded() ? String(Int(khz)) : String(khz)) + " kHz")
        }
        guard !parts.isEmpty else { return nil }
        let lossless = ["FLAC", "ALAC", "WAV", "AIFF", "PCM", "LPCM", "DSD"].contains(format)
        let hiRes = track.bits > 16 || track.rate > 48000
        let badge =
            switch (format.isEmpty, tidal, lossless, hiRes) {
            case (true, _, _, _): ""  // without the codec the numbers say nothing about loss
            case (_, true, true, true): "MAX"
            case (_, true, true, false): "HIGH"
            case (_, true, false, _): "LOW"
            case (_, false, true, true): "Hi-Res"
            case (_, false, true, false): "Lossless"
            default: ""
            }
        return Quality(badge: badge, detail: parts.joined(separator: " · "))
    }
}

@MainActor @Observable
final class AppModel {
    enum Status: Equatable {
        case idle, searching
        case connecting(String)
        case connected, reconnecting
        case failed(String)
    }

    var status = Status.idle
    private(set) var heos: HEOS?
    var players: [Player] = []
    var groups: [SpeakerGroup] = []
    var username: String?
    var sources: [Source] = []
    /// The speaker the controls act on; nil works it out from the grouping.
    var pinned: Int?
    var quality: Quality?
    var hits: [Hit] = []
    var searchErrors: [String] = []
    var searching = false
    var openPlaylist: String?
    var flash: (text: String, error: Bool, id: UUID)?

    let library = Library()
    let streams = StreamServer()
    private let soundcloud = SoundCloud()
    private let searches = SearchCache()
    private var events: Task<Void, Never>?
    private var ticker: Task<Void, Never>?
    private var searchSequence = 0

    // What this app started. The firmware reports a URL as "Url Stream" in
    // every field, so this is the only place its real title exists.
    private var clock: PlaybackClock?
    private var known = (title: "", artist: "", image: "")
    private var qualityKey = ""
    private var qualityAt = Date.distantPast
    private var qualityBusy = false

    // MARK: derived state

    var target: Target? { try? Targets.resolve(players, groups, pinned: pinned) }
    var shown: Player? { Targets.shown(players, target) }
    /// The speaker the app talks through.
    var via: Int? { players.first { $0.ip == heos?.host }?.id }

    var display: (title: String, artist: String, image: URL?) {
        guard let now = shown?.now else { return ("Nothing playing", "", nil) }
        // A URL stream repeats one literal in every field.
        let isURLStream = Set([now.song, now.artist, now.album].filter { !$0.isEmpty }).count == 1 && !now.song.isEmpty
        let title = isURLStream && !known.title.isEmpty ? known.title : now.song
        let artist = isURLStream ? known.artist : now.artist
        let image = !now.image.isEmpty ? now.image : (isURLStream ? known.image : "")
        return (title.isEmpty ? "Nothing playing" : title, artist, URL(string: image))
    }

    /// Seconds in and the length, from HEOS when it reports one, else from our
    /// clock (an estimate).
    func progress(at date: Date) -> (position: Double, duration: Double?, estimated: Bool)? {
        guard let shown else { return nil }
        let now = shown.now
        if now.duration > 0 {
            var position = Double(now.position) / 1000
            if shown.playing, let at = now.positionAt { position += date.timeIntervalSince(at) }
            let duration = Double(now.duration) / 1000
            return (min(position, duration), duration, false)
        }
        guard let clock else { return nil }
        return (clock.position(at: date), clock.duration > 0 ? clock.duration : nil, true)
    }

    /// The level the master slider shows: the group's own when it is a group.
    var master: (volume: Int, muted: Bool)? {
        guard let target else { return nil }
        if let gid = target.groupID, let group = groups.first(where: { $0.id == gid }) {
            return (group.volume, group.muted)
        }
        return players.first { $0.id == target.playerID }.map { ($0.volume, $0.muted) }
    }

    // MARK: connecting

    func start(host: String? = nil) async {
        if ticker == nil {
            ticker = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(1))
                    await self?.tick()
                }
            }
        }
        status = .searching
        do {
            var chosen = host ?? ""
            if chosen.isEmpty { chosen = try await Discovery.resolve() }
            status = .connecting(chosen)
            try await connect(chosen)
        } catch {
            status = .failed(error.localizedDescription)
        }
    }

    private func connect(_ host: String) async throws {
        let next = HEOS(host: host)
        try await next.connect()
        events?.cancel()
        if let previous = heos { Task { await previous.close() } }
        heos = next
        events = Task { [weak self] in
            for await event in next.events { await self?.handle(event) }
        }
    }

    /// Moves to another device of the same system: each keeps its own HEOS
    /// sign-in. Remembered for the next start.
    func talk(through playerID: Int) async {
        guard let player = players.first(where: { $0.id == playerID }), player.ip != heos?.host else { return }
        await run("Talking through \(player.name)") {
            do { try await connect(player.ip) } catch {
                throw Failure("Could not connect to \(player.ip): \(error.localizedDescription)")
            }
            Discovery.remember(player.ip)
        }
    }

    private func client() throws -> HEOS {
        guard let heos else { throw HEOSError.notConnected }
        return heos
    }

    // MARK: events

    private func handle(_ event: HEOS.Event) async {
        switch event {
        case .connected:
            status = .connected
            await reload()
        case .disconnected:
            status = .reconnecting
        case .message(let message):
            await apply(message)
        }
    }

    private func reload() async {
        do {
            _ = try await client().command("system/register_for_change_events", ["enable": "on"])
            if let account = try? await client().command("system/check_account") {
                username = account.params["signed_in"] != nil ? account.params["un"] : nil
            }
            try await loadPlayers()
            try await loadGroups()
        } catch {
            show(error.localizedDescription, error: true)
        }
    }

    private func loadPlayers() async throws {
        let heos = try client()
        var fresh: [Player] = []
        for data in try await heos.command("player/get_players").list {
            guard let id = data.int("pid") else { continue }
            let pid = ["pid": "\(id)"]
            var player = Player(id: id, name: data.str("name"), model: data.str("model"), ip: data.str("ip"))
            player.state = try await heos.command("player/get_play_state", pid).params["state"] ?? "unknown"
            player.now = NowPlaying(try await heos.command("player/get_now_playing_media", pid).object)
            player.volume = try await heos.command("player/get_volume", pid).int("level") ?? 0
            player.muted = try await heos.command("player/get_mute", pid).params["state"] == "on"
            fresh.append(player)
        }
        players = fresh.sorted { $0.name < $1.name }
    }

    private func loadGroups() async throws {
        let heos = try client()
        var fresh: [SpeakerGroup] = []
        for data in try await heos.command("group/get_groups").list {
            guard let gid = data.int("gid") else { continue }
            var leader: Int?
            var members: [Int] = []
            for case let member as [String: Any] in data["players"] as? [Any] ?? [] {
                guard let pid = member.int("pid") else { continue }
                if member.str("role") == "leader" { leader = pid } else { members.append(pid) }
            }
            guard let leader else { continue }
            var group = SpeakerGroup(id: gid, name: data.str("name"), leader: leader, members: members)
            group.volume = try await heos.command("group/get_volume", ["gid": "\(gid)"]).int("level") ?? 0
            group.muted = try await heos.command("group/get_mute", ["gid": "\(gid)"]).params["state"] == "on"
            fresh.append(group)
        }
        groups = fresh.sorted { $0.name < $1.name }
    }

    private func apply(_ message: HEOSMessage) async {
        let pid = message.int("pid")
        let index = players.firstIndex { $0.id == pid }
        switch message.command {
        case "event/player_state_changed":
            guard let index, let state = message.params["state"] else { return }
            players[index].state = state
            if state == "play" { players[index].now.positionAt = nil }
        case "event/player_now_playing_changed":
            // The event carries no data: ask for it.
            guard let pid, let reply = try? await client().command("player/get_now_playing_media", ["pid": "\(pid)"]),
                let index = players.firstIndex(where: { $0.id == pid })
            else { return }
            players[index].now = NowPlaying(reply.object)
        case "event/player_now_playing_progress":
            guard let index, let position = message.int("cur_pos"), let duration = message.int("duration") else {
                return
            }
            players[index].now.position = position
            players[index].now.positionAt = Date()
            players[index].now.duration = duration
        case "event/player_volume_changed":
            guard let index, let level = message.int("level") else { return }
            players[index].volume = level
            players[index].muted = message.params["mute"] == "on"
        case "event/group_volume_changed":
            guard let gid = message.int("gid"), let index = groups.firstIndex(where: { $0.id == gid }),
                let level = message.int("level")
            else { return }
            groups[index].volume = level
            groups[index].muted = message.params["mute"] == "on"
        case "event/players_changed":
            try? await loadPlayers()
        case "event/groups_changed":
            try? await loadGroups()
        case "event/user_changed":
            username = message.params["signed_in"] != nil ? message.params["un"] : nil
        default:
            break
        }
    }

    /// Once a second: pauses stop our clock, and a new track gets its quality.
    private func tick() async {
        clock?.sync(playing: players.contains(where: \.playing))
        guard let shown, !qualityBusy else { return }
        let renderer = Targets.renderer(for: shown, players, groups)
        let media = shown.now
        guard !renderer.ip.isEmpty, !media.song.isEmpty else {
            quality = nil
            return
        }
        let key = "\(renderer.ip)|\(media.mediaID)|\(media.song)"
        // A renderer that has not caught up with a new track is asked again.
        if key == qualityKey && (quality != nil || Date().timeIntervalSince(qualityAt) < 5) { return }
        if key != qualityKey { quality = nil }
        qualityBusy = true
        defer { qualityBusy = false }
        let track = await UPnP.nowPlaying(renderer.ip, timeout: 1)
        qualityKey = key
        qualityAt = Date()
        // The title has to match, or a track change could keep the last one's quality.
        quality = track.flatMap { $0.title == media.song ? Quality.describe($0, tidal: media.sourceID == 10) : nil }
        // Progress events only come while playing: a paused track's position is the renderer's.
        if let track, track.title == media.song, track.duration > 0,
            let index = players.firstIndex(where: { $0.id == shown.id }),
            players[index].now.song == media.song, players[index].now.duration == 0
        {
            players[index].now.duration = Int(track.duration * 1000)
            players[index].now.position = Int(track.position * 1000)
            players[index].now.positionAt = Date()
        }
    }

    // MARK: actions

    func show(_ text: String, error: Bool = false) {
        flash = (text, error, UUID())
    }

    private func run(_ done: String? = nil, _ body: () async throws -> Void) async {
        do {
            try await body()
            if let done { show(done) }
        } catch {
            show(error.localizedDescription, error: true)
        }
    }

    private func requireTarget() throws -> Target { try Targets.resolve(players, groups, pinned: pinned) }

    func play(link raw: String) async {
        await run { try await play(link: raw, note: nil) }
    }

    private func play(link raw: String, note: String?) async throws {
        let link = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !link.isEmpty else { throw Failure("A link is required") }
        let target = try requireTarget()
        let info = try await Resolver.resolve(link, soundcloud: soundcloud)
        var stream = info.streamURL
        if let playlist = info.hls {
            guard let ip = players.first(where: { $0.id == target.playerID })?.ip, !ip.isEmpty else {
                throw Failure("Unknown speaker address")
            }
            // The address first: a conversion nobody can reach would spin ffmpeg for nothing.
            let local = try Net.localIP(toward: ip)
            let port = try await streams.port()
            stream =
                "http://\(local):\(port)/stream/\(try streams.begin(playlist: playlist, duration: info.duration)).mp3"
        } else {
            streams.stop()
        }
        do {
            _ = try await client().command("browse/play_stream", ["pid": "\(target.playerID)", "url": stream])
        } catch {
            throw Failure("The speaker would not play it: \(error.localizedDescription)")
        }
        clock = PlaybackClock(duration: info.duration)
        known = (info.title, info.artist, info.image)
        show(
            note
                ?? (info.hls == nil
                    ? "Playing on \(target.description)"
                    : "Converted from HLS here: keep this Mac on while it plays"))
    }

    func play(_ hit: Hit) async {
        await run("Playing \(hit.title)") {
            let target = try requireTarget()
            do {
                // An empty container is what the speaker takes for a single track; aid 1 plays it now.
                _ = try await client().command(
                    "browse/add_to_queue",
                    [
                        "pid": "\(target.playerID)", "sid": "\(hit.source)", "cid": "", "mid": hit.mid, "aid": "1",
                    ])
            } catch let error as HEOSError where error.isAuthentication {
                throw Failure("The speaker this app talks to is signed out of HEOS or TIDAL: sign in under Account")
            } catch {
                throw Failure("The speaker would not play it: \(error.localizedDescription)")
            }
            // The speaker reports this one itself; what we started before is over.
            streams.stop()
            clock = nil
            known = ("", "", "")
        }
    }

    enum Transport: String { case play, pause, stop, next, previous }

    func transport(_ action: Transport) async {
        await run {
            let pid = ["pid": "\(try requireTarget().playerID)"]
            switch action {
            case .play, .pause, .stop:
                _ = try await client().command("player/set_play_state", pid.merging(["state": action.rawValue]) { $1 })
            case .next: _ = try await client().command("player/play_next", pid)
            case .previous: _ = try await client().command("player/play_previous", pid)
            }
        }
    }

    /// One speaker's volume, or with none named the target's: on a group that
    /// keeps the balance between its speakers.
    func setVolume(_ level: Int, player: Int? = nil) async {
        let level = min(max(level, 0), 100)
        await run {
            let target = try requireTarget()
            if player == nil, let gid = target.groupID {
                _ = try await client().command("group/set_volume", ["gid": "\(gid)", "level": "\(level)"])
                if let i = groups.firstIndex(where: { $0.id == gid }) { groups[i].volume = level }
            } else {
                let pid = player ?? target.playerID
                _ = try await client().command("player/set_volume", ["pid": "\(pid)", "level": "\(level)"])
                if let i = players.firstIndex(where: { $0.id == pid }) { players[i].volume = level }
            }
        }
    }

    func toggleMute(player: Int? = nil) async {
        await run {
            let target = try requireTarget()
            if player == nil, let gid = target.groupID {
                _ = try await client().command("group/toggle_mute", ["gid": "\(gid)"])
            } else {
                _ = try await client().command("player/toggle_mute", ["pid": "\(player ?? target.playerID)"])
            }
        }
    }

    func seek(to seconds: Double) async {
        await run {
            let target = try requireTarget()
            guard let index = players.firstIndex(where: { $0.id == target.playerID }), !players[index].ip.isEmpty else {
                throw Failure("Unknown speaker address")
            }
            guard await UPnP.seek(players[index].ip, to: max(seconds, 0), timeout: 5) else {
                throw Failure("This speaker would not seek in what it is playing")
            }
            // Both readings follow, or the bar would snap back.
            clock?.anchor(seconds)
            players[index].now.position = Int(seconds * 1000)
            players[index].now.positionAt = Date()
        }
    }

    func pin(_ playerID: Int?) {
        pinned = playerID
        show(
            playerID.flatMap { id in players.first { $0.id == id } }.map { "Playing on \($0.name)" }
                ?? "Choosing the speaker automatically")
    }

    func groupAll() async {
        await run {
            guard players.count >= 2 else { throw Failure("A group needs at least two speakers") }
            _ = try await client().command(
                "group/set_group", ["pid": players.map { "\($0.id)" }.joined(separator: ",")])
        }
    }

    func ungroup() async {
        await run {
            for group in groups { _ = try await client().command("group/set_group", ["pid": "\(group.id)"]) }
        }
    }

    // MARK: search

    /// Tracks on TIDAL through the HEOS account: the speaker searches, and
    /// plays a hit itself. Results are kept for a week.
    func search(_ raw: String) async {
        let query = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        searchSequence += 1
        let sequence = searchSequence
        guard !query.isEmpty else {
            hits = []
            searchErrors = []
            return
        }
        let key = SearchCache.key(10, query)
        if let cached = searches.get(key) {
            hits = cached
            searchErrors = []
            return
        }
        guard query.count <= 128 else {
            searchErrors = ["TIDAL: a search is 128 characters at most"]
            return
        }
        searching = true
        defer { if sequence == searchSequence { searching = false } }
        do {
            let reply = try await client().command(
                "browse/search", ["sid": "10", "search": query, "scid": "3", "range": "0,19"])
            let found = reply.list.compactMap { item -> Hit? in
                guard item.str("playable") == "yes", !item.str("mid").isEmpty else { return nil }
                let name = item.str("name")
                return Hit(
                    source: 10, service: "TIDAL", mid: item.str("mid"), title: name.removingPercentEncoding ?? name,
                    artist: item.str("artist"), album: item.str("album"), image: item.str("image_url"))
            }
            searches.put(key, found)
            guard sequence == searchSequence else { return }
            (hits, searchErrors) = (found, [])
        } catch {
            guard sequence == searchSequence else { return }
            (hits, searchErrors) = ([], ["TIDAL: " + Self.searchFailure(error)])
        }
    }

    private static func searchFailure(_ error: Error) -> String {
        guard let error = error as? HEOSError else { return error.localizedDescription }
        if error.isAuthentication { return "not signed in: sign in to the HEOS account under Account" }
        if case .failed(_, let id, _, _) = error, id == 2 { return "not available on this speaker right now" }
        return error.localizedDescription
    }

    // MARK: account

    /// The sources signing in turns on, the ones the CLI protocol can drive.
    func refreshAccount() async {
        guard let heos else { return }
        if let account = try? await heos.command("system/check_account") {
            username = account.params["signed_in"] != nil ? account.params["un"] : nil
        }
        let drivable: Set = [1, 2, 3, 5, 6, 7, 9, 10, 1024]
        guard let reply = try? await heos.command("browse/get_music_sources", ["refresh": "on"]) else { return }
        sources = reply.list.compactMap { data in
            guard let id = data.int("sid"), drivable.contains(id) else { return nil }
            return Source(
                id: id, name: data.str("name"), available: data.str("available") == "true",
                account: data.str("service_username"))
        }.sorted { $0.name < $1.name }
    }

    func signIn(_ email: String, _ password: String) async {
        let email = email.trimmingCharacters(in: .whitespaces)
        await run("Signed in") {
            guard !email.isEmpty, !password.isEmpty else { throw Failure("Email and password are both required") }
            do {
                _ = try await client().command("system/sign_in", ["un": email, "pw": password])
            } catch let error as HEOSError where error.isAuthentication {
                throw Failure(
                    "HEOS rejected those credentials. Use the email and password of your HEOS account "
                        + "(the same as the app), not the streaming service's.")
            }
            await refreshAccount()
        }
    }

    func signOut() async {
        await run {
            _ = try await client().command("system/sign_out")
            username = nil
            await refreshAccount()
        }
    }

    // MARK: playlists

    func createPlaylist(_ name: String) {
        do {
            try library.create(name)
            openPlaylist = library.playlist(name)?.name
        } catch { show(error.localizedDescription, error: true) }
    }

    func deletePlaylist(_ name: String) {
        do {
            try library.delete(name)
            openPlaylist = library.all.first?.name
        } catch { show(error.localizedDescription, error: true) }
    }

    /// The link is resolved once, so the entry carries real metadata.
    func add(link raw: String, to name: String) async {
        let link = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        await run("Added to \(name)") {
            guard !link.isEmpty else { throw Failure("A link is required") }
            var item = PlaylistItem(url: link, title: link)
            if let info = try? await Resolver.resolve(link, soundcloud: soundcloud) {
                item = PlaylistItem(
                    url: link, title: info.title, artist: info.artist.isEmpty ? nil : info.artist,
                    duration: info.duration > 0 ? info.duration : nil, image: info.image.isEmpty ? nil : info.image)
            }
            try library.add(name, item)
        }
    }

    func removeItems(_ offsets: IndexSet, from name: String) {
        do { try library.remove(name, at: offsets) } catch { show(error.localizedDescription, error: true) }
    }

    func moveItems(_ offsets: IndexSet, to destination: Int, in name: String) {
        do { try library.move(name, from: offsets, to: destination) } catch {
            show(error.localizedDescription, error: true)
        }
    }

    /// Feeding the speaker a whole list is not supported: the first track plays.
    func play(playlist name: String) async {
        await run {
            guard let playlist = library.playlist(name) else { throw Failure("No playlist named '\(name)'") }
            guard let first = playlist.items.first else { throw Failure("'\(playlist.name)' is empty") }
            try await play(
                link: first.url, note: "Playing the first track only: queueing a whole list is not supported yet")
        }
    }
}
