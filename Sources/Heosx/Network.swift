import Foundation
import Network

enum Net {
    /// A TCP connection that is ready, or the reason it is not. A host that
    /// refuses or cannot be routed to fails at once instead of waiting.
    static func open(_ host: String, port: UInt16, timeout: TimeInterval) async throws -> NWConnection {
        let connection = NWConnection(host: .init(host), port: .init(rawValue: port)!, using: .tcp)
        let once = Once()
        try await withCheckedThrowingContinuation { (ready: CheckedContinuation<Void, Error>) in
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready: once { ready.resume() }
                case .failed(let error), .waiting(let error):
                    once {
                        connection.cancel()
                        ready.resume(throwing: error)
                    }
                case .cancelled: once { ready.resume(throwing: CancellationError()) }
                default: break
                }
            }
            connection.start(queue: .global())
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                once {
                    connection.cancel()
                    ready.resume(throwing: Failure("\(host) did not answer"))
                }
            }
        }
        return connection
    }

    /// Whether a HEOS device listens at host: the control port is the whole test.
    static func reachable(_ host: String, timeout: TimeInterval) async -> Bool {
        guard let connection = try? await open(host, port: 1255, timeout: timeout) else { return false }
        connection.cancel()
        return true
    }

    /// This Mac's address on the route to peer: the one a device there reaches
    /// it at. With a VPN or a second network up, the interfaces alone cannot say.
    static func localIP(toward peer: String) throws -> String {
        let socket = Darwin.socket(AF_INET, SOCK_DGRAM, 0)
        guard socket >= 0 else { throw Failure("No socket for the route to \(peer)") }
        defer { close(socket) }
        // Connecting UDP sends nothing; it only asks the kernel for the route.
        var remote = address(peer, port: 1255)
        guard withSockaddr(&remote, { connect(socket, $0, $1) }) == 0 else { throw Failure("No route to \(peer)") }
        var local = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &local) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(socket, $0, &length) }
        }
        return string(local.sin_addr)
    }

    static func address(_ ip: String, port: UInt16) -> sockaddr_in {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        inet_pton(AF_INET, ip, &address.sin_addr)
        return address
    }

    static func withSockaddr<T>(_ address: inout sockaddr_in, _ body: (UnsafePointer<sockaddr>, socklen_t) -> T) -> T {
        withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
    }

    static func string(_ address: in_addr) -> String {
        var address = address
        var text = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        inet_ntop(AF_INET, &address, &text, socklen_t(INET_ADDRSTRLEN))
        return String(decoding: text.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    /// One plain GET, for the speakers' own descriptions.
    static func get(_ url: String, timeout: TimeInterval) async -> String? {
        guard let url = URL(string: url) else { return nil }
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = "GET"
        guard let (data, response) = try? await URLSession.shared.data(for: request),
            (response as? HTTPURLResponse)?.statusCode == 200
        else { return nil }
        return String(decoding: data.prefix(1 << 20), as: UTF8.self)
    }
}

/// Runs its body once, whichever callback gets there first.
final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false

    func callAsFunction(_ body: () -> Void) {
        let first = lock.withLock {
            defer { done = true }
            return !done
        }
        if first { body() }
    }
}

// MARK: - UPnP

/// The speaker's UPnP services know what HEOS does not say: how to seek, what
/// the playing track really is, and the volume ceiling. One SOAP call each.
enum UPnP {
    struct Track: Equatable {
        var title = ""
        /// The codec as the speaker names it ("FLAC"); bits and rate are 0 when unknown.
        var format = ""
        var bits = 0
        var rate = 0
        /// Seconds; 0 when unknown.
        var position = 0.0
        var duration = 0.0
    }

    /// The renderer's metadata for the current track. In a group only the
    /// leader's renderer knows: the others play "zone://zone".
    static func nowPlaying(_ host: String, timeout: TimeInterval) async -> Track? {
        let body =
            #"<u:GetPositionInfo xmlns:u="urn:schemas-upnp-org:service:AVTransport:1"><InstanceID>0</InstanceID></u:GetPositionInfo>"#
        return await transport(host, "GetPositionInfo", body, timeout: timeout).map(parseTrack)
    }

