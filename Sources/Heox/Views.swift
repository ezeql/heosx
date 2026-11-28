import AppKit
import SwiftUI

@main
struct HeoxApp: App {
    @State private var model = AppModel()

    var body: some Scene {
        Window("Heox", id: "main") {
            Root()
                .environment(model)
                .frame(minWidth: 420, maxWidth: 560, minHeight: 760)
                .task {
                    guard model.status == .idle else { return }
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
        default:
            ProgressView("Looking for HEOS speakers…")
        }
    }
}

struct Main: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(spacing: 0) {
            NowPlayingView().padding(.horizontal).padding(.vertical, 10)
            Divider()
            TabView {
                Tab("Search", systemImage: "magnifyingglass") { SearchView() }
                Tab("Speakers", systemImage: "hifispeaker.2") { SpeakersView() }
                Tab("Playlists", systemImage: "music.note.list") { PlaylistsView() }
                Tab("Account", systemImage: "person.crop.circle") { AccountView() }
            }
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) { Through() }
            ToolbarItem(placement: .status) {
                let connected = model.status == .connected
                Label(connected ? "Connected" : "Reconnecting…", systemImage: "circle.fill")
                    .labelStyle(.titleAndIcon)
                    .foregroundStyle(connected ? .green : .orange)
                    .font(.caption)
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
            HStack(spacing: 20) {
                let playing = model.shown?.playing == true
                control("backward.fill", "Previous") { await model.transport(.previous) }
                control(playing ? "pause.fill" : "play.fill", playing ? "Pause" : "Play") {
                    await model.transport(playing ? .pause : .play)
                }
                .font(.title)
                control("forward.fill", "Next") { await model.transport(.next) }
                control("stop.fill", "Stop") { await model.transport(.stop) }
            }
            .font(.title3)
            if let master = model.master {
                VolumeSlider(
                    label: "Volume", value: master.volume, muted: master.muted,
                    set: { level in Task { await model.setVolume(level) } },
                    toggleMute: { Task { await model.toggleMute() } }
                )
                .frame(maxWidth: 280)
            }
        }
    }

    private func control(_ symbol: String, _ label: String, _ action: @escaping () async -> Void) -> some View {
        Button {
            Task { await action() }
        } label: {
            Image(systemName: symbol)
        }
        .buttonStyle(.borderless)
        .help(label)
        .accessibilityLabel(label)
    }
}

/// Position and length. A URL stream's position is our own estimate (~), and a
/// stream without a length has nowhere to seek to.
struct ProgressRow: View {
    @Environment(AppModel.self) private var model
    let progress: (position: Double, duration: Double?, estimated: Bool)?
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

struct VolumeSlider: View {
    let label: String
    let value: Int
    let muted: Bool
    let set: (Int) -> Void
    let toggleMute: () -> Void
    @State private var editing: Double?

