import Foundation
import Observation
import SwiftUI

/// An error whose message is meant for the person reading it.
struct Failure: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// The first capture group of pattern in text.
func match(_ pattern: String, _ text: String, _ options: NSRegularExpression.Options = []) -> String? {
    guard let regex = try? NSRegularExpression(pattern: pattern, options: options),
        let found = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text))
    else { return nil }
    let group = found.numberOfRanges > 1 ? 1 : 0
    return Range(found.range(at: group), in: text).map { String(text[$0]) }
}

/// Every whole match of pattern in text.
func matches(_ pattern: String, _ text: String) -> [String] {
    guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
    return regex.matches(in: text, range: NSRange(text.startIndex..., in: text))
        .compactMap { Range($0.range, in: text).map { String(text[$0]) } }
}

/// heoscli's files live in ~/.config/heoscli, in the same formats the Python
/// heoscli and heos-ui use, so all three share them.
enum Config {
    /// Under HOME, as the Python tools read it (and the end-to-end test sets it).
    static func url(_ name: String) -> URL {
        let home = ProcessInfo.processInfo.environment["HOME"].map { URL(filePath: $0) }
        return (home ?? FileManager.default.homeDirectoryForCurrentUser).appending(path: ".config/heoscli/\(name)")
    }

    /// Written to a sibling and renamed into place, so a crash never leaves half a file.
    static func write(_ data: Data, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}

// MARK: - Playlists

/// This tool's own lists of links, unrelated to HEOS playlists. Same file
/// and schema as heoscli: {"playlists": {name: [item]}}, nulls spelled out.
struct PlaylistItem: Codable, Hashable, Sendable {
    var url: String
    var title: String
    var artist: String?
    var duration: Double?
    var image: String?

    private enum CodingKeys: String, CodingKey { case url, title, artist, duration, image }

    init(url: String, title: String, artist: String? = nil, duration: Double? = nil, image: String? = nil) {
        (self.url, self.title, self.artist, self.duration, self.image) = (url, title, artist, duration, image)
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        url = try c.decodeIfPresent(String.self, forKey: .url) ?? ""
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        artist = try c.decodeIfPresent(String.self, forKey: .artist)
        duration = try c.decodeIfPresent(Double.self, forKey: .duration)
        image = try c.decodeIfPresent(String.self, forKey: .image)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(url, forKey: .url)
        try c.encode(title, forKey: .title)
        try c.encode(artist, forKey: .artist)
        try c.encode(duration, forKey: .duration)
        try c.encode(image, forKey: .image)
    }
}

struct Playlist: Identifiable, Sendable {
    var name: String
    var items: [PlaylistItem]
    var id: String { name }
    var duration: Double { items.compactMap(\.duration).reduce(0, +) }
    var image: String? { items.compactMap(\.image).first { !$0.isEmpty } }
}

@MainActor @Observable
final class Library {
    private(set) var all: [Playlist] = []
    private let file: URL

    init(file: URL = Config.url("playlists.json")) {
        self.file = file
        // A corrupt file must not break anything: it starts empty and the next save rewrites it.
        struct File: Decodable { let playlists: [String: [PlaylistItem]] }
        guard let data = try? Data(contentsOf: file), let saved = try? JSONDecoder().decode(File.self, from: data)
        else { return }
        all = saved.playlists.map { name, items in
            Playlist(
                name: name,
                items: items.filter { !$0.url.isEmpty }.map {
                    var item = $0
                    if item.title.isEmpty { item.title = item.url }
                    return item
                })
        }.sorted { $0.name < $1.name }
    }

    func create(_ name: String) throws {
        let clean = name.trimmingCharacters(in: .whitespaces)
        guard !clean.isEmpty else { throw Failure("A playlist needs a name") }
        guard index(clean) == nil else { throw Failure("A playlist named '\(clean)' already exists") }
        all.append(Playlist(name: clean, items: []))
        all.sort { $0.name < $1.name }
        save()
    }

    func delete(_ name: String) throws {
        all.remove(at: try existing(name))
        save()
    }

    func add(_ name: String, _ item: PlaylistItem) throws {
        let i = try existing(name)
        guard !all[i].items.contains(where: { $0.url == item.url }) else {
            throw Failure("'\(item.title)' is already in '\(all[i].name)'")
        }
        all[i].items.append(item)
        save()
    }

