import Foundation

/// No elevated privileges, public network, real subscription, TUN or system proxy.
/// The test constructs loopback peers directly. Profile import rejects these addresses.
@main
private enum RouteLoopbackTests {
    typealias Object = AutoRoute.Object
    static func main() throws {
        let binary = URL(fileURLWithPath: CommandLine.arguments[1])
        let targets = CommandLine.arguments.dropFirst(2).compactMap(Int.init)
        precondition(targets.count == 2)
        let ports = try LocalPort.reserve(3)
        let link = try LocalRouteLink()
        let input: Object = ["type": "socks", "listen": "127.0.0.1", "listen_port": ports[0]]
        let selector: Object = ["type": "selector", "tag": "pool", "outbounds": ["A", "B"]]
        let source: Object = ["inbounds": [input], "outbounds": [selector], "route": ["final": "pool"]]
        let data = try link.runtime(JSONSerialization.data(withJSONObject: source), selector: "pool")
        let outer = try RouteCore(binary: binary, config: JSONSerialization.jsonObject(with: data) as! Object,
                                  port: ports[0])
        defer { outer.stop() }
        var exits: [RouteCore] = []
        defer { exits.forEach { $0.stop() } }
        var routes: [AutoRoute] = []
        for (i, title) in ["A", "B"].enumerated() {
            let password = UUID().uuidString
            let port = ports[i + 1]
            let listener: Object = ["type": "shadowsocks", "method": "aes-256-gcm", "password": password,
                                    "listen": "127.0.0.1", "listen_port": port]
            let rule: Object = ["ip_cidr": ["127.0.0.1/32"], "action": "route", "outbound": "local",
                                "override_address": "127.0.0.1", "override_port": targets[i]]
            let config: Object = ["log": ["disabled": true], "inbounds": [listener],
                                  "outbounds": [["type": "direct", "tag": "local"]],
                                  "route": ["rules": [rule], "final": "local"] as Object]
            exits.append(try RouteCore(binary: binary, config: config, port: port))
            let node: Object = ["type": "shadowsocks", "method": "aes-256-gcm", "password": password,
                                "server": "127.0.0.1", "server_port": port]
            routes.append(AutoRoute(tag: title, outbound: node, resolver: nil, id: title, country: nil, group: nil))
        }
        func request() throws -> String {
            let task = Process(), pipe = Pipe()
            task.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
            task.arguments = ["-q", "-s", "--max-time", "3", "--noproxy", "",
                              "--socks5-hostname", "127.0.0.1:\(ports[0])", "http://127.0.0.1:\(targets[0])/"]
            task.standardOutput = pipe
            task.standardError = FileHandle.nullDevice
            try task.run()
            let body = pipe.fileHandleForReading.readDataToEndOfFile()
            task.waitUntilExit()
            return task.terminationStatus == 0 ? String(decoding: body, as: UTF8.self) : ""
        }
        var policy = RouteSelection(.failover)
        func measure(_ ms: Int) -> RouteSample {
            RouteSample(ms: ms, full: true, country: nil, degraded: false)
        }
        let first = policy.choose(routes, ["A": measure(5), "B": measure(50)], now: 0)!
        let active = try RouteCore(binary: binary, config: link.worker(first, interface: "lo0"), port: link.port)
        defer { active.stop() }
        let responseA = try request()
        precondition(responseA == "A", "first route unavailable")
        exits[0].stop()
        let failed = try request()
        precondition(failed.isEmpty, "failed route reached destination")
        let next = policy.choose(routes, ["B": measure(30)], now: 60)!
        active.stop()
        let gap = try request()
        precondition(gap.isEmpty && outer.ready, "traffic bypassed missing worker")
        let replacement = try RouteCore(binary: binary, config: link.worker(next, interface: "lo0"), port: link.port)
        defer { replacement.stop() }
        let responseB = try request()
        precondition(responseB == "B" && outer.ready, "replacement route unavailable")
        print("Loopback passed: A, stopped A, blocked gap, B via the original SOCKS listener")
    }
}
