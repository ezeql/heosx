import Foundation
import Observation

/// What the speaker last said about where the track is. HEOS reports it about
/// once a second while playing and never while paused.
struct Reading: Equatable, Sendable {
    var position: Double  // seconds
    var duration: Double  // seconds, more than 0
    var at: Date

    func position(at date: Date, playing: Bool) -> Double {
        min(position + (playing ? max(date.timeIntervalSince(at), 0) : 0), duration)
    }

    /// Anchored again when playback starts or stops, so a pause never counts as played.
    func rebased(at date: Date, wasPlaying: Bool) -> Reading {
        Reading(position: position(at: date, playing: wasPlaying), duration: duration, at: date)
    }
}

struct NowPlaying: Equatable, Sendable {
    var song = "", artist = "", album = "", image = "", mediaID = ""
    var sourceID: Int?
    /// The queue entry playing, 1-based like every qid.
    var queueID: Int?
    /// Nil until the speaker, or its renderer, gives a position.
    var reading: Reading?

    init() {}

    init(_ data: [String: Any]) {
        song = data.str("song")
        artist = data.str("artist")
        album = data.str("album")
        image = data.str("image_url")
        mediaID = data.str("mid")
        sourceID = data.int("sid")
        queueID = data.int("qid")
    }
}

enum PlayState: String, Sendable {
    case play, pause, stop, unknown

    init(heos value: String?) { self = value.flatMap(Self.init(rawValue:)) ?? .unknown }
}

/// Repeat and shuffle, as the speaker keeps them for its queue.
struct PlayMode: Equatable, Sendable {
    enum Repeat: String, Sendable {
        case off
        case all = "on_all"
        case one = "on_one"

        /// The order the button steps through, as in every music app.
        var next: Repeat {
            switch self {
            case .off: .all
            case .all: .one
            case .one: .off
            }
        }
    }

    var repeating = Repeat.off
    var shuffle = false

    init() {}

    init(_ params: [String: String]) {
        repeating = params["repeat"].flatMap(Repeat.init(rawValue:)) ?? .off
        shuffle = params["shuffle"] == "on"
    }

    var params: [String: String] { ["repeat": repeating.rawValue, "shuffle": shuffle ? "on" : "off"] }
}

struct Player: Identifiable, Equatable, Sendable {
    let id: Int
    var name: String
    var model: String
    var ip: String
    var state = PlayState.unknown
    var volume = 0
    var muted = false
    /// The ceiling set in the HEOS app: the speaker never goes above it.
    var limit = 100
    var mode = PlayMode()
    var now = NowPlaying()
    var playing: Bool { state == .play }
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

/// One entry of the speaker's play queue.
struct QueueItem: Identifiable, Equatable, Sendable {
    /// The qid, which is the entry's 1-based place: every edit renumbers them.
    let id: Int
    var song: String
    var artist: String
    var album: String
    var image: String

    init?(_ data: [String: Any]) {
        guard let qid = data.int("qid") else { return nil }
        id = qid
        song = data.str("song")
        artist = data.str("artist")
        album = data.str("album")
        image = data.str("image_url")
    }

    init(id: Int, song: String) {
        (self.id, self.song, artist, album, image) = (id, song, "", "", "")
    }

    /// A SwiftUI move (offsets, and the index they go before) as the dqid
    /// HEOS wants: the place the first moved entry ends up at.
    static func destination(moving offsets: IndexSet, to index: Int) -> Int {
        index - offsets.count(in: 0..<index) + 1
    }
}

/// A source, or a folder in one: what browsing opens.
struct Folder: Hashable, Sendable {
    var source: Int
    /// Nil at the top of the source.
    var cid: String?
    var name: String
    /// Albums and playlists play whole.
    var playable = false
}

/// Something a source lists: a folder to open, a track or station to play,
/// or a HEOS favorite. Search results, browsing, favorites and history are
/// all made of these.
struct Entry: Identifiable, Hashable, Sendable {
    enum Kind: Hashable, Sendable {
        case folder(Folder)
        /// Queued naming the folder it was listed in; a search result has none.
        case track(mid: String)
        /// Streamed, naming the folder it was listed in too.
        case station(mid: String)
        /// A HEOS favorite, played by its 1-based place in the list.
        case preset(Int)
    }

    let id: String
    var source: Int
    var parent: String
    var kind: Kind
    var name: String
    var artist: String
    var album: String
    var image: String

    var detail: String { [artist, album].filter { !$0.isEmpty }.joined(separator: " · ") }

