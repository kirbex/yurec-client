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
        var configs: [Object] = []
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
            configs.append(config)
            exits.append(try RouteCore(binary: binary, config: config, port: port))
            let node: Object = ["type": "shadowsocks", "method": "aes-256-gcm", "password": password,
                                "server": "127.0.0.1", "server_port": port]
            routes.append(AutoRoute(tag: title, outbound: node, resolver: nil, id: title, country: nil, group: nil))
        }
        func request(_ probe: RouteProbe? = nil) throws -> String {
            let task = Process(), pipe = Pipe()
            task.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
            let destination = "http://127.0.0.1:\(targets[0])/"
            var arguments = ["-q", "-s", "--max-time", "3", "--noproxy", "",
                             "--socks5-hostname", "127.0.0.1:\(probe?.port ?? ports[0])"]
            let input = Pipe()
            if probe != nil {
                arguments += ["--config", "-"]
                task.standardInput = input
            }
            task.arguments = arguments + [destination]
            task.standardOutput = pipe
            task.standardError = FileHandle.nullDevice
            try task.run()
            if let probe {
                let setting = "proxy-user = \"probe:\(probe.password)\"\n"
                try input.fileHandleForWriting.write(contentsOf: Data(setting.utf8))
                try input.fileHandleForWriting.close()
            }
            let body = pipe.fileHandleForReading.readDataToEndOfFile()
            task.waitUntilExit()
            return task.terminationStatus == 0 ? String(decoding: body, as: UTF8.self) : ""
        }
        var policy = RouteSelection(.failover)
        var worker: RouteCore?
        defer { worker?.stop() }
        var turn = 0
        func round(expect expected: String?) throws {
            turn += 1
            let samples = try policy.measure(routes, deep: true, turn: turn, check: { batch, full in
                var results = RouteSelection.Samples()
                for route in batch {
                    let port = try LocalPort.reserve(1)[0]
                    let endpoint = RouteProbe(port: port, password: UUID().uuidString)
                    let probe = try RouteCore(binary: binary,
                        config: endpoint.configuration(route, interface: "lo0"), port: port)
                    defer { probe.stop() }
                    let start = ProcessInfo.processInfo.systemUptime
                    if try request(endpoint) == route.tag {
                        let ms = Int((ProcessInfo.processInfo.systemUptime - start) * 1000)
                        results[route.tag] = RouteSample(ms: ms, full: full.contains(route.tag),
                                                         country: nil, degraded: false)
                    }
                }
                return results
            }, retry: { true })
            let prior = policy.current
            let selected = policy.choose(routes, samples, now: Double(turn * 60))
            precondition(selected?.tag == expected, "wrong choice in round \(turn)")
            if prior != selected?.tag {
                worker?.stop()
                worker = nil
                let gap = try request()
                precondition(gap.isEmpty && outer.ready, "traffic bypassed missing worker")
                if let route = selected {
                    worker = try RouteCore(binary: binary, config: link.worker(route, interface: "lo0"), port: link.port)
                }
            }
            let body = try request()
            precondition(body == (expected ?? "") && outer.ready, "unexpected response in round \(turn)")
        }
        let cycles = Int(ProcessInfo.processInfo.environment["ROUTE_TEST_CYCLES"] ?? "") ?? 1
        precondition((1...50).contains(cycles))
        exits[1].stop()
        for _ in 0..<cycles {
            try round(expect: "A")
            exits[1] = try RouteCore(binary: binary, config: configs[1], port: ports[2])
            try round(expect: "A")
            exits[0].stop()
            try round(expect: "B")
            exits[1].stop()
            for _ in 0..<3 { try round(expect: nil) }
            exits[0] = try RouteCore(binary: binary, config: configs[0], port: ports[1])
            try round(expect: "A")
        }
        worker?.stop()
        exits.forEach { $0.stop() }
        outer.stop()
        precondition((ports + [link.port]).allSatisfy { !LocalPort.ready($0) })
        print("Loopback passed: \(turn) rounds, measured switches, total loss, recovery and port cleanup")
    }
}
