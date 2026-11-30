import AppKit
import SwiftUI

@main
struct HeosxApp: App {
    @State private var model = AppModel()

    var body: some Scene {
        Window("Heosx", id: "main") {
            Root()
                .environment(model)
                .frame(minWidth: 420, maxWidth: 560, minHeight: 760)
                .task {
                    guard case .idle = model.status else { return }
                    NSApplication.shared.activate()
                    // A conversion must not outlive the app that serves it.
                    let streams = model.streams
                    NotificationCenter.default.addObserver(
                        forName: NSApplication.willTerminateNotification,
                        object: nil, queue: nil
                    ) { _ in streams.stop() }
                    await model.start()
                }
        }
        .windowResizability(.contentSize)
        .defaultSize(width: 460, height: 860)
        .commands { PlaybackCommands(model: model) }
    }
}

/// The Playback menu. Play/Pause has no key here: Space is caught in Remote,
/// so typing a space in a field still types one.
struct PlaybackCommands: Commands {
    let model: AppModel

    var body: some Commands {
        CommandMenu("Playback") {
            Button(model.shown?.playing == true ? "Pause" : "Play") { Task { await model.togglePlay() } }
            Button("Next") {
                unlessTyping(#selector(NSResponder.moveToRightEndOfLine(_:))) { await model.transport(.next) }
            }
            .keyboardShortcut(.rightArrow)
            Button("Previous") {
                unlessTyping(#selector(NSResponder.moveToLeftEndOfLine(_:))) { await model.transport(.previous) }
            }
            .keyboardShortcut(.leftArrow)
            Divider()
            Button("Volume Up") {
                unlessTyping(#selector(NSResponder.moveToBeginningOfDocument(_:))) { await model.stepVolume(by: 5) }
            }
            .keyboardShortcut(.upArrow)
            Button("Volume Down") {
                unlessTyping(#selector(NSResponder.moveToEndOfDocument(_:))) { await model.stepVolume(by: -5) }
            }
            .keyboardShortcut(.downArrow)
            Divider()
            Button(model.mode?.shuffle == true ? "Shuffle Off" : "Shuffle On") {
                Task { await model.toggleShuffle() }
            }
            Button("Repeat: \(repeatLabel(model.mode?.repeating.next ?? .all))") {
                Task { await model.cycleRepeat() }
            }
            Divider()
            Button("Search") { model.focusSearch() }.keyboardShortcut("f")
        }
    }

    private func repeatLabel(_ mode: PlayMode.Repeat) -> String {
        switch mode {
        case .off: "Off"
        case .all: "All"
        case .one: "One"
        }
    }

    /// ⌘ and an arrow move the caret while a field is being typed in; only
    /// otherwise do they drive playback.
    @MainActor
    private func unlessTyping(_ edit: Selector, _ action: @escaping @MainActor () async -> Void) {
        if let editor = NSApp.keyWindow?.firstResponder as? NSTextView {
            editor.doCommand(by: edit)
        } else {
            Task { await action() }
        }
    }
}

struct Root: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if model.heos == nil { Setup() } else { Main() }
    }
}

/// Before any speaker answers: searching, or why not, and a way to name one.
struct Setup: View {
    @Environment(AppModel.self) private var model
    @State private var host = ""

    var body: some View {
        switch model.status {
        case .failed(let reason):
            ContentUnavailableView {
                Label("No speaker", systemImage: "hifispeaker.badge.exclamationmark")
            } description: {
                Text(reason)
            } actions: {
                TextField("Speaker IP address (optional)", text: $host)
                    .textFieldStyle(.roundedBorder).frame(maxWidth: 260)
                    .onSubmit { Task { await model.start(host: host) } }
                Button("Try again") { Task { await model.start(host: host) } }
                    .buttonStyle(.borderedProminent)
            }
        case .connecting(let host):
            ProgressView("Connecting to \(host)…")
        case .idle, .searching, .online, .reconnecting, .rediscovering:
            ProgressView("Looking for HEOS speakers…")
        }
    }
}

struct Main: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        VStack(spacing: 0) {
            NowPlayingView().padding(.horizontal).padding(.vertical, 10)
            Divider()
            TabView(selection: $model.pane) {
                Tab("Search", systemImage: "magnifyingglass", value: .search) { SearchView() }
                Tab("Queue", systemImage: "list.number", value: .queue) { QueueView() }
                Tab("Speakers", systemImage: "hifispeaker.2", value: .speakers) { SpeakersView() }
                Tab("Playlists", systemImage: "music.note.list", value: .playlists) { PlaylistsView() }
                Tab("Account", systemImage: "person.crop.circle", value: .account) { AccountView() }
            }
        }
        .toolbar {
            ToolbarItem(placement: .status) {
                let (text, color): (String, Color) =
                    switch model.status {
                    case .online: ("Connected", .green)
                    case .reconnecting: ("Reconnecting…", .orange)
                    case .rediscovering: ("Looking for the speakers…", .orange)
                    case .idle, .searching, .connecting, .failed: ("Not connected", .secondary)
                    }
                Image(systemName: "circle.fill").font(.caption2).foregroundStyle(color)
                    .help(text).accessibilityLabel(text)
            }
        }
        .overlay(alignment: .bottom) { FlashView() }
    }
}

