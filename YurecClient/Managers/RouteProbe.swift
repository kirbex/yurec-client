import Foundation
import Darwin

enum AutoRouteError: LocalizedError {
    case unavailable, invalidProfile, failed
    var errorDescription: String? {
        switch self {
        case .unavailable: return String(localized: "Automatic routing needs a working sing-box executable.")
        case .invalidProfile: return String(localized: "No compatible routes. Check your profile or select Profile default.")
        case .failed: return String(localized: "Could not start the local automatic routing channel.")
        }
    }
}

private func loopback(_ port: UInt16) -> sockaddr_in {
    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = port.bigEndian
    addr.sin_addr.s_addr = inet_addr("127.0.0.1")
    return addr
}

enum LocalPort {
    static func reserve(_ count: Int) throws -> [Int] {
        var sockets = [Int32]()
        defer { sockets.forEach { Darwin.close($0) } }
        return try (0..<count).map { _ in
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            guard fd >= 0 else { throw AutoRouteError.failed }
            sockets.append(fd)
            var addr = loopback(0)
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            try withUnsafeMutablePointer(to: &addr) { p in
                try p.withMemoryRebound(to: sockaddr.self, capacity: 1) { address in
                    guard bind(fd, address, length) == 0, getsockname(fd, address, &length) == 0
                    else { throw AutoRouteError.failed }
                }
            }
            return Int(UInt16(bigEndian: addr.sin_port))
        }
    }

    static func ready(_ port: Int) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }
        var addr = loopback(UInt16(port))
        return withUnsafePointer(to: &addr) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
    }
}

/// A session-local authenticated relay. The main session connects only to this loopback port.
/// Removing the listener leaves protected flows closed without stopping TUN.
struct LocalRouteLink {
    let port: Int
    private let secret = UUID().uuidString + UUID().uuidString

    init() throws { port = try LocalPort.reserve(1)[0] }

    private var settings: AutoRoute.Object {
        ["type": "shadowsocks", "method": "aes-256-gcm", "password": secret]
    }

    func runtime(_ data: Data, selector: String) throws -> Data {
        guard var root = try JSONSerialization.jsonObject(with: data) as? AutoRoute.Object,
              var nodes = root["outbounds"] as? [AutoRoute.Object],
              let index = nodes.firstIndex(where: { $0["tag"] as? String == selector }),
              nodes[index]["type"] as? String == "selector"
        else { throw AutoRouteError.invalidProfile }
        var channel = settings
        channel["tag"] = selector
        channel["server"] = "127.0.0.1"
        channel["server_port"] = port
        // Explicitly keep the encrypted hop on loopback when a TUN
        // profile selects a different default interface for other outbounds.
        channel["bind_interface"] = "lo0"
        // Preserve other routes and DNS detours exactly as defined by the user.
        nodes[index] = channel
        root["outbounds"] = nodes
        root["log"] = ["disabled": true]
        return try JSONSerialization.data(withJSONObject: root)
    }

    func worker(_ route: AutoRoute, interface: String) -> AutoRoute.Object {
        var listener = settings
        listener["listen"] = "127.0.0.1"
        listener["listen_port"] = port
        return route.configuration(listener: listener, interface: interface)
    }
}

private extension AutoRoute {
    /// Probes must dial the exact same outbound and resolver as the data path.
    func configuration(listener: Object, interface: String) -> Object {
        var node = outbound
        node["bind_interface"] = interface
        node["tag"] = "chosen"
        var config: Object = [
            "log": ["disabled": true], "inbounds": [listener], "outbounds": [node],
            "route": ["final": "chosen"]
        ]
        if var resolver {
            resolver["bind_interface"] = interface
            config["dns"] = ["servers": [resolver]]
        }
        return config
    }
}

