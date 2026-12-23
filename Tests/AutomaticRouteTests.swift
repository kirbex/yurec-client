import Foundation

@main
private enum AutomaticRouteTests {
    typealias Object = AutoRoute.Object
    static func sample(_ ms: Int, _ country: String? = nil, full: Bool = true) -> RouteSample {
        RouteSample(ms: ms, full: full, country: country, degraded: false)
    }

    static func fixture() throws -> Data {
        let vmess: Object = ["add": "192.0.2.2", "id": UUID().uuidString, "port": "443",
                             "net": "ws", "tls": "tls", "ps": "Germany-Frankfurt 02"]
        let vm = try JSONSerialization.data(withJSONObject: vmess).base64EncodedString()
        let ss = Data("aes-256-gcm:change-me".utf8).base64EncodedString()
        let input = [
            "vless://\(UUID().uuidString)@node.example.test:443?security=tls&type=ws#🇹🇯 Dushanbe 01",
            "vmess://\(vm)",
            "ss://\(ss)@192.0.2.3:443#TJ-02",
            "trojan://change-me@192.0.2.4:443#Premium 03",
            "hy2://change-me@192.0.2.5:443#Япония"
        ]
        return try SubscriptionParser.buildSingboxConfig(from: Data(input.joined(separator: "\n").utf8))
    }