    /// One item of a browse or search reply, at `index` of `parent` in `source`.
    init?(_ data: [String: Any], source: Int, parent: String = "", at index: Int) {
        // Some services percent-encode names (Justice %26 Daft Punk), others send a bare %.
        func text(_ key: String) -> String { data.str(key).removingPercentEncoding ?? data.str(key) }
        let (cid, mid) = (data.str("cid"), data.str("mid"))
        if data.str("container") == "yes", !cid.isEmpty {
            kind = .folder(
                Folder(source: source, cid: cid, name: text("name"), playable: data.str("playable") == "yes"))
        } else if !mid.isEmpty, data.str("playable") != "no" {
            kind = data.str("type") == "station" ? .station(mid: mid) : .track(mid: mid)
        } else if let server = data.int("sid") {
            // Local Music lists media servers, each a source of its own.
            kind = .folder(Folder(source: server, name: text("name")))
        } else {
            return nil
        }
        id = "\(source)/\(parent)/\(index)"
        self.source = source
        self.parent = parent
        name = text("name")
        artist = text("artist")
        album = text("album")
        image = data.str("image_url")
    }

    /// A HEOS favorite: the speaker plays it by its place in the list.
    static func favorite(_ data: [String: Any], at index: Int) -> Entry? {
        guard var entry = Entry(data, source: 1028, at: index) else { return nil }
        if case .folder = entry.kind { return nil }
        entry.kind = .preset(index + 1)
        return entry
    }
}

/// Part of what a folder holds, and where the rest starts, if there is more.
struct Page: Equatable, Sendable {
    var entries: [Entry]
    var next: Int?
}

/// What the search pane offers before anything is typed.
struct Shelf: Equatable, Sendable {
    var favorites: [Entry] = []
    var recent: [Entry] = []
}

/// Something read from the speaker: not asked for yet, on its way (what was
/// there stays shown meanwhile), there, or why not.
enum Loadable<Value: Equatable & Sendable>: Equatable, Sendable {
    case unloaded
    case loading(previous: Value?)
    case loaded(Value)
    case failed(String)

    var value: Value? {
        switch self {
        case .loading(let previous): previous
        case .loaded(let value): value
        case .unloaded, .failed: nil
        }
    }

    var isLoading: Bool {
        if case .loading = self { true } else { false }
    }

    mutating func begin() { self = .loading(previous: value) }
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

/// Times what this app started, for URL streams the firmware cannot time.
/// Running, the position grows from where it was anchored; paused, it holds.
struct PlaybackClock: Equatable {
    enum State: Equatable {
        case running(from: Double, since: Date)
        case paused(at: Double)
    }

    var duration: Double  // seconds; 0 when unknown
    private(set) var state: State

    init(duration: Double, started: Date = Date()) {
        self.duration = duration
        state = .running(from: 0, since: started)
    }

    func position(at now: Date = Date()) -> Double {
        let raw =
            switch state {
            case .running(let from, let since): from + max(now.timeIntervalSince(since), 0)
            case .paused(let at): at
            }
        return duration > 0 ? min(raw, duration) : raw
    }

    mutating func sync(playing: Bool, at now: Date = Date()) {
        switch (state, playing) {
        case (.running, false): state = .paused(at: position(at: now))
        case (.paused(let at), true): state = .running(from: at, since: now)
        case (.running, true), (.paused, false): break
        }
    }

    /// A position the speaker confirmed (a seek) replaces the estimate.
    mutating func anchor(_ position: Double, at now: Date = Date()) {
        switch state {
        case .running: state = .running(from: position, since: now)
        case .paused: state = .paused(at: position)
        }
    }
}

/// Seconds in and the length, and whether that is our own estimate.
struct Progress: Equatable {
    var position: Double
    var duration: Double?
    var estimated: Bool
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
    /// The connection's life, with the client it runs over.
    enum Status {
        case idle
        case searching
        case connecting(String)
        case online(HEOS)
        /// Dropped: since then the client retries the same address on its own,
        /// after `searches` searches elsewhere came to nothing.
        case reconnecting(HEOS, since: Date, searches: Int)
        /// Retrying took long enough that the speakers may have new addresses,
        /// which a power cut and DHCP hand out.
        case rediscovering(HEOS, searches: Int)
        case failed(String)

        /// How long retrying goes on before the next search: 15 seconds,
        /// doubling, up to ten minutes, so speakers off all night are not
        /// looked for across every network twice a minute.
        static func patience(after searches: Int) -> TimeInterval {
            min(15 * pow(2, Double(min(searches, 6))), 600)
        }
    }

    enum Account: Equatable {
        /// Not asked yet, or the answer is on its way.
        case unknown
        case signedOut
        case signedIn(String)

        init(_ params: [String: String]) {
            self = params["signed_in"] != nil ? .signedIn(params["un"] ?? "") : .signedOut
        }
    }

    enum SearchState: Equatable {
        case idle
        /// The last search's results stay shown until this one answers.
        case running(query: String, id: Int, shown: [Entry])
        case found(query: String, results: [Entry])
        case failed(query: String, reason: String)
    }

    enum Pane: Hashable { case search, queue, speakers, playlists, account }

    /// One kind of search a service offers: by track, artist, album…
    struct Criterion: Hashable, Sendable {
        let id: Int
        let name: String
    }

    /// Where searches go: a service and one of its kinds of search. A
    /// service's kinds are asked for the first time it is chosen; nothing
    /// searches until they are known, and an answer for a service chosen away
    /// from meanwhile changes nothing. Checked in tla/SearchScope.tla.
    enum SearchScope: Equatable {
        /// Keeping the kind from before, to choose again once the kinds are in.
        case loading(source: Int, kept: Int)
        case ready(source: Int, criterion: Int)