/// Launch the configured sing-box executable as the current user, with configuration on stdin.
/// A small fixed supervisor watches stdin EOF so a GUI crash also stops its own worker.
final class RouteCore {
    private let task = Process()
    private let pipe = Pipe()
    private let port: Int
    private static let supervise = #"""
    IFS= read -r config || exit 1
    printf '%s\n' "$config" | "$1" run -c stdin &
    worker=$!
    unset config
    trap 'kill -KILL "$worker" 2>/dev/null; wait "$worker"; exit' TERM HUP INT
    IFS= read -r stop
    kill "$worker" 2>/dev/null
    wait "$worker"
    """#

    init(binary: URL, config: AutoRoute.Object, port: Int) throws {
        self.port = port
        let data = try JSONSerialization.data(withJSONObject: config)
        guard getuid() != 0, geteuid() != 0, data.count <= 1_048_576, !LocalPort.ready(port) else {
            throw AutoRouteError.failed
        }
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = ["-c", Self.supervise, "route-worker", binary.path]
        task.environment = ["PATH": "/usr/bin:/bin", "LC_ALL": "C"]
        task.standardInput = pipe
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        try task.run()
        do {
            try pipe.fileHandleForWriting.write(contentsOf: data + Data([10]))
            for _ in 0..<120 {
                if ready { return }
                if !task.isRunning { break }
                Thread.sleep(forTimeInterval: 0.02)
            }
        } catch { stop(); throw error }
        stop()
        throw AutoRouteError.failed
    }

    var ready: Bool { task.isRunning && LocalPort.ready(port) }
    var supervisorPID: Int32? { task.isRunning ? task.processIdentifier : nil }

    func stop() {
        try? pipe.fileHandleForWriting.close()
        // Avoid blocking the menu indefinitely if a third-party binary does not exit.
        for _ in 0..<50 where task.isRunning { Thread.sleep(forTimeInterval: 0.01) }
        if task.isRunning { task.terminate() }
    }

    deinit { stop() }
}

struct RouteProbe {
    static let small = 4096
    static let large = 131072
    let port: Int
    let password: String

    private func request(_ url: String, size: Int, range: Bool = false) -> (Data, Int)? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
        var args = ["-q", "--silent", "--proto", "=https", "--noproxy", "",
                    "--socks5-hostname", "127.0.0.1:\(port)", "--config", "-",
                    "--max-time", "5", "--max-filesize", String(size),
                    "--write-out", "\\n%{http_code} %{time_starttransfer}"]
        if range { args += ["--range", "0-\(size - 1)"] }
        process.arguments = args + [url]
        process.environment = ["PATH": "/usr/bin:/bin", "LC_ALL": "C"]
        let output = Pipe(), input = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = input
        do {
            try process.run()
            try input.fileHandleForWriting.write(contentsOf: Data("proxy-user = \"probe:\(password)\"\n".utf8))
            try input.fileHandleForWriting.close()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0, let split = data.lastIndex(of: 10) else { return nil }
            let meta = String(decoding: data[(split+1)...], as: UTF8.self).split(separator: " ")
            guard meta.count == 2, meta[0] == (range ? "206" : "200"),
                  let seconds = Double(meta[1]), seconds >= 0, seconds < 60 else { return nil }
            return (data.prefix(split), Int((seconds * 1000).rounded()))
        } catch {
            if process.isRunning { process.terminate() }
            return nil
        }
    }

    static func check(_ body: Data?, size: Int, secondary: Bool) -> Bool {
        body?.count == size && body?.allSatisfy({ $0 == (secondary ? 0 : 48) }) == true
    }

    func measure(full: Bool, verifyCountry: Bool, cancelled: () -> Bool) -> RouteSample? {
        let size = full ? Self.large : Self.small
        let a = request("https://speed.cloudflare.com/__down?bytes=\(size)", size: size)
        let first = Self.check(a?.0, size: size, secondary: false)
        guard !cancelled() else { return nil }
        var delay = first ? a?.1 : nil
        var degraded = false
        if full || !first {
            let b = request("https://proof.ovh.net/files/1Mb.dat", size: size, range: true)
            let second = Self.check(b?.0, size: size, secondary: true)
            if second && !first { delay = b?.1 }
            degraded = !first || !second
        }
        guard !cancelled(), let delay else { return nil }
        let trace = (full || verifyCountry)
            ? request("https://www.cloudflare.com/cdn-cgi/trace", size: Self.small)?.0 : nil
        return RouteSample(ms: delay, full: full, country: RouteSample.country(from: trace),
                           degraded: degraded, secondary: !first)
    }

    /// Keep a bad protocol option on one node from disabling the whole pool.
    static func run(_ routes: [AutoRoute], deep: Set<String>, binary: URL, interface: String,
                    verifyCountry: Bool, cancelled: @escaping () -> Bool) -> RouteSelection.Samples {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 3
        let samples = Results()
        for route in routes {
            queue.addOperation {
                guard !cancelled(), let port = try? LocalPort.reserve(1).first else { return }
                let endpoint = RouteProbe(port: port, password: UUID().uuidString)
                guard let core = try? RouteCore(binary: binary,
                        config: endpoint.configuration(route, interface: interface), port: port) else { return }
                defer { core.stop() }
                guard !cancelled(), let result = endpoint.measure(full: deep.contains(route.tag),
                        verifyCountry: verifyCountry, cancelled: cancelled) else { return }
                samples.record(result, tag: route.tag)
            }
        }
        queue.waitUntilAllOperationsAreFinished()
        return samples.values
    }

    func configuration(_ route: AutoRoute, interface: String) -> AutoRoute.Object {
        let listener: AutoRoute.Object = [
            "type": "socks", "listen": "127.0.0.1", "listen_port": port,
            "users": [["username": "probe", "password": password]]
        ]
        return route.configuration(listener: listener, interface: interface)
    }

    private final class Results {
        let lock = NSLock()
        var values = [String: RouteSample]()
        func record(_ sample: RouteSample, tag: String) {
            lock.lock()
            values[tag] = sample
            lock.unlock()
        }
    }
}
/// Display-only ICMP round trips to the selected ingress, never to the local
/// SOCKS listener. Use unprivileged datagrams, no system DNS, no subprocess
/// arguments containing the server address and no fallback to another interface.
enum EntryPing: Equatable {
    case measuring, unavailable, noReply
    case measured(ms: Int, replies: Int)

    static func summarize(_ times: [Double]) -> Self {
        guard !times.isEmpty else { return .noReply }
        let sorted = times.sorted()
        let middle = (sorted[(times.count - 1) / 2] + sorted[times.count / 2]) / 2
        return .measured(ms: Int(middle.rounded()), replies: times.count)
    }

    static func measure(_ server: String, _ interface: String, _ cancelled: () -> Bool) -> Self {
        var index = if_nametoindex(interface)
        guard index != 0, !server.utf8.contains(0), !cancelled() else { return .unavailable }
        var ipv4 = in_addr(), ipv6 = in6_addr()
        let v4 = inet_pton(AF_INET, server, &ipv4) == 1
        guard v4 || inet_pton(AF_INET6, server, &ipv6) == 1 else { return .unavailable }
        let fd = socket(v4 ? AF_INET : AF_INET6, SOCK_DGRAM, v4 ? IPPROTO_ICMP : IPPROTO_ICMPV6)
        guard fd >= 0 else { return .unavailable }
        defer { Darwin.close(fd) }
        guard setsockopt(fd, v4 ? IPPROTO_IP : IPPROTO_IPV6, v4 ? IP_BOUND_IF : IPV6_BOUND_IF,
                         &index, socklen_t(MemoryLayout.size(ofValue: index))) == 0,
              fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { return .unavailable }
        func connectPeer<T>(_ peer: inout T) -> Bool {
            withUnsafePointer(to: &peer) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(fd, $0, socklen_t(MemoryLayout<T>.size)) == 0
                }
            }
        }
        if v4 {
            var peer = sockaddr_in()
            peer.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            peer.sin_family = sa_family_t(AF_INET)
            peer.sin_addr = ipv4
            guard connectPeer(&peer) else { return .unavailable }
        } else {
            var peer = sockaddr_in6()
            peer.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            peer.sin6_family = sa_family_t(AF_INET6)
            peer.sin6_addr = ipv6
            guard connectPeer(&peer) else { return .unavailable }
        }

        // Match identifier, sequence and a per-round nonce. Darwin supplies the
        // IPv6 checksum and returns a leading IP header only for IPv4.
        let id = UInt16.random(in: 1...UInt16.max)
        var nonce = UUID().uuid
        let payload = withUnsafeBytes(of: &nonce) { Array($0) }
        var times = [Double]()
        var reply = [UInt8](repeating: 0, count: 128)
        for sequence in UInt8(0)..<3 {
            if cancelled() { return .unavailable }
            var packet: [UInt8] = [v4 ? 8 : 128, 0, 0, 0, UInt8(id >> 8), UInt8(id & 255), 0, sequence]
            packet += payload
            if v4 {
                var sum = 0
                for i in stride(from: 0, to: packet.count, by: 2) {
                    sum += Int(packet[i]) << 8 | Int(packet[i + 1])
                }
                while sum > 65535 { sum = (sum & 65535) + (sum >> 16) }
                packet[2] = UInt8(truncatingIfNeeded: ~sum >> 8)
                packet[3] = UInt8(truncatingIfNeeded: ~sum)
            }
            let start = DispatchTime.now().uptimeNanoseconds
            guard Darwin.send(fd, packet, packet.count, 0) == packet.count else {
                return times.isEmpty ? .unavailable : summarize(times)
            }
            var event = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            while !cancelled(), DispatchTime.now().uptimeNanoseconds - start < 700_000_000 {
                let ready = poll(&event, 1, 50)
                if ready == 0 { continue }
                if ready < 0 || event.revents & Int16(POLLIN) == 0 { break }
                let length = recv(fd, &reply, reply.count, 0)
                let elapsed = DispatchTime.now().uptimeNanoseconds - start
                guard length >= packet.count else { continue }
                let offset = v4 ? Int(reply[0] & 15) * 4 : 0
                guard (!v4 || (reply[0] >> 4 == 4 && offset >= 20)),
                      length == offset + packet.count, reply[offset] == (v4 ? 0 : 129),
                      reply[offset + 1] == 0, reply[(offset + 4)..<length].elementsEqual(packet.dropFirst(4))
                else { continue }
                times.append(Double(elapsed) / 1_000_000)
                break
            }
        }
        return summarize(times)
    }
}