    static func main() throws {
        precondition(RouteCountry.hint("🇹🇯 Dushanbe 01") == "TJ")
        precondition(RouteCountry.hint("Germany-Frankfurt-02") == "DE")
        precondition(RouteCountry.hint("Москва → Таджикистан · VLESS") == "TJ")
        precondition(RouteCountry.hint("🇩🇪 → 🇯🇵") == "JP")
        precondition(RouteCountry.hint("🇩🇪 🇯🇵") == nil)
        precondition(RouteCountry.hint("TJ-01") == "TJ")
        precondition(RouteCountry.hint("premium 5") == nil)
        precondition(RouteCountry.hint("New Zealand #7") == "NZ")
        precondition(RouteSample.country(from: Data("loc=TJ\n".utf8)) == "TJ")
        precondition(RouteSample.country(from: Data("loc=TJ\nloc=JP\n".utf8)) == nil)
        precondition(RouteSample.country(from: Data("loc=??\n".utf8)) == nil)
        // A ping is display-only, uses numeric addresses and requires no DNS
        // or external host. Exercise the actual unprivileged datagram sockets.
        precondition(EntryPing.summarize([]) == .noReply)
        precondition(EntryPing.summarize([40, 1000, 30]) == .measured(ms: 40, replies: 3))
        precondition(EntryPing.summarize([10, 21]) == .measured(ms: 16, replies: 2))
        precondition(EntryPing.measure("node.example.test", "lo0", { false }) == .unavailable)
        precondition(EntryPing.measure("127.0.0.1", "lo0", { true }) == .unavailable)
        for address in ["127.0.0.1", "::1"] {
            guard case .measured(_, 3) = EntryPing.measure(address, "lo0", { false })
            else { preconditionFailure("Missing loopback ICMP replies") }
        }
        var quality = RouteQuality()
        quality.record(nil, policy: .only("TJ"))
        quality.record(sample(300, "TJ"), policy: .only("TJ"))
        quality.record(sample(40, "DE"), policy: .only("TJ"))
        quality.record(RouteSample(ms: 220, full: true, country: "TJ", degraded: true), policy: .only("TJ"))
        precondition(quality.total == 4 && quality.clean == 1)
        for _ in 0..<7 { quality.record(sample(42), policy: .failover) }
        precondition(quality.total == 10 && quality.clean == 8)
        print("Passed: median, IPv4/IPv6 loopback ping, no DNS, quality and 10-attempt window")
        let data = try fixture()
        guard let catalog = RouteCatalog(data) else { fatalError("no catalog") }
        let nodes = catalog.routes
        precondition(nodes.map(\.country) == ["TJ", "DE", "TJ", nil, "JP"])
        precondition(nodes.map { $0.outbound["type"] as! String } ==
                     ["vless", "vmess", "shadowsocks", "trojan", "hysteria2"])
        precondition(catalog.policies().contains(.prefer("JP")))
        var config = try JSONSerialization.jsonObject(with: data) as! Object
        var entries = config["outbounds"] as! [Object]
        config["route"] = ["final": "Exits"]
        entries[0]["tag"] = "Exits"
        entries[0]["outbounds"] = [nodes[0].tag, "direct", "block"]
        config["outbounds"] = entries
        let single = RouteCatalog(try JSONSerialization.data(withJSONObject: config))!
        precondition(single.selector == "Exits" && single.routes.count == 1)
        precondition(!single.policies().contains(.prefer("TJ")))
        entries[0]["outbounds"] = nodes.map(\.tag)
        entries[1]["detour"] = "direct"
        entries[2]["tls"] = ["insecure": true]
        entries[3]["plugin"] = "unsupported"
        entries[4]["server"] = "127.0.0.1"
        entries[5]["server"] = "::1"
        config["outbounds"] = entries
        let blocked = try JSONSerialization.data(withJSONObject: config)
        precondition(RouteCatalog(blocked) == nil)

        let a = nodes[0].tag, b = nodes[2].tag, c = nodes[1].tag, unknown = nodes[3].tag
        let healthy = [a: sample(300, "TJ"), b: sample(320, "TJ"), c: sample(30, "DE")]
        var strict = RouteSelection(.only("TJ"))
        precondition(strict.choose(nodes, healthy, now: 0)?.tag == a)
        precondition(strict.choose(nodes, [a: sample(400, "TJ"), b: sample(5, "TJ")], now: 600)?.tag == a)
        var calls = 0, closures = 0
        let results = strict.measure(nodes, deep: false, turn: 0, check: { batch, deep in
            calls += 1
            precondition(batch.allSatisfy { $0.country == "TJ" })
            if calls == 1 { return [:] }
            if calls == 2 { precondition(deep == [a]); return [a: sample(5, "DE")] }
            precondition(deep == [b])
            return [b: sample(300, "TJ")]
        }, retry: { true }, invalidate: { closures += 1 })
        precondition(closures == 1 && calls == 3 && strict.choose(nodes, results, now: 610)?.tag == b)
        precondition(strict.choose(nodes, [b: sample(1, "DE"), a: sample(10)], now: 620) == nil)
        precondition(strict.choose(nodes, [a: sample(1, "TJ", full: false)], now: 630) == nil)
        var fallback = RouteSelection(.prefer("TJ"))
        precondition(fallback.choose(nodes, healthy, now: 0)?.tag == a)
        precondition(fallback.choose(nodes, [c: sample(15, "DE")], now: 60)?.tag == c)
        precondition(fallback.choose(nodes, healthy, now: 180)?.tag == c)
        precondition(fallback.choose(nodes, healthy, now: 360)?.tag == c)
        precondition(fallback.choose(nodes, healthy, now: 420)?.tag == a)
        var stable = RouteSelection(.failover)
        precondition(stable.choose(nodes, [unknown: sample(400)], now: 0)?.tag == unknown)
        precondition(stable.choose(nodes, [unknown: sample(500), c: sample(10)], now: 400)?.tag == unknown)
        precondition(stable.choose(nodes, healthy, now: 420)?.tag == c)
        precondition(stable.choose(nodes, [:], now: 440) == nil)
        var speed = RouteSelection(.fastest)
        precondition(speed.choose(nodes, [a: sample(300)], now: 0)?.tag == a)
        for t in stride(from: 60, through: 300, by: 60) {
            precondition(speed.choose(nodes, healthy, now: Double(t))?.tag == a)
        }
        precondition(speed.choose(nodes, healthy, now: 360)?.tag == c)
        precondition(speed.choose(nodes, [a: sample(200)], now: 361)?.tag == a)

        let many = (0..<18).map { i in
            AutoRoute(tag: "test-\(i)", outbound: [:], resolver: nil, id: String(i), country: "TJ", group: nil)
        }
        var batches = 0
        let first = RouteSelection(.prefer("TJ")).measure(many, deep: true, turn: 0, check: { batch, deep in
            precondition(batch.count == 6 && deep.count == 6)
            batches += 1
            return [batch[0].tag: sample(20, batches == 1 ? "JP" : "TJ")]
        }, retry: { true })
        precondition(batches == 2 && first["test-6"]?.country == "TJ")
        let suite = UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        let prefs = RoutePreferences(policy: .group("Work"), labels: [
            nodes[3].id: .init(country: "JP", group: "Work")
        ])
        prefs.save(url, defaults: defaults)
        let restored = RoutePreferences.read(url, defaults: defaults)
        let labeled = RouteCatalog(data, preferences: restored)!
        precondition(labeled.routes[3].country == "JP" && labeled.policies().contains(.group("Work")))
        var group = RouteSelection(restored.policy!)
        precondition(group.choose(labeled.routes, healthy, now: 0) == nil)
        precondition(group.choose(labeled.routes, [unknown: sample(25)], now: 60)?.tag == unknown)
        precondition(RoutePreferences.read(url.appendingPathExtension("json"), defaults: defaults).policy == nil)
        RoutePreferences().save(url, defaults: defaults)
        precondition(RoutePreferences.read(url, defaults: defaults).labels.isEmpty)
        let size = RouteProbe.large
        precondition(!RouteProbe.check(Data(repeating: 48, count: 100), size: size, secondary: false))
        precondition(!RouteProbe.check(Data(repeating: 0, count: size), size: size, secondary: false))
        precondition(RouteProbe.check(Data(repeating: 48, count: size), size: size, secondary: false))
        precondition(RouteProbe.check(Data(repeating: 0, count: size), size: size, secondary: true))
        sustainedFailure(nodes)
        try runtime(data, catalog, url)
        print("Passed: five imports, country detection, custom selectors, unsafe nodes, groups, failover, hold, latency and isolation")
    }

