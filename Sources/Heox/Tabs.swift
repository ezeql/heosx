import SwiftUI

// MARK: - Search and browse

struct SearchView: View {
    @Environment(AppModel.self) private var model
    @State private var query = ""
    @State private var link = ""
    /// The folders opened, deepest last. Searching starts over from the top.
    @State private var path: [Folder] = []
    @FocusState private var typing: Bool

    var body: some View {
        let offered = model.criteria[model.searchSource] ?? []
        let service = model.searchable.first { $0.id == model.searchSource }?.name ?? "TIDAL"
        let kind = offered.first { $0.id == model.searchCriterion }.map { plural($0.name) } ?? "Tracks"
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                if model.searchable.count > 1 {
                    Picker("Service", selection: chosenService) {
                        ForEach(model.searchable) { Text($0.name).tag($0.id) }
                    }
                    .labelsHidden().fixedSize()
                }
                TextField("\(kind) on \(service)", text: $query)
                    .textFieldStyle(.roundedBorder)
                    .focused($typing)
                    .onSubmit { Task { await model.search(query) } }
                if model.searching || model.searchCriterion == nil { ProgressView().controlSize(.small) }
            }
            if offered.count > 1 && path.isEmpty {
                Picker("Search for", selection: chosenCriterion) {
                    ForEach(offered, id: \.id) { Text(plural($0.name)).tag($0.id) }
                }
                .pickerStyle(.segmented).labelsHidden()
            }
            if let error = model.searchError {
                Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.red)
            }
            if let folder = path.last {
                HStack {
                    Button {
                        path.removeLast()
                    } label: {
                        Image(systemName: "chevron.left")
                    }
                    .help("Back")
                    Text(folder.name).font(.headline).lineLimit(1)
                    Spacer()
                    if folder.playable {
                        Button("Play") { Task { await model.play(folder) } }
                    }
                }
                BrowseView(folder: folder, open: open).id(folder)
            } else if query.isEmpty {
                ShelfList(open: open)
            } else {
                List(model.results) { EntryRow(entry: $0, open: open) }
                    .overlay {
                        if model.results.isEmpty && model.searchError == nil && !model.searching {
                            Text(
                                query.count < 2 ? "Search as you type, from two letters on" : "No \(kind.lowercased())"
                            )
                            .foregroundStyle(.secondary)
                        }
                    }
            }

            // Only at the top, so a folder or results get the room.
            if path.isEmpty && query.isEmpty { linkField }
        }
        .padding()
        .onChange(of: model.searchFocus) { typing = true }
        .onChange(of: query) { path = [] }
        .task(id: "\(model.scope)/\(query)") {
            // Two letters on, once typing pauses; Enter searches anything.
            guard query.trimmingCharacters(in: .whitespaces).count >= 2 || query.isEmpty else { return }
            try? await Task.sleep(for: .milliseconds(300))
            if !Task.isCancelled { await model.search(query) }
        }
    }

    @ViewBuilder private var linkField: some View {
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

    private var chosenService: Binding<Int> {
        Binding(
            get: { model.searchSource },
            set: { sid in
                path = []
                Task { await model.chooseSearch(source: sid) }
            })
    }

    private var chosenCriterion: Binding<Int> {
        Binding(
            get: { model.searchCriterion ?? 3 },
            set: { scid in
                path = []
                model.pickCriterion(scid)
            })
    }

    private func open(_ folder: Folder) { path.append(folder) }

    private func plural(_ name: String) -> String { name.hasSuffix("s") ? name : name + "s" }

    private func play() {
        Task { await model.play(link: link) }
    }
}

/// Before anything is typed: the sources to browse, HEOS favorites and what
/// played lately.
struct ShelfList: View {
    @Environment(AppModel.self) private var model
    let open: (Folder) -> Void

