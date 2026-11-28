import Foundation
import Network

// The HEOS CLI protocol: one TCP connection to any speaker of the system, on
// port 1255. Commands go out as "heos://group/command?key=value\r\n" and come
// back as one JSON object per line; events arrive on the same socket.

/// One line from the device: a command response or an event.
struct HEOSMessage: @unchecked Sendable {  // payload is read-only JSON
    let command: String
    let ok: Bool
    let params: [String: String]
    let payload: Any?

    init?(line: Data) {
        guard let root = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
            let heos = root["heos"] as? [String: Any]
        else { return nil }
        command = heos["command"] as? String ?? ""
        // Events carry no result field at all.
        let result = heos["result"] as? String ?? ""
        ok = result.isEmpty || result == "success"
        params = Self.parse(heos["message"] as? String ?? "")
        payload = root["payload"]
    }

    /// The "message" field: a query string whose flags ("signed_in") have no value.
    static func parse(_ message: String) -> [String: String] {
        var params: [String: String] = [:]
        for pair in message.split(separator: "&") {
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            params[unescape(parts[0])] = parts.count > 1 ? unescape(parts[1]) : ""
        }
        return params
    }

    /// Query unescaping, '+' as a space included, keeping a bad escape verbatim.
    static func unescape<S: StringProtocol>(_ value: S) -> String {
        let spaced = value.replacingOccurrences(of: "+", with: " ")
        return spaced.removingPercentEncoding ?? spaced
    }

    var list: [[String: Any]] { payload as? [[String: Any]] ?? [] }
    var object: [String: Any] { payload as? [String: Any] ?? [:] }
    func int(_ key: String) -> Int? { params[key].flatMap(Double.init).map { Int($0) } }
}

extension Dictionary where Key == String, Value == Any {
    /// Payload fields arrive as strings or numbers, whichever the firmware felt like.
    func str(_ key: String) -> String {
        switch self[key] {
        case let value as String: value
        case let value as NSNumber: value.stringValue
        default: ""
        }
    }

    func int(_ key: String) -> Int? {
        switch self[key] {
        case let value as NSNumber: value.intValue
        case let value as String: Double(value).map { Int($0) }
        default: nil
        }
    }
}

enum HEOSError: LocalizedError {
    case notConnected
    case timeout(String)
    case failed(command: String, id: Int, text: String, system: Int?)

    /// The codes that mean nobody is signed in, to HEOS or to the service.
    var isAuthentication: Bool {
        guard case .failed(_, let id, _, let system) = self else { return false }
        return id == 12 ? (system == -1063 || system == -1056) : [6, 8, 10].contains(id)
    }

    var errorDescription: String? {
        switch self {
        case .notConnected: "Lost the connection to the HEOS system; it should come back on its own"
        case .timeout(let command): "The speaker did not answer \(command) in time"
        case .failed(_, _, let text, let system): system.map { "\(text) \($0)" } ?? text
        }
    }
}