    static func sustainedFailure(_ nodes: [AutoRoute]) {
        let routes = [nodes[0], nodes[2], nodes[1]]
        let a = routes[0].tag, b = routes[1].tag, reserve = routes[2].tag
        var strict = RouteSelection(.only("TJ"))
        var preferred = RouteSelection(.prefer("TJ"))
        var switches = 0, prior: String?
        for minute in 0..<1440 {
            let time = Double(minute * 60)
            var pool: RouteSelection.Samples = [:]
            if minute < 10 || minute >= 1200 { pool[a] = sample(300, "TJ") }
            if minute < 60 || minute >= 1200 { pool[b] = sample(340, "TJ") }
            if minute < 180 || minute >= 900 { pool[reserve] = sample(40, "DE") }
            // A fast reply from an unexpected country is still unacceptable.
            if (60..<180).contains(minute) { pool[a] = sample(150, "DE") }
            let locked = strict.choose(routes, pool, now: time)
            if (60..<1200).contains(minute) { precondition(locked == nil) }
            else { precondition(locked?.tag == (minute < 10 || minute >= 1200 ? a : b)) }
            let chosen = preferred.choose(routes, pool, now: time)?.tag
            if (180..<900).contains(minute) { precondition(chosen == nil) }
            if (900...1200).contains(minute) { precondition(chosen == reserve) }
            if minute > 1200 { precondition(chosen == a) }
            if chosen != prior { switches += 1; prior = chosen }
        }
        precondition(switches == 6)

        for secondary in [false, true] {
            var speed = RouteSelection(.fastest)
            for minute in 0...45 {
                let samples = speed.measure(routes, deep: minute % 4 == 0, turn: minute, check: { batch, full in
                    var result = RouteSelection.Samples()
                    for path in batch where path.tag == a || (path.tag == b && minute > 0) {
                        let large = full.contains(path.tag)
                        result[path.tag] = RouteSample(ms: path.tag == a ? 350 : 65, full: large, country: nil,
                                                       degraded: secondary || large, secondary: secondary)
                    }
                    return result
                }, retry: { true })
                let picked = speed.choose(routes, samples, now: Double(minute * 60))
                precondition(picked?.tag == (minute < 6 ? a : b))
            }
        }
        var incomparable = RouteSelection(.fastest)
        _ = incomparable.choose(routes, [a: sample(350)], now: 0)
        for minute in 1...45 {
            let other = RouteSample(ms: 10, full: true, country: nil, degraded: true, secondary: true)
            let winner = incomparable.choose(routes, [a: sample(350), b: other], now: Double(minute * 60))
            precondition(winner?.tag == a, "latencies to different services must not be compared")
        }
        print("Passed: 1440 simulated minutes, 12h total outage, wrong country, recovery and partial checks")
    }

    static func runtime(_ data: Data, _ catalog: RouteCatalog, _ url: URL) throws {
        try data.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let link = try LocalRouteLink()
        let runtime = try link.runtime(data, selector: catalog.selector)
        let root = try JSONSerialization.jsonObject(with: runtime) as! Object
        let nodes = root["outbounds"] as! [Object]
        precondition(nodes[0]["tag"] as? String == catalog.selector && nodes[0]["type"] as? String == "shadowsocks")
        precondition(nodes[0]["server"] as? String == "127.0.0.1")
        precondition(nodes[0]["bind_interface"] as? String == "lo0")
        let probe = RouteProbe(port: 40001, password: UUID().uuidString)
        for route in catalog.routes {
            let worker = link.worker(route, interface: "lo0")
            let listeners = worker["inbounds"] as! [Object]
            precondition(listeners[0]["password"] as? String == nodes[0]["password"] as? String)
            precondition((worker["outbounds"] as! [Object]).count == 1)
            try validate(JSONSerialization.data(withJSONObject: worker))
            try validate(JSONSerialization.data(withJSONObject: probe.configuration(route, interface: "lo0")))
        }
        let configs = [
            try ConfigTransformer.makeTunConfig(from: url.path, runtime: runtime)!,
            try ConfigTransformer.makeSocks5Config(from: url.path, port: 40002, runtime: runtime),
            try ConfigTransformer.makeSocks5Config(from: url.path, port: 40002,
                                                   routedProcessNames: ["test"], runtime: runtime)
        ]
        defer { for file in configs { try? FileManager.default.removeItem(at: file) } }
        for file in configs {
            let attrs = try FileManager.default.attributesOfItem(atPath: file.path)
            precondition(attrs[.posixPermissions] as? Int == 0o600)
            try validate(Data(contentsOf: file))
        }
        let after = try Data(contentsOf: url)
        precondition(data == after)
    }

    static func validate(_ data: Data) throws {
        guard let binary = ProcessInfo.processInfo.environment["SING_BOX_BINARY"] else { return }
        let task = Process(), input = Pipe()
        task.executableURL = URL(fileURLWithPath: binary)
        task.arguments = ["check", "-c", "stdin"]
        task.standardInput = input
        try task.run()
        try input.fileHandleForWriting.write(contentsOf: data)
        try input.fileHandleForWriting.close()
        task.waitUntilExit()
        precondition(task.terminationStatus == 0)
    }
}