/// Any speaker drives the whole system, but each keeps its own HEOS sign-in:
/// with more than one, this picks the one the app talks through.
struct Through: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if model.players.count > 1 {
            Picker(
                "Talk through",
                selection: Binding(
                    get: { model.via ?? -1 },
                    set: { id in Task { await model.talk(through: id) } })
            ) {
                if model.via == nil { Text(model.heos?.host ?? "").tag(-1) }
                ForEach(model.players) { Text($0.name).tag($0.id) }
            }
            .help("Speaker this app connects through")
        }
    }
}

struct FlashView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if let flash = model.flash {
            Label(flash.text, systemImage: flash.error ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .padding(.horizontal, 14).padding(.vertical, 8)
                .background(
                    flash.error ? AnyShapeStyle(.red.opacity(0.9)) : AnyShapeStyle(.regularMaterial), in: .capsule
                )
                .foregroundStyle(flash.error ? .white : .primary)
                .padding()
                .onTapGesture { model.flash = nil }
                .task(id: flash.id) {
                    try? await Task.sleep(for: .seconds(flash.error ? 8 : 4))
                    if !Task.isCancelled { model.flash = nil }
                }
        }
    }
}

// MARK: - Now playing

struct NowPlayingView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let display = model.display
        VStack(spacing: 10) {
            Artwork(url: display.image, size: 280)
            VStack(spacing: 4) {
                Text(display.title).font(.title2.bold()).lineLimit(2)
                if !display.artist.isEmpty { Text(display.artist).foregroundStyle(.secondary) }
                if let quality = model.quality {
                    HStack(spacing: 6) {
                        if !quality.badge.isEmpty {
                            Text(quality.badge).font(.caption2.bold())
                                .padding(.horizontal, 5).padding(.vertical, 1)
                                .overlay(RoundedRectangle(cornerRadius: 3).stroke())
                        }
                        Text(quality.detail)
                    }
                    .font(.caption).foregroundStyle(.secondary)
                }
                if let target = model.target {
                    Text("on \(target.description)").font(.caption).foregroundStyle(.secondary)
                }
            }
            .multilineTextAlignment(.center)
            TimelineView(.periodic(from: .now, by: 1)) { context in
                ProgressRow(progress: model.progress(at: context.date))
            }
            .frame(maxWidth: 280)
            HStack(spacing: 18) {
                let playing = model.shown?.playing == true
                let mode = model.mode ?? PlayMode()
                control("shuffle", mode.shuffle ? "Shuffle is on" : "Shuffle", on: mode.shuffle) {
                    await model.toggleShuffle()
                }
                control("backward.fill", "Previous") { await model.transport(.previous) }
                control(playing ? "pause.fill" : "play.fill", playing ? "Pause" : "Play") {
                    await model.transport(playing ? .pause : .play)
                }
                .font(.title)
                control("forward.fill", "Next") { await model.transport(.next) }
                control("stop.fill", "Stop") { await model.transport(.stop) }
                let repeating =
                    switch mode.repeating {
                    case .off: "Repeat"
                    case .all: "Repeating all"
                    case .one: "Repeating this track"
                    }
                control(mode.repeating == .one ? "repeat.1" : "repeat", repeating, on: mode.repeating != .off) {
                    await model.cycleRepeat()
                }
            }
            .font(.title3)
            if let master = model.master {
                VolumeSlider(
                    label: "Volume", value: master.volume, muted: master.muted, limit: master.limit,
                    set: { level in Task { await model.setVolume(level) } },
                    toggleMute: { Task { await model.toggleMute() } }
                )
                .frame(maxWidth: 280)
            }
        }
    }

    private func control(
        _ symbol: String, _ label: String, on: Bool? = nil, _ action: @escaping () async -> Void
    ) -> some View {
        Button {
            Task { await action() }
        } label: {
            Image(systemName: symbol)
        }
        .buttonStyle(.borderless)
        .foregroundStyle(on == true ? AnyShapeStyle(.tint) : AnyShapeStyle(on == nil ? .primary : .secondary))
        .help(label)
        .accessibilityLabel(label)
    }
}