    /// The volume ceiling set in the HEOS app, on the same 0–100 scale. It is
    /// Denon's own ACT service, which the CLI protocol never mentions.
    static func volumeLimit(_ host: String, timeout: TimeInterval) async -> Int? {
        let service = "urn:schemas-denon-com:service:ACT:1"
        let body = #"<u:GetVolumeLimit xmlns:u="\#(service)"></u:GetVolumeLimit>"#
        let answer = await soap(
            "http://\(host):60006/ACT/control", service: service, "GetVolumeLimit", body, timeout: timeout)
        return answer.flatMap(limit)
    }

    static func limit(in answer: String) -> Int? {
        match(#"<VolumeLimit>\s*(\d+)\s*<"#, answer).flatMap { Int($0) }.map { min($0, 100) }
    }

    /// The HEOS protocol has no seek at all; this is the only route. Measured
    /// on a Denon Home 150: REL_TIME takes a wall-clock offset.
    static func seek(_ host: String, to seconds: Double, timeout: TimeInterval) async -> Bool {
        let total = max(Int(seconds), 0)
        let target = String(format: "%d:%02d:%02d", total / 3600, total / 60 % 60, total % 60)
        let body =
            #"<u:Seek xmlns:u="urn:schemas-upnp-org:service:AVTransport:1"><InstanceID>0</InstanceID><Unit>REL_TIME</Unit>"#
            + "<Target>\(target)</Target></u:Seek>"
        guard let answer = await transport(host, "Seek", body, timeout: timeout) else { return false }
        // A SOAP fault comes back with status 200, so a reply is not a seek.
        return !answer.contains("UPnPError") && !answer.contains("s:Fault")
    }

    /// The DIDL-Lite in a GetPositionInfo answer comes escaped once more.
    static func parseTrack(_ answer: String) -> Track {
        let didl = unescape(answer)
        var track = Track()
        track.title = unescape(match(#"<dc:title>([^<]*)</dc:title>"#, didl) ?? "")
        track.format = (match(#"id="audioFormat"[^>]*>([^<]*)<"#, didl) ?? "").trimmingCharacters(in: .whitespaces)
        track.bits = Int(match(#"bitsPerSample="(\d+)""#, didl) ?? "") ?? 0
        track.rate = Int(match(#"sampleFrequency="(\d+)""#, didl) ?? "") ?? 0
        track.position = seconds(match(#"<RelTime>([^<]*)<"#, answer))
        track.duration = seconds(match(#"<TrackDuration>([^<]*)<"#, answer))
        return track
    }

    /// "00:03:10" or "0:03:10.500"; anything else (NOT_IMPLEMENTED) is 0.
    static func seconds(_ time: String?) -> Double {
        let parts = (time ?? "").split(separator: ":").compactMap { Double($0) }
        return parts.count == 3 ? parts[0] * 3600 + parts[1] * 60 + parts[2] : 0
    }

    static func unescape(_ text: String) -> String {
        text.replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&amp;", with: "&")
    }

    private static func transport(_ host: String, _ action: String, _ body: String, timeout: TimeInterval) async
        -> String?
    {
        let base = "http://\(host):60006"
        return await soap(
            base + (await controlPath(base, timeout: timeout)), service: "urn:schemas-upnp-org:service:AVTransport:1",
            action, body, timeout: timeout)
    }

    private static func soap(
        _ address: String, service: String, _ action: String, _ body: String, timeout: TimeInterval
    ) async -> String? {
        guard let url = URL(string: address) else { return nil }
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.setValue(#"text/xml; charset="utf-8""#, forHTTPHeaderField: "Content-Type")
        request.setValue(#""\#(service)#\#(action)""#, forHTTPHeaderField: "SOAPAction")
        request.httpBody = Data(
            (#"<?xml version="1.0"?><s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/"><s:Body>"#
                + body + "</s:Body></s:Envelope>").utf8)
        guard let (data, response) = try? await URLSession.shared.data(for: request),
            (response as? HTTPURLResponse)?.statusCode == 200
        else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    /// The AVTransport control path from the device description, falling back
    /// to the one Denon/HEOS gear always uses.
    private static func controlPath(_ base: String, timeout: TimeInterval) async -> String {
        let description = await Net.get(base + "/upnp/desc/aios_device/aios_device.xml", timeout: timeout)
        return description.flatMap {
            match(
                #"AVTransport:1</serviceType>.*?<controlURL>([^<]+)"#, $0,
                [.caseInsensitive, .dotMatchesLineSeparators])
        } ?? "/upnp/control/renderer_dvc/AVTransport"
    }
}

// MARK: - Discovery

/// Finding the speaker, so nobody has to know an IP address. Denon's own SSDP
/// target keeps every other UPnP device out of the answer; networks that drop
/// multicast get the HEOS port knocked on across the local /24 instead.
enum Discovery {
    struct Device: Sendable {
        var host: String
        var name = ""
        var model = ""
        var reachable = false
    }

    /// The speaker found or talked to last, if it still answers, otherwise the
    /// first a search finds. The search runs either way, alongside: with the
    /// last one gone its answer is ready, with it answering it is only logged.
    static func resolve() async throws -> String {
        let searching = Task { await search(timeout: 2) }
        if let remembered = configured(), await Net.reachable(remembered, timeout: 1.5) {
            Task { print("using \(remembered), the last speaker; a search found \(list(await searching.value))") }
            return remembered
        }
        let found = await searching.value
        guard let chosen = found.first else {
            throw Failure(
                "No HEOS speaker found on this network. If they are on, allow Heosx under "
                    + "System Settings → Privacy & Security → Local Network, or type the speaker's address.")
        }
        print("using \(chosen.host), the first a search found: \(list(found))")
        return chosen.host
    }

    private static func list(_ devices: [Device]) -> String {
        devices.isEmpty ? "nothing" : devices.map { "\($0.host) (\($0.name))" }.joined(separator: ", ")
    }

    // heoscli's config.toml, shared with the Python tool: only the host line
    // is read or rewritten, everything else is left byte for byte.
    private static let hostLine = #"(?m)^\s*host\s*=\s*"([^"]*)"\s*$"#

    static func configured() -> String? {
        guard let text = try? String(contentsOf: Config.url("config.toml"), encoding: .utf8),
            let host = match(hostLine, text)?.trimmingCharacters(in: .whitespaces), !host.isEmpty
        else { return nil }
        return host
    }

    static func remember(_ host: String) {
        guard configured() != host else { return }
        let file = Config.url("config.toml")
        let existing = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
        try? Config.write(Data(withHost(existing, host).utf8), to: file)
    }

    static func withHost(_ config: String, _ host: String) -> String {
        let line = "host = \"\(host)\""
        // swiftlint:disable:next force_try
        let regex = try! NSRegularExpression(pattern: hostLine)
        let whole = NSRange(config.startIndex..., in: config)
        if regex.firstMatch(in: config, range: whole) != nil {
            return regex.stringByReplacingMatches(
                in: config, range: whole,
                withTemplate: NSRegularExpression.escapedTemplate(for: line))
        }
        let base = config.isEmpty || config.hasSuffix("\n") ? config : config + "\n"
        return base + line + "\n"
    }

    /// Every speaker that answers, best first: reachable ones, then by address.
    static func search(timeout: TimeInterval) async -> [Device] {
        let sources = localAddresses()
        var hosts = await gather(sources) { source in await Task.detached { ssdp(from: source, timeout: timeout) }.value
        }
        if hosts.isEmpty { hosts = await gather(sources, sweep) }
        let devices = await withTaskGroup(of: Device.self) { group in
            for host in hosts { group.addTask { await describe(host) } }
            return await group.reduce(into: []) { $0.append($1) }
        }
        let octets = { (host: String) in host.split(separator: ".").compactMap { Int($0) } }
        return devices.sorted {
            $0.reachable != $1.reachable ? $0.reachable : octets($0.host).lexicographicallyPrecedes(octets($1.host))
        }
    }

    private static func gather(_ sources: [String], _ probe: @escaping @Sendable (String) async -> [String]) async
        -> [String]
    {
        await withTaskGroup(of: [String].self) { group in
            for source in sources { group.addTask { await probe(source) } }
            var seen: [String] = []
            for await hosts in group { for host in hosts where !seen.contains(host) { seen.append(host) } }
            return seen
        }
    }

    /// One M-SEARCH out of one interface, three times because UDP loses some,
    /// and whoever answers before the timeout.
    private static func ssdp(from source: String, timeout: TimeInterval) -> [String] {
        let socket = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard socket >= 0 else { return [] }
        defer { close(socket) }
        var local = Net.address(source, port: 0)
        guard Net.withSockaddr(&local, { bind(socket, $0, $1) }) == 0 else { return [] }
        var interface = local.sin_addr
        setsockopt(socket, IPPROTO_IP, IP_MULTICAST_IF, &interface, socklen_t(MemoryLayout<in_addr>.size))
        var timeval = timeval(tv_sec: 0, tv_usec: 200_000)
        setsockopt(socket, SOL_SOCKET, SO_RCVTIMEO, &timeval, socklen_t(MemoryLayout<timeval>.size))

        let request =
            "M-SEARCH * HTTP/1.1\r\nHOST: 239.255.255.250:1900\r\nMAN: \"ssdp:discover\"\r\n"
            + "MX: 2\r\nST: urn:schemas-denon-com:device:ACT-Denon:1\r\n\r\n"
        var multicast = Net.address("239.255.255.250", port: 1900)
        for _ in 0..<3 {
            _ = request.withCString { text in
                Net.withSockaddr(&multicast) { sendto(socket, text, strlen(text), 0, $0, $1) }
            }
        }

        var hosts: [String] = []
        var buffer = [UInt8](repeating: 0, count: 2048)
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            var from = sockaddr_in()
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let read = withUnsafeMutablePointer(to: &from) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    recvfrom(socket, &buffer, buffer.count, 0, $0, &length)
                }
            }
            guard read > 0, let host = replyHost(String(decoding: buffer[..<read], as: UTF8.self)) else { continue }
            hosts.append(host.isEmpty ? Net.string(from.sin_addr) : host)
        }
        return hosts
    }

    /// The address a Denon reply advertises in LOCATION (empty when it names
    /// none), or nil for a reply that is not Denon's.
    static func replyHost(_ reply: String) -> String? {
        var headers: [String: String] = [:]
        for line in reply.components(separatedBy: "\r\n").dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(
                in: .whitespaces)
        }
        guard ["st", "usn", "nt"].contains(where: { headers[$0]?.contains("ACT-Denon") == true }) else { return nil }
        return headers["location"].flatMap { URL(string: $0)?.host } ?? ""
    }

    /// The fallback for networks that drop multicast: the HEOS port across the
    /// /24 around source, 128 addresses in flight at a time.
    @Sendable private static func sweep(_ source: String) async -> [String] {
        let prefix = source.split(separator: ".").prefix(3).joined(separator: ".")
        var candidates = (1...254).map { "\(prefix).\($0)" }.filter { $0 != source }.makeIterator()
        return await withTaskGroup(of: String?.self) { group in
            for _ in 0..<128 {
                guard let host = candidates.next() else { break }
                group.addTask { await Net.reachable(host, timeout: 0.4) ? host : nil }
            }
            var found: [String] = []
            for await host in group {
                if let host { found.append(host) }
                if let next = candidates.next() {
                    group.addTask { await Net.reachable(next, timeout: 0.4) ? next : nil }
                }
            }
            return found
        }
    }

    /// Reachability, and the speaker's own name out of its UPnP description.
    private static func describe(_ host: String) async -> Device {
        async let reachable = Net.reachable(host, timeout: 2)
        let description = await Net.get("http://\(host):60006/upnp/desc/aios_device/aios_device.xml", timeout: 3) ?? ""
        return Device(
            host: host,
            name: match("(?i)<friendlyName>([^<]*)</friendlyName>", description)?.trimmingCharacters(in: .whitespaces)
                ?? "",
            model: match("(?i)<modelName>([^<]*)</modelName>", description)?.trimmingCharacters(in: .whitespaces) ?? "",
            reachable: await reachable)
    }

    /// The IPv4 address of every interface that is up and carries multicast.
    static func localAddresses() -> [String] {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return [] }
        defer { freeifaddrs(list) }
        var addresses: [String] = []
        for entry in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let flags = Int32(entry.pointee.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0, flags & IFF_MULTICAST != 0,
                let address = entry.pointee.ifa_addr, address.pointee.sa_family == sa_family_t(AF_INET)
            else { continue }
            addresses.append(
                address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { Net.string($0.pointee.sin_addr) })
        }
        return addresses
    }
}