actor HEOS {
    enum Event: Sendable {
        case connected, disconnected
        case message(HEOSMessage)
    }

    nonisolated let host: String
    /// Every (re)connection, every drop and every device event, in socket order.
    nonisolated let events: AsyncStream<Event>
    private let sink: AsyncStream<Event>.Continuation

    private var connection: NWConnection?
    private var buffer = Data()
    private var closed = false
    private var lastActivity = Date()
    private var heartbeat: Task<Void, Never>?
    private var debouncers: [String: Task<Void, Never>] = [:]

    // The protocol has no sequence ids, so one command is in flight at a time
    // and its reply is recognized by name and by the ids it echoes.
    private var busy = false
    private var queue: [CheckedContinuation<Void, Never>] = []
    private var pending: Pending?
    private var sequence = 0

    private struct Pending {
        let id: Int
        let command: String
        let params: [String: String]
        let reply: CheckedContinuation<HEOSMessage, Error>
    }

    init(host: String) {
        self.host = host
        (events, sink) = AsyncStream.makeStream()
    }

    func connect() async throws {
        attach(try await Net.open(host, port: 1255, timeout: 15))
    }

    /// Closes for good: no reconnect, and the event stream ends.
    func close() {
        closed = true
        heartbeat?.cancel()
        connection?.cancel()
        connection = nil
        fail(pending?.id ?? -1, HEOSError.notConnected)
        sink.finish()
    }

    // MARK: commands

    func command(_ name: String, _ params: [String: String] = [:]) async throws -> HEOSMessage {
        await acquire()
        defer { release() }
        guard let connection else { throw HEOSError.notConnected }
        sequence += 1
        let id = sequence
        lastActivity = Date()
        let line = Data((Self.uri(name, params) + "\r\n").utf8)
        let reply = try await withCheckedThrowingContinuation { reply in
            pending = Pending(id: id, command: name, params: params, reply: reply)
            connection.send(
                content: line,
                completion: .contentProcessed { [weak self] error in
                    guard error != nil else { return }
                    Task { await self?.drop(connection) }
                })
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(15))
                await self?.fail(id, HEOSError.timeout(name))
            }
        }
        guard reply.ok else {
            throw HEOSError.failed(
                command: name, id: reply.int("eid") ?? 0,
                text: reply.params["text"] ?? "", system: reply.int("syserrno"))
        }
        return reply
    }

    /// The command line. Only '&', '=' and '%' are escaped, keys go in reverse
    /// order like pyheos sends them, and url goes last and unescaped.
    static func uri(_ name: String, _ params: [String: String]) -> String {
        guard !params.isEmpty else { return "heos://" + name }
        var pairs = params.keys.sorted(by: >).filter { $0 != "url" }.map { "\($0)=\(quote(params[$0]!))" }
        if let url = params["url"] { pairs.append("url=" + url) }
        return "heos://\(name)?" + pairs.joined(separator: "&")
    }

    static func quote(_ value: String) -> String {
        value.replacingOccurrences(of: "%", with: "%25")
            .replacingOccurrences(of: "&", with: "%26")
            .replacingOccurrences(of: "=", with: "%3D")
    }

    /// Whether a reply answers this command. Values the device may echo in
    /// another form are left out: url goes unquoted, so its own '&' splits it.
    static func answers(_ reply: HEOSMessage, command: String, params: [String: String]) -> Bool {
        guard reply.command == command else { return false }
        for key in ["pid", "gid", "sid", "cid", "mid", "scid", "search"] {
            guard let sent = params[key], let echoed = reply.params[key] else { continue }
            if key != "search" && sent.contains(",") { continue }  // a list, not an id
            if HEOSMessage.unescape(quote(sent)) != echoed { return false }
        }
        return true
    }

    private func acquire() async {
        if !busy {
            busy = true
            return
        }
        await withCheckedContinuation { queue.append($0) }
    }

    private func release() {
        if queue.isEmpty { busy = false } else { queue.removeFirst().resume() }
    }

    private func fail(_ id: Int, _ error: Error) {
        guard let pending, pending.id == id else { return }
        self.pending = nil
        pending.reply.resume(throwing: error)
    }

    // MARK: the socket

    private func attach(_ connection: NWConnection) {
        self.connection = connection
        buffer = Data()
        lastActivity = Date()
        connection.stateUpdateHandler = { [weak self] state in
            if case .failed = state { Task { await self?.drop(connection) } }
        }
        receive(connection)
        sink.yield(.connected)
        heartbeat?.cancel()
        heartbeat = Task { [weak self] in await self?.beat() }
    }

    private nonisolated func receive(_ connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { [weak self] data, _, complete, error in
            Task { await self?.received(data, from: connection, end: complete || error != nil) }
        }
    }

    // Only one receive is outstanding at a time, so lines arrive in order.
    private func received(_ data: Data?, from connection: NWConnection, end: Bool) {
        guard connection === self.connection else { return }
        if let data, !data.isEmpty {
            buffer.append(data)
            lastActivity = Date()
        }
        let crlf = Data("\r\n".utf8)
        while let range = buffer.range(of: crlf) {
            let line = Data(buffer[buffer.startIndex..<range.lowerBound])
            buffer.removeSubrange(buffer.startIndex..<range.upperBound)
            if let message = HEOSMessage(line: line) { handle(message) }
        }
        if end { drop(connection) } else { receive(connection) }
    }

    private func handle(_ message: HEOSMessage) {
        if message.params["command under process"] != nil { return }
        if message.command.hasPrefix("event/") {
            event(message)
            return
        }
        if let pending, Self.answers(message, command: pending.command, params: pending.params) {
            self.pending = nil
            pending.reply.resume(returning: message)
        }
    }

    private static let debounced: Set = [
        "event/sources_changed", "event/players_changed", "event/groups_changed", "event/user_changed",
    ]

    /// System-wide events come in bursts, and only the last of one matters.
    private func event(_ message: HEOSMessage) {
        guard Self.debounced.contains(message.command) else {
            sink.yield(.message(message))
            return
        }
        debouncers[message.command]?.cancel()
        debouncers[message.command] = Task { [sink] in
            try? await Task.sleep(for: .seconds(1))
            if !Task.isCancelled { sink.yield(.message(message)) }
        }
    }

    /// A quiet connection gets a heartbeat. One that does not answer it is dead,
    /// which is what a Mac waking from sleep usually has.
    private func beat() async {
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(10))
            guard let connection, Date().timeIntervalSince(lastActivity) >= 10 else { continue }
            do { _ = try await command("system/heart_beat") } catch HEOSError.timeout { drop(connection) } catch {}
        }
    }

    private func drop(_ connection: NWConnection) {
        guard connection === self.connection else { return }
        connection.cancel()
        self.connection = nil
        heartbeat?.cancel()
        fail(pending?.id ?? -1, HEOSError.notConnected)
        sink.yield(.disconnected)
        if !closed { Task { await reconnect() } }
    }

    /// Back off from a second, doubling up to ten minutes, forever.
    private func reconnect() async {
        var delay = 1.0
        while !closed {
            try? await Task.sleep(for: .seconds(delay))
            guard !closed else { return }
            if let connection = try? await Net.open(host, port: 1255, timeout: 15) {
                if closed { connection.cancel() } else { attach(connection) }
                return
            }
            delay = min(delay * 2, 600)
        }
    }
}