    var body: some View {
        HStack {
            Button(action: toggleMute) { Image(systemName: muted ? "speaker.slash.fill" : "speaker.wave.2.fill") }
                .buttonStyle(.borderless)
                .help(muted ? "Unmute" : "Mute")
                .accessibilityLabel(muted ? "Unmute" : "Mute")
            Slider(value: Binding(get: { editing ?? Double(value) }, set: { editing = $0 }), in: 0...100) { active in
                guard !active, let level = editing else { return }
                set(Int(level.rounded()))
                editing = nil
            }
            .accessibilityLabel(label)
            Text("\(Int((editing ?? Double(value)).rounded()))").monospacedDigit().frame(
                width: 28, alignment: .trailing)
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

// MARK: - Search

struct SearchView: View {
    @Environment(AppModel.self) private var model
    @State private var query = ""
    @State private var link = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                TextField("Tracks on TIDAL", text: $query)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { Task { await model.search(query) } }
                if model.searching { ProgressView().controlSize(.small) }
            }
            ForEach(model.searchErrors, id: \.self) {
                Label($0, systemImage: "exclamationmark.triangle").foregroundStyle(.red)
            }
            List(model.hits) { hit in
                HStack {
                    Artwork(url: URL(string: hit.image), size: 40)
                    VStack(alignment: .leading) {
                        Text(hit.title).lineLimit(1)
                        Text([hit.artist, hit.album].filter { !$0.isEmpty }.joined(separator: " · "))
                            .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer()
                    Button {
                        Task { await model.play(hit) }
                    } label: {
                        Image(systemName: "play.fill")
                    }
                    .buttonStyle(.borderless).help("Play now")
                }
                .contentShape(Rectangle())
                .onTapGesture(count: 2) { Task { await model.play(hit) } }
            }
            .overlay {
                if model.hits.isEmpty && model.searchErrors.isEmpty {
                    Text(query.isEmpty ? "Search as you type, from two letters on" : "No tracks").foregroundStyle(
                        .secondary)
                }
            }

            Text("Play a link").font(.headline)
            HStack {
                TextField("Paste a link", text: $link).textFieldStyle(.roundedBorder).onSubmit(play)
                Button("Play", action: play).buttonStyle(.borderedProminent)
                Button {
                    Task { if let name = model.openPlaylist { await model.add(link: link, to: name) } }
                } label: {
                    Image(systemName: "plus")
                }
                .disabled(model.openPlaylist == nil || link.isEmpty)
                .help(model.openPlaylist.map { "Add to \($0)" } ?? "Open a playlist to add links to it")
            }
            Text("Single tracks only: sets and playlists can't be played yet.").font(.caption).foregroundStyle(
                .secondary)
        }
        .padding()
        .task(id: query) {
            // Two letters on, once typing pauses; Enter searches anything.
            guard query.trimmingCharacters(in: .whitespaces).count >= 2 || query.isEmpty else { return }
            try? await Task.sleep(for: .milliseconds(300))
            if !Task.isCancelled { await model.search(query) }
        }
    }

    private func play() {
        Task { await model.play(link: link) }
    }
}

// MARK: - Speakers

struct SpeakersView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading) {
            HStack {
                Spacer()
                Button("Group all") { Task { await model.groupAll() } }.disabled(model.players.count < 2)
                Button("Ungroup") { Task { await model.ungroup() } }.disabled(model.groups.isEmpty)
            }
            List(model.players) { player in SpeakerRow(player: player) }
                .overlay {
                    if model.players.isEmpty {
                        Text("No speakers answered. Check that they are on and on this network.").foregroundStyle(
                            .secondary)
                    }
                }
        }
        .padding()
    }
}

struct SpeakerRow: View {
    @Environment(AppModel.self) private var model
    let player: Player

    var body: some View {
        let target = model.target
        let isTarget = target.map { !$0.isGroup && $0.playerID == player.id } ?? false
        let group = model.groups.first { $0.leader == player.id || $0.members.contains(player.id) }
        HStack {
            // With several ungrouped speakers there is no default: this is how
            // you say which one the controls act on. Again, and it lets go.
            Button {
                model.pin(isTarget && model.pinned != nil ? nil : player.id)
            } label: {
                Label(player.name, systemImage: isTarget ? "largecircle.fill.circle" : "circle")
            }
            .buttonStyle(.borderless)
            .help(
                isTarget && model.pinned != nil
                    ? "Playing here: click to go back to choosing automatically" : "Play here")
            if let group { tag(group.leader == player.id ? "\(group.name) · leader" : group.name) }
            tag(
                ["play": "Playing", "pause": "Paused", "stop": "Stopped"][player.state] ?? player.state,
                on: player.playing)
            Spacer()
            VolumeSlider(
                label: "\(player.name) volume", value: player.volume, muted: player.muted,
                set: { level in Task { await model.setVolume(level, player: player.id) } },
                toggleMute: { Task { await model.toggleMute(player: player.id) } }
            )
            .frame(width: 200)
        }
    }

    private func tag(_ text: String, on: Bool = false) -> some View {
        Text(text).font(.caption)
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(on ? AnyShapeStyle(.green.opacity(0.25)) : AnyShapeStyle(.quaternary), in: .capsule)
    }
}