        var source: Int {
            switch self {
            case .loading(let source, _), .ready(let source, _): source
            }
        }
    }

    /// Where a track or folder goes in the queue: HEOS's aid.
    enum Placement: Int, CaseIterable, Sendable {
        case now = 1
        case next, end, replace

        var label: String {
            switch self {
            case .now: "Play Now"
            case .next: "Play Next"
            case .end: "Add to Queue"
            case .replace: "Replace Queue"
            }
        }
    }

    struct Flash: Equatable {
        let text: String
        let error: Bool
        let id = UUID()
    }

    /// What this app started, while it plays: the firmware reports a URL as
    /// "Url Stream" in every field, so its real title only exists here.
    private struct OwnStream {
        var title: String
        var artist: String
        var image: String
        var clock: PlaybackClock
    }

    /// The renderer's answer about the playing track, kept per track.
    private enum QualityLookup {
        case idle
        case asking(key: String)
        case answered(key: String, quality: Quality?, at: Date)
    }

    /// Volume while a slider moves: one command on the wire per speaker or
    /// group, and only the newest level waits behind it.
    private enum VolumeSend {
        case idle
        case sending(next: Int?)
    }

    private(set) var status = Status.idle
    var players: [Player] = []
    var groups: [SpeakerGroup] = []
    private(set) var account = Account.unknown
    var sources: [Source] = []
    /// The speaker the controls act on; nil works it out from the grouping.
    var pinned: Int?
    private(set) var searchState = SearchState.idle
    private(set) var scope = SearchScope.loading(source: 10, kept: 3)
    private(set) var criteria: [Int: [Criterion]] = [:]
    private(set) var queue = Loadable<[QueueItem]>.unloaded
    private(set) var shelf = Loadable<Shelf>.unloaded
    var openPlaylist: String?
    var flash: Flash?
    var pane = Pane.search
    /// Bumped to put the cursor in the search field.
    private(set) var searchFocus = 0

    let library = Library()
    let streams = StreamServer()
    private let soundcloud = SoundCloud()
    private let searches = SearchCache()
    @ObservationIgnored private var events: Task<Void, Never>?
    @ObservationIgnored private var ticker: Task<Void, Never>?
    @ObservationIgnored private var remote: Remote?
    @ObservationIgnored private var searchSequence = 0
    /// Every click to play takes the next number. A link resolves for seconds
    /// and gives up when anything was clicked after it; a conversion is only
    /// stopped once a later click plays. Checked in tla/Playing.tla.
    @ObservationIgnored private var plays = 0
    @ObservationIgnored private var volumeSends: [String: VolumeSend] = [:]
    private var ownStream: OwnStream?
    private var lookup = QualityLookup.idle

    // MARK: derived state

    var heos: HEOS? {
        switch status {
        case .online(let heos), .reconnecting(let heos, _, _), .rediscovering(let heos, _): heos
        case .idle, .searching, .connecting, .failed: nil
        }
    }

    var target: Target? { try? Targets.resolve(players, groups, pinned: pinned) }
    var shown: Player? { Targets.shown(players, target) }
    /// The speaker the app talks through.
    var via: Int? { players.first { $0.ip == heos?.host }?.id }
    /// Repeat and shuffle of what the controls act on.
    var mode: PlayMode? { target.flatMap { target in players.first { $0.id == target.playerID }?.mode } }

    var results: [Entry] {
        switch searchState {
        case .running(_, _, let shown): shown
        case .found(_, let results): results
        case .idle, .failed: []
        }
    }

    /// The signed-in services, which search.
    var searchable: [Source] { sources.filter { $0.available && $0.id < 1024 } }
    /// Those and HEOS's own playlists and media servers, which browse.
    var browsable: [Source] { sources.filter(\.available) }

    var searchError: String? {
        if case .failed(_, let reason) = searchState { reason } else { nil }
    }

    var searching: Bool {
        if case .running = searchState { true } else { false }
    }

    /// Only the answer about the track playing now: a track change hides the last one's at once.
    var quality: Quality? {
        guard case .answered(let key, let quality, _) = lookup, key == qualityKey else { return nil }
        return quality
    }

    private var qualityKey: String? {
        guard let shown, !shown.now.song.isEmpty else { return nil }
        let renderer = Targets.renderer(for: shown, players, groups)
        guard !renderer.ip.isEmpty else { return nil }
        return "\(renderer.ip)|\(shown.now.mediaID)|\(shown.now.song)"
    }

    /// A URL stream repeats one literal in every field.
    static func isURLStream(_ now: NowPlaying) -> Bool {
        !now.song.isEmpty && Set([now.song, now.artist, now.album].filter { !$0.isEmpty }).count == 1
    }

