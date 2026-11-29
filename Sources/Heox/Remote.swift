import AppKit
import MediaPlayer
import Network

/// The Mac's side of things. The media keys and Now Playing (Control Center,
/// the menu bar), which macOS hands to whoever says it is playing; Space for
/// play and pause; and waking from sleep or getting a network back, which call
/// for reconnecting at once.
@MainActor
final class Remote {
    /// The network as the path monitor last reported it. Its first report is
    /// only how things stand at launch, which is not a change.
    private enum Reach { case unknown, down, up }

    /// What Now Playing shows, compared so the system is told only of changes.
    private struct Info: Equatable {
        var title: String
        var artist: String
        var album: String
        var image: URL?
        var duration: Double?
        var position: Double
        var playing: Bool
        var at: Date

        /// The same track and state, with the position where it would be by now.
        func continues(_ earlier: Info) -> Bool {
            let expected = earlier.position + (earlier.playing ? at.timeIntervalSince(earlier.at) : 0)
            return (title, artist, album, image, duration, playing)
                == (earlier.title, earlier.artist, earlier.album, earlier.image, earlier.duration, earlier.playing)
                && abs(position - expected) < 2
        }
    }

    /// The cover for Now Playing, fetched once per address.
    private enum Cover {
        case none
        case fetching(URL)
        case ready(URL, MPMediaItemArtwork)
        case failed(URL)
    }

    private weak var model: AppModel?
    private var told: Info?
    private var cover = Cover.none
    private var reach = Reach.unknown
    private let path = NWPathMonitor()

    init(model: AppModel) {
        self.model = model
        listen(to: MPRemoteCommandCenter.shared(), model)
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak model] _ in
            Task { @MainActor in model?.revive() }
        }
        path.pathUpdateHandler = { [weak self] path in
            let satisfied = path.status == .satisfied
            Task { @MainActor in self?.network(satisfied) }
        }
        path.start(queue: .main)
        // Space plays and pauses, unless what has the keyboard takes a space itself.
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak model] event in
            guard event.keyCode == 49, event.modifierFlags.isDisjoint(with: .deviceIndependentFlagsMask),
                let window = NSApp.keyWindow, window.attachedSheet == nil, !(window.firstResponder is NSText),
                let model
            else { return event }
            Task { await model.togglePlay() }
            return nil
        }
    }

    private func network(_ satisfied: Bool) {
        let before = reach
        reach = satisfied ? .up : .down
        if case .down = before, satisfied { model?.revive() }
    }

    private func listen(to center: MPRemoteCommandCenter, _ model: AppModel) {
        func on(_ command: MPRemoteCommand, _ action: @escaping @Sendable @MainActor (AppModel) async -> Void) {
            command.isEnabled = true
            command.addTarget { @Sendable [weak model] _ in
                guard let model else { return .noActionableNowPlayingItem }
                Task { @MainActor in await action(model) }
                return .success
            }
        }
        on(center.playCommand) { await $0.transport(.play) }
        on(center.pauseCommand) { await $0.transport(.pause) }
        on(center.togglePlayPauseCommand) { await $0.togglePlay() }
        on(center.stopCommand) { await $0.transport(.stop) }
        on(center.nextTrackCommand) { await $0.transport(.next) }
        on(center.previousTrackCommand) { await $0.transport(.previous) }
        center.changePlaybackPositionCommand.isEnabled = true
        center.changePlaybackPositionCommand.addTarget { @Sendable [weak model] event in
            guard let model, let event = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            let position = event.positionTime
            Task { @MainActor in await model.seek(to: position) }
            return .success
        }
    }

    /// Called every second; tells the system only what changed.
    func update() {
        guard let model, let shown = model.shown, !shown.now.song.isEmpty else {
            clear()
            return
        }
        let now = Date()
        let display = model.display
        let progress = model.progress(at: now)
        let info = Info(
            title: display.title, artist: display.artist, album: display.album, image: display.image,
            duration: progress?.duration, position: progress?.position ?? 0, playing: shown.playing, at: now)
        if let told, info.continues(told) { return }
        told = info
        var fields: [String: Any] = [
            MPMediaItemPropertyTitle: info.title,
            MPMediaItemPropertyArtist: info.artist,
            MPMediaItemPropertyAlbumTitle: info.album,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: info.position,
            MPNowPlayingInfoPropertyPlaybackRate: info.playing ? 1.0 : 0.0,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
        ]
        if let duration = info.duration { fields[MPMediaItemPropertyPlaybackDuration] = duration }
        if let image = info.image {
            switch cover {
            case .ready(image, let artwork): fields[MPMediaItemPropertyArtwork] = artwork
            case .fetching(image), .failed(image): break
            case .none, .fetching, .ready, .failed: fetch(image)
            }
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = fields
        MPNowPlayingInfoCenter.default().playbackState = info.playing ? .playing : .paused
    }

    private func clear() {
        guard told != nil else { return }
        told = nil
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        MPNowPlayingInfoCenter.default().playbackState = .stopped
    }

    /// The cover; the next update shows it. One that will not load is not
    /// asked for again, and one for a track gone by meanwhile is dropped.
    private func fetch(_ url: URL) {
        cover = .fetching(url)
        Task {
            let data = try? await URLSession.shared.data(from: url).0
            guard case .fetching(url) = cover else { return }
            cover = data.flatMap(NSImage.init(data:)).map { .ready(url, Self.artwork($0)) } ?? .failed(url)
            told = nil
        }
    }

    /// MediaPlayer asks for the image on its own queue, so the handler must not
    /// belong to the main actor, as a closure written in here otherwise would.
    nonisolated static func artwork(_ image: NSImage) -> MPMediaItemArtwork {
        MPMediaItemArtwork(boundsSize: image.size) { _ in image }
    }
}