// MARK: - Playlists

struct PlaylistsView: View {
    @Environment(AppModel.self) private var model
    @State private var naming = false
    @State private var newName = ""
    @State private var deleting = false

    var body: some View {
        @Bindable var model = model
        VStack(alignment: .leading) {
            HStack {
                if !model.library.all.isEmpty {
                    Picker("Playlist", selection: $model.openPlaylist) {
                        ForEach(model.library.all) { Text($0.name).tag(Optional($0.name)) }
                    }
                    .labelsHidden()
                }
                Spacer()
                Button("New", systemImage: "plus") {
                    newName = ""
                    naming = true
                }
            }
            if let name = model.openPlaylist, let playlist = model.library.playlist(name) {
                HStack {
                    Text("\(playlist.items.count) tracks · \(clock(playlist.duration))").foregroundStyle(.secondary)
                    Spacer()
                    Button("Play") { Task { await model.play(playlist: name) } }.buttonStyle(.borderedProminent)
                        .disabled(playlist.items.isEmpty)
                    Button("Delete", role: .destructive) { deleting = true }
                }
                List {
                    ForEach(playlist.items, id: \.url) { item in
                        HStack {
                            Artwork(url: item.image.flatMap(URL.init(string:)), size: 36)
                            VStack(alignment: .leading) {
                                Text(item.title).lineLimit(1)
                                if let artist = item.artist { Text(artist).font(.caption).foregroundStyle(.secondary) }
                            }
                            Spacer()
                            if let duration = item.duration { Text(clock(duration)).font(.caption.monospacedDigit()) }
                            Button {
                                Task { await model.play(link: item.url) }
                            } label: {
                                Image(systemName: "play.fill")
                            }
                            .buttonStyle(.borderless).help("Play this one")
                            Button {
                                if let index = playlist.items.firstIndex(of: item) {
                                    model.removeItems([index], from: name)
                                }
                            } label: {
                                Image(systemName: "xmark")
                            }
                            .buttonStyle(.borderless).help("Remove")
                        }
                    }
                    .onMove { model.moveItems($0, to: $1, in: name) }
                }
                .overlay {
                    if playlist.items.isEmpty {
                        Text("Empty. Paste a link under Search and add it with +.").foregroundStyle(.secondary)
                    }
                }
                .confirmationDialog("Delete '\(name)'?", isPresented: $deleting) {
                    Button("Delete", role: .destructive) { model.deletePlaylist(name) }
                }
            } else {
                ContentUnavailableView(
                    "No playlists yet", systemImage: "music.note.list",
                    description: Text("Lists of links, kept on this Mac and shared with heoscli."))
            }
        }
        .padding()
        .onAppear { if model.openPlaylist == nil { model.openPlaylist = model.library.all.first?.name } }
        .alert("New playlist", isPresented: $naming) {
            TextField("Name", text: $newName)
            Button("Create") { model.createPlaylist(newName) }
            Button("Cancel", role: .cancel) {}
        }
    }
}

// MARK: - Account

struct AccountView: View {
    @Environment(AppModel.self) private var model
    @State private var email = ""
    @State private var password = ""

    var body: some View {
        Form {
            Section("HEOS account") {
                if let username = model.username {
                    LabeledContent("Signed in as", value: username)
                    Button("Sign out") { Task { await model.signOut() } }
                } else {
                    TextField("Email", text: $email).textContentType(.username)
                    SecureField("Password", text: $password).textContentType(.password)
                    Button("Sign in") {
                        Task {
                            await model.signIn(email, password)
                            if model.username != nil { password = "" }
                        }
                    }
                }
            }
            Section("Music services") {
                if model.sources.isEmpty { Text("…").foregroundStyle(.secondary) }
                ForEach(model.sources) { source in
                    LabeledContent(source.name) {
                        Text(
                            source.available ? (source.account.isEmpty ? "Available" : source.account) : "Not available"
                        )
                        .foregroundStyle(source.available ? .primary : .secondary)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .task { await model.refreshAccount() }
    }
}