    var display: (title: String, artist: String, album: String, image: URL?) {
        guard let now = shown?.now, !now.song.isEmpty else { return ("Nothing playing", "", "", nil) }
        guard Self.isURLStream(now) else { return (now.song, now.artist, now.album, URL(string: now.image)) }
        let title = ownStream.flatMap { $0.title.isEmpty ? nil : $0.title } ?? now.song
        let image = !now.image.isEmpty ? now.image : ownStream?.image ?? ""
        return (title, ownStream?.artist ?? "", "", URL(string: image))
    }

    /// From HEOS when it reports a length, else from our clock for a stream this app started.
    func progress(at date: Date) -> Progress? {
        guard let shown else { return nil }
        if let reading = shown.now.reading {
            return Progress(
                position: reading.position(at: date, playing: shown.playing), duration: reading.duration,
                estimated: false)
        }
        guard Self.isURLStream(shown.now), let clock = ownStream?.clock else { return nil }
        return Progress(
            position: clock.position(at: date), duration: clock.duration > 0 ? clock.duration : nil, estimated: true)
    }

    /// The level the master slider shows: the group's own when it is a group.
    var master: (volume: Int, muted: Bool, limit: Int)? {
        guard let target else { return nil }
        if let gid = target.groupID, let group = groups.first(where: { $0.id == gid }) {
            return (group.volume, group.muted, 100)
        }
        return players.first { $0.id == target.playerID }.map { ($0.volume, $0.muted, $0.limit) }
    }

    // MARK: connecting