/// Position and length. A URL stream's position is our own estimate (~), and a
/// stream without a length has nowhere to seek to.
struct ProgressRow: View {
    @Environment(AppModel.self) private var model
    let progress: Progress?
    /// Where the knob is while it is held; nil when it follows playback.
    @State private var dragging: Double?

    var body: some View {
        if let progress, let duration = progress.duration {
            let position = dragging ?? progress.position
            VStack(spacing: 2) {
                Slider(value: Binding(get: { position }, set: { dragging = $0 }), in: 0...max(duration, 1)) { editing in
                    guard !editing, let target = dragging else { return }
                    Task {
                        await model.seek(to: target)
                        dragging = nil
                    }
                }
                .help("Drag to move within the track")
                HStack {
                    Text(clock(position) + (progress.estimated ? " ~" : ""))
                    Spacer()
                    Text("-" + clock(duration - position))
                }
                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
        } else if let progress {
            Text(clock(progress.position) + (progress.estimated ? " ~" : ""))
                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        }
    }
}

/// A level that is sent as the knob moves, each whole step once; the model
/// keeps that to one command on the wire at a time.
struct VolumeSlider: View {
    let label: String
    let value: Int
    let muted: Bool
    var limit = 100
    let set: (Int) -> Void
    let toggleMute: () -> Void
    /// Where the knob is while it is held; nil when it follows the speaker.
    @State private var editing: Double?

    var body: some View {
        let shown = editing ?? Double(value)
        HStack {
            Button(action: toggleMute) { Image(systemName: muted ? "speaker.slash.fill" : "speaker.wave.2.fill") }
                .buttonStyle(.borderless)
                .help(muted ? "Unmute" : "Mute")
                .accessibilityLabel(muted ? "Unmute" : "Mute")
            Slider(
                value: Binding(
                    get: { shown },
                    set: { new in
                        editing = new
                        if Int(new.rounded()) != Int(shown.rounded()) { set(Int(new.rounded())) }
                    }),
                in: 0...Double(max(limit, 1))
            ) { active in
                if !active { editing = nil }
            }
            .accessibilityLabel(label)
            .help(limit < 100 ? "Limited to \(limit) in the HEOS app" : "")
            Text("\(Int(shown.rounded()))").monospacedDigit().frame(width: 28, alignment: .trailing)
        }
    }
}

struct Artwork: View {
    let url: URL?
    let size: CGFloat

    var body: some View {
        AsyncImage(url: url) { image in
            image.resizable().scaledToFill()
        } placeholder: {
            Image(systemName: "music.note").font(.system(size: size / 3)).foregroundStyle(.tertiary)
                .frame(maxWidth: .infinity, maxHeight: .infinity).background(.quaternary)
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: size / 12))
    }
}

func clock(_ seconds: Double) -> String {
    let total = max(Int(seconds), 0)
    return total >= 3600
        ? String(format: "%d:%02d:%02d", total / 3600, total / 60 % 60, total % 60)
        : String(format: "%d:%02d", total / 60, total % 60)
}