    func remove(_ name: String, at offsets: IndexSet) throws {
        let i = try existing(name)
        all[i].items.remove(atOffsets: offsets)
        save()
    }

    func move(_ name: String, from offsets: IndexSet, to destination: Int) throws {
        let i = try existing(name)
        all[i].items.move(fromOffsets: offsets, toOffset: destination)
        save()
    }

    func playlist(_ name: String) -> Playlist? { index(name).map { all[$0] } }

    private func index(_ name: String) -> Int? {
        let wanted = name.trimmingCharacters(in: .whitespaces).lowercased()
        return all.firstIndex { $0.name.lowercased() == wanted }
    }

    private func existing(_ name: String) throws -> Int {
        guard let i = index(name) else {
            let known = all.isEmpty ? "none yet" : all.map(\.name).joined(separator: ", ")
            throw Failure("No playlist named '\(name)'. Existing: \(known)")
        }
        return i
    }

    private func save() {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let file = ["playlists": Dictionary(uniqueKeysWithValues: all.map { ($0.name, $0.items) })]
        if let data = try? encoder.encode(file) { try? Config.write(data, to: self.file) }
    }
}

// MARK: - Search cache

/// One track a search found, as searches.json keeps it: a media id on the
/// service, not a URL.
struct Hit: Codable, Hashable, Identifiable, Sendable {
    var source: Int
    var service: String
    var mid: String
    var title: String
    var artist: String
    var album: String
    var image: String
    var id: String { "\(source):\(mid)" }
}

extension Hit {
    init?(_ entry: Entry, service: String) {
        guard case .track(let mid) = entry.kind else { return nil }
        self.init(
            source: entry.source, service: service, mid: mid, title: entry.name, artist: entry.artist,
            album: entry.album, image: entry.image)
    }
}

extension Entry {
    /// A track an earlier search found, as the search would list it now.
    init(_ hit: Hit, at index: Int) {
        id = "\(hit.source)//\(index)"
        source = hit.source
        parent = ""
        kind = .track(mid: hit.mid)
        name = hit.title
        artist = hit.artist
        album = hit.album
        image = hit.image
    }
}

/// What searches found, for a week and between runs, in searches.json next to
/// the config (shared with heos-ui). Failed searches are not kept, so signing
/// in shows on the next try.
///
/// ponytail: the whole file is rewritten on every miss; one file per entry if
/// the cap ever has to grow by much.
@MainActor
final class SearchCache {
    private struct Entry: Codable {
        var at: Date
        var hits: [Hit]
    }

    static let ttl: TimeInterval = 7 * 24 * 3600
    static let cap = 300
    private let file: URL
    private var entries: [String: Entry]

    init(file: URL = Config.url("searches.json")) {
        self.file = file
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            // Go writes RFC 3339 with nanoseconds; the fraction is dropped,
            // which a week-long expiry does not miss.
            let text = try decoder.singleValueContainer().decode(String.self)
            let plain = text.replacingOccurrences(of: #"\.\d+"#, with: "", options: .regularExpression)
            guard let date = ISO8601DateFormatter().date(from: plain) else {
                throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: text))
            }
            return date
        }
        entries = (try? Data(contentsOf: file)).flatMap { try? decoder.decode([String: Entry].self, from: $0) } ?? [:]
    }

    /// Services ignore case and extra spaces, so those make no different search.
    static func key(_ source: Int, _ query: String) -> String {
        "\(source):" + query.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    func get(_ key: String) -> [Hit]? {
        guard let entry = entries[key], Date().timeIntervalSince(entry.at) <= Self.ttl else { return nil }
        return entry.hits
    }

    func put(_ key: String, _ hits: [Hit]) {
        entries[key] = Entry(at: Date(), hits: hits)
        entries = entries.filter { Date().timeIntervalSince($0.value.at) <= Self.ttl }
        let extra = entries.count - Self.cap
        if extra > 0 {
            for old in entries.sorted(by: { $0.value.at < $1.value.at }).prefix(extra) { entries[old.key] = nil }
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        if let data = try? encoder.encode(entries) { try? Config.write(data, to: file) }
    }
}