    func start(host: String? = nil) async {
        switch status {
        case .idle, .failed: break
        case .searching, .connecting, .online, .reconnecting, .rediscovering: return
        }
        if ticker == nil {
            ticker = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(1))
                    await self?.tick()
                }
            }
        }
        if remote == nil { remote = Remote(model: self) }
        status = .searching
        do {
            var chosen = (host ?? "").trimmingCharacters(in: .whitespaces)
            if chosen.isEmpty { chosen = try await Discovery.resolve() }
            status = .connecting(chosen)
            try await connect(chosen)
        } catch {
            status = .failed(error.localizedDescription)
        }
    }

    /// A new client for host; the one before, if any, is closed once this one is
    /// up. Remembered, so the next start goes straight there.
    private func connect(_ host: String) async throws {
        let next = HEOS(host: host)
        try await next.connect()
        Discovery.remember(host)
        events?.cancel()
        if let previous = heos { Task { await previous.close() } }
        status = .online(next)
        events = Task { [weak self] in
            for await event in next.events { await self?.handle(event, from: next) }
        }
    }

    /// Moves to another device of the same system: each keeps its own HEOS
    /// sign-in.
    func talk(through playerID: Int) async {
        guard let player = players.first(where: { $0.id == playerID }), player.ip != heos?.host else { return }
        await run("Talking through \(player.name)") {
            do { try await connect(player.ip) } catch {
                throw Failure("Could not connect to \(player.ip): \(error.localizedDescription)")
            }
        }
    }

    /// After sleep or a network change: see HEOS.revive.
    func revive() {
        guard let heos else { return }
        Task { await heos.revive() }
    }

    /// The speakers are searched for again. Found elsewhere, the app moves
    /// there; found where they were, or not at all, retrying goes on.
    private func rediscover(from current: HEOS, searches: Int) async {
        let found = await Discovery.search(timeout: 2).filter(\.reachable)
        guard case .rediscovering(let still, _) = status, still === current else { return }  // it reconnected
        guard let moved = found.first, !found.contains(where: { $0.host == current.host }) else {
            status = .reconnecting(current, since: Date(), searches: searches + 1)
            await current.revive()
            return
        }
        do {
            try await connect(moved.host)
            print("the speakers moved: talking through \(moved.host) now")
        } catch {
            status = .reconnecting(current, since: Date(), searches: searches + 1)
        }
    }

    private func client() throws -> HEOS {
        guard let heos else { throw HEOSError.notConnected }
        return heos
    }

    // MARK: events

    private func handle(_ event: HEOS.Event, from source: HEOS) async {
        guard source === heos else { return }  // a client being replaced
        switch event {
        case .connected:
            status = .online(source)
            await reload()
        case .disconnected:
            status = .reconnecting(source, since: Date(), searches: 0)
        case .message(let message):
            await apply(message)
        }
    }

    private func reload() async {
        do {
            let heos = try client()
            _ = try await heos.command("system/register_for_change_events", ["enable": "on"])
            if let reply = try? await heos.command("system/check_account") { account = Account(reply.params) }
            try await loadPlayers()
            try await loadGroups()
            await loadSources()
            if queue != .unloaded { await loadQueue() }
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
            player.state = PlayState(heos: try await heos.command("player/get_play_state", pid).params["state"])
            player.mode = PlayMode(try await heos.command("player/get_play_mode", pid).params)
            player.now = NowPlaying(try await heos.command("player/get_now_playing_media", pid).object)
            player.volume = try await heos.command("player/get_volume", pid).int("level") ?? 0
            player.muted = try await heos.command("player/get_mute", pid).params["state"] == "on"
            fresh.append(player)
        }
        let limits = await withTaskGroup(of: (Int, Int?).self) { group in
            for player in fresh {
                let (id, ip) = (player.id, player.ip)
                group.addTask { (id, await UPnP.volumeLimit(ip, timeout: 1)) }
            }
            var limits: [Int: Int] = [:]
            for await (id, limit) in group { limits[id] = limit }
            return limits
        }
        for index in fresh.indices { fresh[index].limit = limits[fresh[index].id] ?? 100 }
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
            guard let index else { return }
            let wasPlaying = players[index].playing
            players[index].state = PlayState(heos: message.params["state"])
            players[index].now.reading = players[index].now.reading?.rebased(at: Date(), wasPlaying: wasPlaying)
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
            // A stream without a length (radio) has no position worth a bar.
            players[index].now.reading =
                duration > 0
                ? Reading(position: Double(position) / 1000, duration: Double(duration) / 1000, at: Date()) : nil
        case "event/repeat_mode_changed":
            guard let index, let repeating = message.params["repeat"].flatMap(PlayMode.Repeat.init(rawValue:)) else {
                return
            }
            players[index].mode.repeating = repeating
        case "event/shuffle_mode_changed":
            guard let index, let shuffle = message.params["shuffle"] else { return }
            players[index].mode.shuffle = shuffle == "on"
        case "event/player_queue_changed":
            if pid == target?.playerID, queue != .unloaded { await loadQueue() }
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
            account = Account(message.params)
        case "event/sources_changed":
            await loadSources()
        default:
            break
        }
    }

    /// Once a second: pauses stop our clock, a long retry looks for the
    /// speakers elsewhere, Now Playing follows, and a new track gets its quality.
    private func tick() async {
        ownStream?.clock.sync(playing: players.contains(where: \.playing))
        if case .reconnecting(let heos, let since, let searches) = status,
            Date().timeIntervalSince(since) >= Status.patience(after: searches)
        {
            status = .rediscovering(heos, searches: searches)
            Task { await rediscover(from: heos, searches: searches) }
        }
        remote?.update()
        await lookUpQuality()
    }

    /// A new track is asked about once; a renderer that has not caught up
    /// with it yet is asked again five seconds later.
    private func lookUpQuality() async {
        guard let key = qualityKey, let shown else {
            lookup = .idle
            return
        }
        switch lookup {
        case .asking:
            return
        case .answered(key, let quality, let at) where quality != nil || Date().timeIntervalSince(at) < 5:
            return
        case .idle, .answered:
            break
        }
        lookup = .asking(key: key)
        let media = shown.now
        let renderer = Targets.renderer(for: shown, players, groups)
        let track = await UPnP.nowPlaying(renderer.ip, timeout: 1)
        // The title has to match, or a track change could keep the last one's quality.
        let same = track?.title == media.song
        lookup = .answered(
            key: key, quality: same ? track.flatMap { Quality.describe($0, tidal: media.sourceID == 10) } : nil,
            at: Date())
        // Progress events only come while playing: a paused track's position is the renderer's.
        if let track, same, track.duration > 0, let index = players.firstIndex(where: { $0.id == shown.id }),
            players[index].now.song == media.song, players[index].now.reading == nil
        {
            players[index].now.reading = Reading(position: track.position, duration: track.duration, at: Date())
        }
    }

    // MARK: actions

    func show(_ text: String, error: Bool = false) {
        flash = Flash(text: text, error: error)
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

    /// A click to play something from HEOS: numbered like a link, so a link
    /// still resolving gives up.
    private func nextClick() -> Int {
        plays += 1
        return plays
    }

    /// What a click played plays now: conversions for earlier clicks are over,
    /// and the app's own stream is this one, or none.
    private func played(_ click: Int, own: OwnStream? = nil) {
        streams.settle(on: click)
        ownStream = own
    }

    func play(link raw: String) async {
        await run { try await play(link: raw, note: nil) }
    }

    private func play(link raw: String, note: String?) async throws {
        let link = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !link.isEmpty else { throw Failure("A link is required") }
        let target = try requireTarget()
        let click = nextClick()
        let info = try await Resolver.resolve(link, soundcloud: soundcloud)
        let port = info.hls == nil ? nil : try await streams.port()
        // Nothing awaited from here until it is sent, so no click can slip in between.
        guard click == plays else { return }  // clicked something else meanwhile: that plays
        var stream = info.streamURL
        if let playlist = info.hls, let port {
            guard let ip = players.first(where: { $0.id == target.playerID })?.ip, !ip.isEmpty else {
                throw Failure("Unknown speaker address")
            }
            // The address first: a conversion nobody can reach would spin ffmpeg for nothing.
            let local = try Net.localIP(toward: ip)
            let id = try streams.begin(playlist: playlist, duration: info.duration, click: click)
            stream = "http://\(local):\(port)/stream/\(id).mp3"
        }
        do {
            _ = try await client().command("browse/play_stream", ["pid": "\(target.playerID)", "url": stream])
        } catch {
            streams.stop(click: click)  // what played before plays on, with its conversion
            throw Failure("The speaker would not play it: \(error.localizedDescription)")
        }
        played(
            click,
            own: OwnStream(
                title: info.title, artist: info.artist, image: info.image, clock: PlaybackClock(duration: info.duration)
            ))
        show(
            note
                ?? (info.hls == nil
                    ? "Playing on \(target.description)"
                    : "Converted from HLS here: keep this Mac on while it plays"))
    }

    func play(_ entry: Entry, _ placement: Placement = .now) async {
        switch entry.kind {
        case .folder(let folder):
            await play(folder, placement)
        case .track(let mid):
            await enqueue(entry.name, placement) {
                ["sid": "\(entry.source)", "cid": entry.parent, "mid": mid, "aid": "\(placement.rawValue)"]
            }
        case .station(let mid):
            await start(entry.name) { pid in
                _ = try await self.client().command(
                    "browse/play_stream",
                    ["pid": pid, "sid": "\(entry.source)", "cid": entry.parent, "mid": mid, "name": entry.name])
            }
        case .preset(let place):
            await start(entry.name) { pid in
                _ = try await self.client().command("browse/play_preset", ["pid": pid, "preset": "\(place)"])
            }
        }
    }

    /// An album or playlist, whole.
    func play(_ folder: Folder, _ placement: Placement = .now) async {
        await enqueue(folder.name, placement) {
            ["sid": "\(folder.source)", "cid": folder.cid ?? "", "aid": "\(placement.rawValue)"]
        }
    }

    private func enqueue(_ name: String, _ placement: Placement, _ params: () -> [String: String]) async {
        let params = params()
        let note =
            switch placement {
            case .now, .replace: "Playing \(name)"
            case .next: "\(name) plays next"
            case .end: "Added \(name) to the queue"
            }
        // Queued for later, it changes nothing playing now.
        let click = placement == .now || placement == .replace ? nextClick() : nil
        await run(note) {
            try await self.speaker { pid in
                _ = try await self.client().command("browse/add_to_queue", params.merging(["pid": pid]) { $1 })
            }
            if let click { played(click) }
        }
    }

    private func start(_ name: String, _ send: @escaping (String) async throws -> Void) async {
        let click = nextClick()
        await run("Playing \(name)") {
            try await speaker(send)
            played(click)
        }
    }

    /// Sends to the target, saying in plain words why the speaker refused.
    private func speaker(_ send: (String) async throws -> Void) async throws {
        let pid = "\(try requireTarget().playerID)"
        do {
            try await send(pid)
        } catch let error as HEOSError where error.isAuthentication {
            throw Failure("The speaker this app talks to is signed out of HEOS or the service: sign in under Account")
        } catch {
            throw Failure("The speaker would not play it: \(error.localizedDescription)")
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

    func togglePlay() async {
        await transport(shown?.playing == true ? .pause : .play)
    }

    /// One speaker's volume, or with none named the target's: on a group that
    /// keeps the balance between its speakers. A slider calls this for every
    /// step it moves; see VolumeSend.
    func setVolume(_ level: Int, player: Int? = nil) async {
        guard let target else { return }
        let key: String
        let command: String
        let params: [String: String]
        var level = max(level, 0)
        if player == nil, let gid = target.groupID {
            (key, command, params) = ("g\(gid)", "group/set_volume", ["gid": "\(gid)"])
            level = min(level, 100)
            if let index = groups.firstIndex(where: { $0.id == gid }) { groups[index].volume = level }
        } else {
            let pid = player ?? target.playerID
            (key, command, params) = ("p\(pid)", "player/set_volume", ["pid": "\(pid)"])
            let index = players.firstIndex { $0.id == pid }
            level = min(level, index.map { players[$0].limit } ?? 100)
            if let index { players[index].volume = level }
        }
        switch volumeSends[key, default: .idle] {
        case .sending:
            volumeSends[key] = .sending(next: level)
            return
        case .idle:
            volumeSends[key] = .sending(next: nil)
        }
        while true {
            await run { _ = try await client().command(command, params.merging(["level": "\(level)"]) { $1 }) }
            guard case .sending(let next?) = volumeSends[key] else {
                volumeSends[key] = .idle
                return
            }
            volumeSends[key] = .sending(next: nil)
            level = next
        }
    }

    func stepVolume(by delta: Int) async {
        guard let master else { return }
        await setVolume(master.volume + delta)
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

    func toggleShuffle() async { await changeMode { $0.shuffle.toggle() } }

    func cycleRepeat() async { await changeMode { $0.repeating = $0.repeating.next } }

    private func changeMode(_ change: (inout PlayMode) -> Void) async {
        await run {
            let pid = try requireTarget().playerID
            guard let index = players.firstIndex(where: { $0.id == pid }) else { return }
            var mode = players[index].mode
            change(&mode)
            _ = try await client().command("player/set_play_mode", ["pid": "\(pid)"].merging(mode.params) { $1 })
            players[index].mode = mode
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
            ownStream?.clock.anchor(seconds)
            if let reading = players[index].now.reading {
                players[index].now.reading = Reading(position: seconds, duration: reading.duration, at: Date())
            }
        }
    }

    func pin(_ playerID: Int?) {
        pinned = playerID
        show(
            playerID.flatMap { id in players.first { $0.id == id } }.map { "Playing on \($0.name)" }
                ?? "Choosing the speaker automatically")
    }

    /// The leader's music plays on the members too. A speaker that joins
    /// leaves the group it was in.
    func group(leader: Int, members: [Int]) async {
        await run {
            let others = members.filter { $0 != leader }
            guard !others.isEmpty else { throw Failure("A group needs at least one speaker besides the leader") }
            _ = try await client().command(
                "group/set_group", ["pid": ([leader] + others).map { "\($0)" }.joined(separator: ",")])
        }
    }

    func groupAll() async {
        guard let first = players.first else { return }
        await group(leader: first.id, members: players.dropFirst().map(\.id))
    }

    func ungroup() async {
        await run {
            for group in groups { _ = try await client().command("group/set_group", ["pid": "\(group.id)"]) }
        }
    }

    func focusSearch() {
        pane = .search
        searchFocus += 1
    }

    // MARK: queue

    /// The target's queue. Only the first thousand entries: see the note inside.
    func loadQueue() async {
        guard let pid = target?.playerID, let heos else { return }
        queue.begin()
        do {
            var items: [QueueItem] = []
            // ponytail: stops at 1000 entries, 100 per request; page on scroll if longer queues ever matter.
            while items.count < 1000 {
                let reply = try await heos.command(
                    "player/get_queue", ["pid": "\(pid)", "range": "\(items.count),\(items.count + 99)"])
                let page = reply.list.compactMap(QueueItem.init)
                items += page
                if page.count < 100 { break }
            }
            guard pid == target?.playerID else { return }  // the target changed meanwhile
            queue = .loaded(items)
        } catch {
            queue = .failed(error.localizedDescription)
        }
    }

    func playQueue(_ item: QueueItem) async {
        let click = nextClick()
        await run {
            _ = try await client().command(
                "player/play_queue", ["pid": "\(try requireTarget().playerID)", "qid": "\(item.id)"])
            played(click)
        }
    }

    func removeFromQueue(_ offsets: IndexSet) async {
        guard let items = queue.value else { return }
        let qids = offsets.map { "\(items[$0].id)" }.joined(separator: ",")
        await run {
            _ = try await client().command(
                "player/remove_from_queue", ["pid": "\(try requireTarget().playerID)", "qid": qids])
        }
        await loadQueue()
    }

    func moveInQueue(_ offsets: IndexSet, to destination: Int) async {
        guard var items = queue.value else { return }
        let dqid = QueueItem.destination(moving: offsets, to: destination)
        if offsets.count == 1, offsets.first.map({ $0 + 1 }) == dqid { return }  // dropped where it was
        let sqids = offsets.map { "\(items[$0].id)" }.joined(separator: ",")
        items.move(fromOffsets: offsets, toOffset: destination)
        queue = .loaded(items)  // at once, or the rows would jump back until the reload
        await run {
            _ = try await client().command(
                "player/move_queue_item", ["pid": "\(try requireTarget().playerID)", "sqid": sqids, "dqid": "\(dqid)"])
        }
        await loadQueue()
    }

    func clearQueue() async {
        await run("Queue cleared") {
            _ = try await client().command("player/clear_queue", ["pid": "\(try requireTarget().playerID)"])
        }
        await loadQueue()
    }

    /// Saved as a HEOS playlist, the kind the HEOS app lists, not one of this app's.
    func saveQueue(as raw: String) async {
        let name = raw.trimmingCharacters(in: .whitespaces)
        await run("Saved the queue as \(name)") {
            guard !name.isEmpty else { throw Failure("A playlist needs a name") }
            _ = try await client().command(
                "player/save_queue", ["pid": "\(try requireTarget().playerID)", "name": name])
        }
    }

    // MARK: favorites and history

    /// HEOS favorites and what played lately. Each part is optional: favorites
    /// need the HEOS sign-in, and a list that fails is simply not shown.
    func loadShelf() async {
        guard let heos else { return }
        shelf.begin()
        var found = Shelf()
        if let reply = try? await heos.command("browse/browse", ["sid": "1028"]) {
            found.favorites = reply.list.enumerated().compactMap { Entry.favorite($1, at: $0) }
        }
        for (cid, range) in [("TRACKS", "0,19"), ("STATIONS", "0,9")] {
            if let reply = try? await heos.command("browse/browse", ["sid": "1026", "cid": cid, "range": range]) {
                found.recent += reply.list.enumerated().compactMap { Entry($1, source: 1026, parent: cid, at: $0) }
            }
        }
        shelf = .loaded(found)
    }

    // MARK: search

    /// What a source or folder holds, fifty entries at a time from `start`.
    func browse(_ folder: Folder, from start: Int) async throws -> Page {
        var params = ["sid": "\(folder.source)", "range": "\(start),\(start + 49)"]
        if let cid = folder.cid { params["cid"] = cid }
        let reply = try await client().command("browse/browse", params)
        let entries = reply.list.enumerated().compactMap {
            Entry($1, source: folder.source, parent: folder.cid ?? "", at: start + $0)
        }
        let end = start + reply.list.count
        return Page(entries: entries, next: !reply.list.isEmpty && end < reply.int("count") ?? 0 ? end : nil)
    }

    // MARK: search

    var searchSource: Int { scope.source }
    var searchCriterion: Int? { if case .ready(_, let criterion) = scope { criterion } else { nil } }

    /// A service to search, keeping the kind of search when it offers it too.
    func chooseSearch(source sid: Int) async {
        let kept =
            switch scope {
            case .loading(_, let kept): kept
            case .ready(_, let criterion): criterion
            }
        if let offered = criteria[sid] {
            scope = .ready(source: sid, criterion: Self.pick(offered, keeping: kept))
            return
        }
        scope = .loading(source: sid, kept: kept)
        let reply = try? await client().command("browse/get_search_criteria", ["sid": "\(sid)"])
        let offered = reply?.list.compactMap { data in
            data.int("scid").map { Criterion(id: $0, name: data.str("name")) }
        }
        if let offered { criteria[sid] = offered }
        guard scope == .loading(source: sid, kept: kept) else { return }  // chosen away meanwhile
        scope = .ready(source: sid, criterion: Self.pick(offered ?? [], keeping: kept))
    }

    func pickCriterion(_ criterion: Int) {
        guard case .ready(let source, _) = scope else { return }
        scope = .ready(source: source, criterion: criterion)
    }

    /// The kind kept when offered, else Track (scid 3), else the first; kept
    /// when nothing is known, and the service will say if it does not fit.
    static func pick(_ offered: [Criterion], keeping kept: Int) -> Int {
        (offered.first { $0.id == kept } ?? offered.first { $0.id == 3 } ?? offered.first)?.id ?? kept
    }

    /// A signed-in service, through the HEOS account: the speaker searches,
    /// and plays what it found itself. Tracks found are kept for a week.
    func search(_ raw: String) async {
        let query = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        searchSequence += 1
        let id = searchSequence
        guard !query.isEmpty else {
            searchState = .idle
            return
        }
        guard case .ready(let sid, let scid) = scope else { return }  // searched again once ready
        let service = sources.first { $0.id == sid }?.name ?? "TIDAL"
        // Only tracks fit the file heos-ui shares; folders are asked for each time.
        let key = scid == 3 ? SearchCache.key(sid, query) : nil
        if let key, let cached = searches.get(key) {
            searchState = .found(query: query, results: cached.enumerated().map { Entry($1, at: $0) })
            return
        }
        guard query.count <= 128 else {
            searchState = .failed(query: query, reason: "\(service): a search is 128 characters at most")
            return
        }
        searchState = .running(query: query, id: id, shown: results)
        do {
            let reply = try await client().command(
                "browse/search", ["sid": "\(sid)", "search": query, "scid": "\(scid)", "range": "0,49"])
            let found = reply.list.enumerated().compactMap { Entry($1, source: sid, at: $0) }
            if let key { searches.put(key, found.compactMap { Hit($0, service: service) }) }
            guard case .running(_, id, _) = searchState else { return }  // a newer search took over
            searchState = .found(query: query, results: found)
        } catch {
            guard case .running(_, id, _) = searchState else { return }
            searchState = .failed(query: query, reason: "\(service): " + Self.searchFailure(error))
        }
    }

    private static func searchFailure(_ error: Error) -> String {
        guard let error = error as? HEOSError else { return error.localizedDescription }
        if error.isAuthentication { return "not signed in: sign in to the HEOS account under Account" }
        if case .failed(_, let id, _, _) = error, id == 2 { return "not available on this speaker right now" }
        return error.localizedDescription
    }

    // MARK: account

    /// The account, and the services signing in turns on.
    func refreshAccount() async {
        guard let heos else { return }
        if let reply = try? await heos.command("system/check_account") { account = Account(reply.params) }
        await loadSources(refresh: true)
    }

    /// The sources the CLI protocol can drive: services, HEOS playlists and
    /// media servers. A search on a service that went away moves to another.
    func loadSources(refresh: Bool = false) async {
        guard let heos else { return }
        let drivable: Set = [1, 2, 3, 5, 6, 7, 9, 10, 1024, 1025]
        let params = refresh ? ["refresh": "on"] : [:]
        guard let reply = try? await heos.command("browse/get_music_sources", params) else { return }
        sources = reply.list.compactMap { data in
            guard let id = data.int("sid"), drivable.contains(id) else { return nil }
            let name = [10: "TIDAL", 1025: "HEOS Playlists"][id] ?? data.str("name")
            return Source(
                id: id, name: name, available: data.str("available") == "true", account: data.str("service_username"))
        }.sorted { ($0.id < 1024 ? 0 : 1, $0.name) < ($1.id < 1024 ? 0 : 1, $1.name) }  // services first
        let source = searchable.contains { $0.id == searchSource } ? searchSource : searchable.first?.id
        if let source { await chooseSearch(source: source) }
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
            account = .signedOut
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