    var body: some View {
        let shelf = model.shelf.value ?? Shelf()
        List {
            if !model.browsable.isEmpty {
                Section("Browse") {
                    ForEach(model.browsable) { source in
                        Button {
                            open(Folder(source: source.id, name: source.name))
                        } label: {
                            HStack {
                                Text(source.name)
                                Spacer()
                                Image(systemName: "chevron.right").foregroundStyle(.secondary)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            if !shelf.favorites.isEmpty {
                Section("Favorites") { rows(shelf.favorites) }
            }
            if !shelf.recent.isEmpty {
                Section("Recently played") { rows(shelf.recent) }
            }
        }
        .overlay {
            if model.browsable.isEmpty && shelf.favorites.isEmpty && shelf.recent.isEmpty {
                if model.shelf.isLoading {
                    ProgressView()
                } else {
                    Text("Search as you type, from two letters on").foregroundStyle(.secondary)
                }
            }
        }
        .task { await model.loadShelf() }
    }

    private func rows(_ entries: [Entry]) -> some View {
        ForEach(entries) { EntryRow(entry: $0, open: open) }
    }
}

/// What a source or folder holds, fifty at a time.
struct BrowseView: View {
    @Environment(AppModel.self) private var model
    let folder: Folder
    let open: (Folder) -> Void
    @State private var page = Loadable<Page>.unloaded

    var body: some View {
        List {
            ForEach(page.value?.entries ?? []) { EntryRow(entry: $0, open: open) }
            if let next = page.value?.next {
                Button(page.isLoading ? "Loading…" : "More") { Task { await load(from: next) } }
                    .disabled(page.isLoading)
            }
        }
        .overlay {
            switch page {
            case .unloaded, .loading(previous: nil): ProgressView()
            case .failed(let reason): Text(reason).foregroundStyle(.secondary).padding()
            case .loaded(let shown) where shown.entries.isEmpty: Text("Nothing here").foregroundStyle(.secondary)
            case .loading, .loaded: EmptyView()
            }
        }
        .task { await load(from: 0) }
    }

    private func load(from start: Int) async {
        let before = start == 0 ? [] : page.value?.entries ?? []
        page.begin()
        do {
            let more = try await model.browse(folder, from: start)
            page = .loaded(Page(entries: before + more.entries, next: more.next))
        } catch {
            page = .failed(error.localizedDescription)
        }
    }
}

/// A folder opens on a click; a track, station or favorite plays from its
/// button or a double click. The menu says where in the queue it goes.
struct EntryRow: View {
    @Environment(AppModel.self) private var model
    let entry: Entry
    let open: (Folder) -> Void

    var body: some View {
        let folder: Folder? = if case .folder(let folder) = entry.kind { folder } else { nil }
        let queues: Bool =
            switch entry.kind {
            case .folder(let folder): folder.playable
            case .track: true
            case .station, .preset: false
            }
        HStack {
            Artwork(url: URL(string: entry.image), size: 40)
            VStack(alignment: .leading) {
                Text(entry.name).lineLimit(1)
                if !entry.detail.isEmpty {
                    Text(entry.detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer()
            if folder?.playable ?? true {
                Button {
                    Task { await model.play(entry) }
                } label: {
                    Image(systemName: "play.fill")
                }
                .buttonStyle(.borderless).help("Play now")
            }
            if folder != nil {
                Image(systemName: "chevron.right").foregroundStyle(.secondary)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture(count: folder == nil ? 2 : 1) {
            if let folder { open(folder) } else { Task { await model.play(entry) } }
        }
        .contextMenu {
            if queues {
                ForEach(AppModel.Placement.allCases, id: \.self) { placement in
                    Button(placement.label) { Task { await model.play(entry, placement) } }
                }
            }
        }
    }
}

// MARK: - Queue

/// The one question a view has open, if any: a name to type, or a yes to give.
enum Question: Equatable { case name, confirm }

extension Binding where Value == Question? {
    /// Whether this question is the open one, as an alert or dialog takes it.
    func shows(_ question: Question) -> Binding<Bool> {
        Binding<Bool>(
            get: { wrappedValue == question },
            set: { if !$0 && wrappedValue == question { wrappedValue = nil } })
    }
}

struct QueueView: View {
    @Environment(AppModel.self) private var model
    @State private var asking: Question?
    @State private var name = ""

    var body: some View {
        let items = model.queue.value ?? []
        let playing = model.shown?.now.queueID
        VStack(alignment: .leading) {
            HStack {
                Text(items.isEmpty ? "" : "\(items.count) in the queue").foregroundStyle(.secondary)
                if model.queue.isLoading { ProgressView().controlSize(.small) }
                Spacer()
                Button("Save as Playlist…") {
                    name = ""
                    asking = .name
                }
                .disabled(items.isEmpty)
                .help("Saved in HEOS, where the HEOS app lists it")
                Button("Clear", role: .destructive) { asking = .confirm }.disabled(items.isEmpty)
            }
            List {
                ForEach(items) { item in
                    HStack {
                        Text("\(item.id)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                            .frame(minWidth: 22, alignment: .trailing)
                        Artwork(url: URL(string: item.image), size: 36)
                        VStack(alignment: .leading) {
                            Text(item.song).lineLimit(1).fontWeight(item.id == playing ? .semibold : .regular)
                            Text([item.artist, item.album].filter { !$0.isEmpty }.joined(separator: " · "))
                                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Spacer()
                        if item.id == playing {
                            Image(systemName: "speaker.wave.2.fill").foregroundStyle(.tint).help("Playing")
                        }
                        Button {
                            if let index = items.firstIndex(of: item) {
                                Task { await model.removeFromQueue([index]) }
                            }
                        } label: {
                            Image(systemName: "xmark")
                        }
                        .buttonStyle(.borderless).help("Remove from the queue")
                    }
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) { Task { await model.playQueue(item) } }
                }
                .onMove { offsets, destination in Task { await model.moveInQueue(offsets, to: destination) } }
            }
            .overlay {
                switch model.queue {
                case .failed(let reason):
                    Label(reason, systemImage: "exclamationmark.triangle").foregroundStyle(.red)
                case .loaded([]):
                    Text("The queue is empty").foregroundStyle(.secondary)
                case .unloaded, .loading, .loaded:
                    EmptyView()
                }
            }
            Text("Double-click to play, drag to reorder.").font(.caption).foregroundStyle(.secondary)
        }
        .padding()
        .task(id: model.target?.playerID) { await model.loadQueue() }
        .alert("Save the queue as a HEOS playlist", isPresented: $asking.shows(.name)) {
            TextField("Name", text: $name)
            Button("Save") { Task { await model.saveQueue(as: name) } }
            Button("Cancel", role: .cancel) {}
        }
        .confirmationDialog("Clear the queue?", isPresented: $asking.shows(.confirm)) {
            Button("Clear", role: .destructive) { Task { await model.clearQueue() } }
        }
    }
}

// MARK: - Speakers

struct SpeakersView: View {
    @Environment(AppModel.self) private var model
    @State private var grouping = false

    var body: some View {
        VStack(alignment: .leading) {
            HStack {
                Spacer()
                Button("New Group…") { grouping = true }.disabled(model.players.count < 2)
                Button("Group All") { Task { await model.groupAll() } }.disabled(model.players.count < 2)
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
        .sheet(isPresented: $grouping) { GroupSheet() }
    }
}

/// A leader, whose music plays, and the speakers that join it.
struct GroupSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var leader: Int?
    @State private var members: Set<Int> = []

    var body: some View {
        let chosen = leader ?? model.players.first?.id
        Form {
            Picker("Music from", selection: Binding(get: { chosen }, set: { leader = $0 })) {
                ForEach(model.players) { Text($0.name).tag(Optional($0.id)) }
            }
            Section("Also playing it") {
                ForEach(model.players.filter { $0.id != chosen }) { player in
                    Toggle(
                        player.name,
                        isOn: Binding(
                            get: { members.contains(player.id) },
                            set: { if $0 { members.insert(player.id) } else { members.remove(player.id) } }))
                }
            }
        }
        .formStyle(.grouped)
        .frame(minWidth: 320, minHeight: 240)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            ToolbarItem(placement: .confirmationAction) {
                Button("Group") {
                    guard let chosen else { return }
                    let joining = members.filter { $0 != chosen }
                    Task { await model.group(leader: chosen, members: Array(joining)) }
                    dismiss()
                }
                .disabled(members.subtracting([chosen].compactMap { $0 }).isEmpty)
            }
        }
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
            let state =
                switch player.state {
                case .play: "Playing"
                case .pause: "Paused"
                case .stop: "Stopped"
                case .unknown: "Unknown"
                }
            tag(state, on: player.playing)
            Spacer()
            VolumeSlider(
                label: "\(player.name) volume", value: player.volume, muted: player.muted, limit: player.limit,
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
    @State private var asking: Question?
    @State private var newName = ""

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
                    asking = .name
                }
            }
            if let name = model.openPlaylist, let playlist = model.library.playlist(name) {
                HStack {
                    Text("\(playlist.items.count) tracks · \(clock(playlist.duration))").foregroundStyle(.secondary)
                    Spacer()
                    Button("Play") { Task { await model.play(playlist: name) } }.buttonStyle(.borderedProminent)
                        .disabled(playlist.items.isEmpty)
                    Button("Delete", role: .destructive) { asking = .confirm }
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
                .confirmationDialog("Delete '\(name)'?", isPresented: $asking.shows(.confirm)) {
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
        .alert("New playlist", isPresented: $asking.shows(.name)) {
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
                Through()
                switch model.account {
                case .unknown:
                    LabeledContent("Signed in as") { ProgressView().controlSize(.small) }
                case .signedIn(let username):
                    LabeledContent("Signed in as", value: username)
                    Button("Sign out") { Task { await model.signOut() } }
                case .signedOut:
                    TextField("Email", text: $email).textContentType(.username)
                    SecureField("Password", text: $password).textContentType(.password)
                    Button("Sign in") {
                        Task {
                            await model.signIn(email, password)
                            if case .signedIn = model.account { password = "" }
                        }
                    }
                }
            }
            Section("Music services") {
                if model.sources.isEmpty { Text("…").foregroundStyle(.secondary) }
                ForEach(model.sources.filter { $0.id < 1025 }) { source in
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
