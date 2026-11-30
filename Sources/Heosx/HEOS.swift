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

    /// The socket's life. Open, it has a heartbeat; dropped, a loop backs off
    /// and reconnects; closed is final.
    /// Modelled, with the gate and the reply matching, in tla/HEOSClient.tla.
    private enum Link {
        case idle
        /// connect() waiting for its socket: a second call opens no other.
        case connecting
        case open(NWConnection, heartbeat: Task<Void, Never>)
        case retrying(Task<Void, Never>)
        case closed
    }

    /// The protocol has no sequence ids, so one command is on the wire at a
    /// time and its reply is recognized by name and by the ids it echoes.
    /// Whoever holds the gate hands it straight to the next in line.
    private enum Gate {
        case free
        case held(waiting: [CheckedContinuation<Void, Never>])
    }

    nonisolated let host: String
    nonisolated let port: UInt16
    /// Every (re)connection, every drop and every device event, in socket order.
    nonisolated let events: AsyncStream<Event>
    private let sink: AsyncStream<Event>.Continuation

    private var link = Link.idle
    private var gate = Gate.free
    /// The command waiting for its reply, if one is.
    private var pending: Pending?
    private var sequence = 0
    private var buffer = Data()
    private var lastActivity = Date()
    private var debouncers: [String: Task<Void, Never>] = [:]

    private struct Pending {
        let id: Int
        let command: String
        let params: [String: String]
        let reply: CheckedContinuation<HEOSMessage, Error>
    }

    init(host: String, port: UInt16 = 1255) {
        self.host = host
        self.port = port
        (events, sink) = AsyncStream.makeStream()
    }

    func connect() async throws {
        guard case .idle = link else { return }
        link = .connecting
        do {
            attach(try await Net.open(host, port: port, timeout: 15))
        } catch {
            if case .connecting = link { link = .idle }  // not if closed meanwhile
            throw error
        }
    }

    /// Closes for good: no reconnect, and the event stream ends.
    func close() {
        switch link {
        case .open(let connection, let heartbeat):
            heartbeat.cancel()
            connection.cancel()
        case .retrying(let loop):
            loop.cancel()
        case .idle, .connecting, .closed:
            break  // a socket still on its way is closed when it arrives
        }
        link = .closed
        fail(pending?.id ?? -1, HEOSError.notConnected)
        sink.finish()
    }

    /// After sleep or a network change. An open socket may be dead without
    /// knowing it, so it is asked at once; a backoff grown long starts over.
    func revive() {
        switch link {
        case .open:
            Task { await probe(timeout: .seconds(3)) }
        case .retrying(let loop):
            loop.cancel()
            retry(after: 0)
        case .idle, .connecting, .closed:
            break
        }
    }

    // MARK: commands

    func command(_ name: String, _ params: [String: String] = [:], timeout: Duration = .seconds(15)) async throws
        -> HEOSMessage
    {
        await acquire()
        defer { release() }
        guard case .open(let connection, _) = link else { throw HEOSError.notConnected }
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
                try? await Task.sleep(for: timeout)
                await self?.expire(id, name, on: connection)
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
        guard case .held(let waiting) = gate else {
            gate = .held(waiting: [])
            return
        }
        await withCheckedContinuation { gate = .held(waiting: waiting + [$0]) }
    }

    private func release() {
        guard case .held(var waiting) = gate, !waiting.isEmpty else {
            gate = .free
            return
        }
        let next = waiting.removeFirst()
        gate = .held(waiting: waiting)
        next.resume()
    }

    private func fail(_ id: Int, _ error: Error) {
        guard let pending, pending.id == id else { return }
        self.pending = nil
        pending.reply.resume(throwing: error)
    }

    /// No reply in time. Its reply may still come, and with no sequence ids it
    /// would pass for the next command's, so the line is started afresh.
    private func expire(_ id: Int, _ name: String, on connection: NWConnection) {
        guard pending?.id == id else { return }
        fail(id, HEOSError.timeout(name))
        drop(connection)
    }

    // MARK: the socket

    private func attach(_ connection: NWConnection) {
        if case .closed = link {
            connection.cancel()
            return
        }
        buffer = Data()
        lastActivity = Date()
        connection.stateUpdateHandler = { [weak self] state in
            if case .failed = state { Task { await self?.drop(connection) } }
        }
        link = .open(connection, heartbeat: Task { [weak self] in await self?.beat() })
        receive(connection)
        sink.yield(.connected)
    }

    private nonisolated func receive(_ connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { [weak self] data, _, complete, error in
            Task { await self?.received(data, from: connection, end: complete || error != nil) }
        }
    }

    // Only one receive is outstanding at a time, so lines arrive in order.
    private func received(_ data: Data?, from connection: NWConnection, end: Bool) {
        guard case .open(let current, _) = link, current === connection else { return }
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
        "event/player_queue_changed",
    ]

    /// System-wide events, and a queue being edited, come in bursts: only the
    /// last of one (per speaker) matters.
    private func event(_ message: HEOSMessage) {
        guard Self.debounced.contains(message.command) else {
            sink.yield(.message(message))
            return
        }
        let key = message.command + (message.params["pid"] ?? "")
        debouncers[key]?.cancel()
        debouncers[key] = Task { [sink] in
            try? await Task.sleep(for: .seconds(1))
            if !Task.isCancelled { sink.yield(.message(message)) }
        }
    }

    /// A quiet connection gets a heartbeat. One that does not answer it is dead,
    /// which is what a Mac waking from sleep usually has.
    private func beat() async {
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(10))
            guard !Task.isCancelled, Date().timeIntervalSince(lastActivity) >= 10 else { continue }
            await probe(timeout: .seconds(15))
        }
    }

    /// A heartbeat with no answer drops the line, as any command's timeout does.
    private func probe(timeout: Duration) async {
        _ = try? await command("system/heart_beat", timeout: timeout)
    }

    private func drop(_ connection: NWConnection) {
        guard case .open(let current, let heartbeat) = link, current === connection else { return }
        heartbeat.cancel()
        connection.cancel()
        fail(pending?.id ?? -1, HEOSError.notConnected)
        sink.yield(.disconnected)
        retry(after: 1)
    }

    private func retry(after delay: Double) {
        link = .retrying(Task { [weak self] in await self?.reconnect(from: delay) })
    }

    /// Back off from the first delay, doubling up to ten minutes, until it
    /// connects or the loop is cancelled (closed, or revived to start over).
    private func reconnect(from first: Double) async {
        var delay = first
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            if let connection = try? await Net.open(host, port: port, timeout: 15) {
                guard !Task.isCancelled, case .retrying = link else {
                    connection.cancel()
                    return
                }
                attach(connection)
                return
            }
            delay = min(max(delay, 1) * 2, 600)
        }
    }
}
