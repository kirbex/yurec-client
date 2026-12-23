import Foundation
import Darwin
import SystemConfiguration

struct RouteMetrics: Equatable {
    var ping: EntryPing = .measuring
    let response: RouteSample
    let quality: RouteQuality
}

struct AutoStatus: Equatable {
    let title: String
    var tag: String?
    var metrics: RouteMetrics?
    var details: [String] = []
    var checking = false
    var measuredCountries: [String: String] = [:]
}

/// All session state is confined to the main queue. A round runs on an immutable
/// snapshot and can never publish into a later session, profile or network.
final class AutomaticConnection {
    let profile: URL
    let link: LocalRouteLink
    let runtime: Data
    typealias Network = () -> (String, String)?
    typealias Probe = ([AutoRoute], Set<String>, URL, String, Bool, @escaping () -> Bool) -> RouteSelection.Samples
    private let currentNetwork: Network
    typealias Ping = (String, String, () -> Bool) -> EntryPing
    private let ping: Ping
    private var pingToken: BlockOperation?
    private var quality: [String: RouteQuality] = [:]
    private let probe: Probe
    private let binary: URL
    private var source: Data
    private var labels: [String: RoutePreferences.Label]
    private var verifiedSince: ContinuousClock.Instant?
    private(set) var switchingMode = false
    private var routes: [AutoRoute]
    private var choice: RouteSelection
    private var worker: RouteCore?
    private var timer: Timer?
    private var pending: BlockOperation?
    private var network: String?
    private var next = Date.distantPast
    private var lastDeep = Date.distantPast
    private var turn = 0
    private var onStatus: ((AutoStatus) -> Void)?
    private var state = AutoStatus(title: String(localized: "Selecting a route…")) {
        didSet { if oldValue != state { onStatus?(state) } }
    }

    init(profile: URL, binary: URL, preferences: RoutePreferences, policy: RoutePolicy,
         network: @escaping Network = AutomaticConnection.physicalNetwork,
         probe: @escaping Probe = RouteProbe.run,
         ping: @escaping Ping = EntryPing.measure) throws {
        self.ping = ping
        self.currentNetwork = network
        self.probe = probe
        self.profile = profile
        self.binary = binary
        let data = try Data(contentsOf: profile)
        guard FileManager.default.isExecutableFile(atPath: binary.path) else { throw AutoRouteError.unavailable }
        guard let catalog = RouteCatalog(data, preferences: preferences) else { throw AutoRouteError.invalidProfile }
        source = data
        labels = preferences.labels
        routes = catalog.routes
        choice = RouteSelection(policy)
        guard !choice.eligible(routes).isEmpty else { throw AutoRouteError.invalidProfile }
        link = try LocalRouteLink()
        runtime = try link.runtime(data, selector: catalog.selector)
    }

    /// The first status with a tag is emitted only after the verified worker
    /// starts listening. Recheck the snapshot before handing off to the OS.
    var readySupervisor: Int32? {
        guard timer != nil, state.tag != nil, let network,
              currentNetwork()?.1 == network, (try? Data(contentsOf: profile)) == source,
              let worker, worker.ready else { return nil }
        return worker.supervisorPID
    }

    // A direct TUN ↔ SOCKS5 change replaces only the outer process. Keep the
    // worker and its selection history, but never borrow an old measurement
    // after sleep, a pending check or a change to the profile or network.
    func reusableSupervisor(binary: URL, preferences: RoutePreferences,
                            now: ContinuousClock.Instant = .now) -> Int32? {
        guard pending == nil, binary == self.binary, preferences.policy == choice.policy,
              preferences.labels == labels, let verifiedSince, now >= verifiedSince,
              now - verifiedSince <= .seconds(70) else { return nil }
        return readySupervisor
    }

    func pauseForModeSwitch(binary: URL, preferences: RoutePreferences) -> Int32? {
        guard !switchingMode, let pid = reusableSupervisor(binary: binary, preferences: preferences)
        else { return nil }
        switchingMode = true
        return pid
    }

    func resumeAfterModeSwitch() {
        switchingMode = false
        tick()
    }

    func begin(_ handler: @escaping (AutoStatus) -> Void) {
        onStatus = handler
        handler(state)
        let timer = Timer(timeInterval: 4, repeats: true) { [weak self] _ in self?.tick() }
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
        tick()
    }

    func refresh() {
        guard !switchingMode, pending == nil else { return }
        next = .distantPast
        lastDeep = .distantPast
        tick(force: true)
    }

    /// Only replace the candidate pool while the outer tunnel can safely
    /// retain its rules. A changed selector, DNS or routing requires a restart.
    func reloadSubscription() throws {
        let data = try Data(contentsOf: profile)
        guard data != source else { return }
        reset()
        state = AutoStatus(title: String(localized: "Profile changed · reconnect"))
        let preferences = RoutePreferences.read(profile)
        guard let old = RouteCatalog(source, preferences: preferences),
              let updated = RouteCatalog(data, preferences: preferences),
              old.selector == updated.selector,
              !choice.eligible(updated.routes).isEmpty,
              let previous = try JSONSerialization.jsonObject(with: source) as? AutoRoute.Object,
              let next = try JSONSerialization.jsonObject(with: data) as? AutoRoute.Object,
              NSDictionary(dictionary: previous.filter { $0.key != "outbounds" })
                .isEqual(to: next.filter { $0.key != "outbounds" }) else { throw AutoRouteError.invalidProfile }
        source = data
        routes = updated.routes
        labels = preferences.labels
        state = AutoStatus(title: String(localized: "Selecting a route…"))
        tick()
    }

    func change(to policy: RoutePolicy) {
        guard !switchingMode else { return }
        reset()
        choice = RouteSelection(policy)
        state = AutoStatus(title: String(localized: "Selecting a route…"), measuredCountries: state.measuredCountries)
        tick()
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        onStatus = nil
        switchingMode = false
        reset()
    }

    private func reset() {
        verifiedSince = nil
        pingToken?.cancel()
        pingToken = nil
        quality.removeAll()
        pending?.cancel()
        pending = nil
        worker?.stop()
        worker = nil
        choice = RouteSelection(choice.policy)
        lastDeep = .distantPast
        next = .distantPast
        network = nil
    }

    private static func physicalNetwork() -> (String, String)? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let head = list else { return nil }
        defer { freeifaddrs(head) }
        let store = SCDynamicStoreCreate(nil, "YurecClient.AutomaticRoutes" as CFString, nil, nil)
        let global = SCDynamicStoreCopyValue(store, "State:/Network/Global/IPv4" as CFString) as? [String: Any]
        let preferred = global?["PrimaryInterface"] as? String
        var found: [(String, String)] = []
        var cursor: UnsafeMutablePointer<ifaddrs>? = head
        while let entry = cursor {
            let item = entry.pointee
            cursor = item.ifa_next
            guard let addr = item.ifa_addr, addr.pointee.sa_family == AF_INET,
                  item.ifa_flags & UInt32(IFF_UP | IFF_RUNNING) == UInt32(IFF_UP | IFF_RUNNING) else { continue }
            let name = String(cString: item.ifa_name)
            guard name.hasPrefix("en"), name.dropFirst(2).allSatisfy(\.isNumber) else { continue }
            let ip = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
            guard ip != 0, UInt32(bigEndian: ip) >> 16 != 0xa9fe else { continue }
            found.append((name, "\(name)-\(ip)"))
        }
        return found.first { $0.0 == preferred } ?? found.first
    }

    private func tick(force: Bool = false) {
        guard timer != nil, !switchingMode else { return }
        guard (try? Data(contentsOf: profile)) == source else {
            reset()
            state = AutoStatus(title: String(localized: "Profile changed · reconnect"))
            return
        }
        guard let (interface, identity) = currentNetwork() else {
            reset()
            state = AutoStatus(title: String(localized: "No physical network · waiting"))
            return
        }
        if network != identity || worker?.ready == false {
            reset()
            network = identity
            state = AutoStatus(title: String(localized: "Selecting a route…"), measuredCountries: state.measuredCountries)
        }
        guard pending == nil, Date() >= next else { return }
        let deep = Date().timeIntervalSince(lastDeep) >= 240
        let plan = choice, core = binary, snapshot = routes, round = turn, measure = probe
        turn += 1
        next = Date().addingTimeInterval(Double.random(in: 57...63))
        state.checking = true
        let history = quality
        let started = ContinuousClock.now
        let token = BlockOperation()
        pending = token
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let verifyCountry: Bool
            switch plan.policy {
            case .only, .prefer: verifyCountry = true
            default: verifyCountry = false
            }
            var updated = history
            let samples = plan.measure(snapshot, deep: deep, turn: round, check: { batch, large in
                let results = measure(batch, force ? Set(batch.map(\.tag)) : large, core, interface,
                                      verifyCountry, { token.isCancelled })
                for route in batch {
                    updated[route.tag, default: RouteQuality()].record(results[route.tag], policy: plan.policy)
                }
                return results
            }, retry: {
                for _ in 0..<50 {
                    if token.isCancelled { return false }
                    Thread.sleep(forTimeInterval: 0.1)
                }
                return true
            }, invalidate: {
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.pending === token, !token.isCancelled else { return }
                    self.worker?.stop()
                    self.worker = nil
                    self.state = AutoStatus(title: String(localized: "Confirming exit country…"), checking: true,
                                            measuredCountries: self.state.measuredCountries)
                }
            })
            let completed = updated
            DispatchQueue.main.async { [weak self] in
                guard let self, !token.isCancelled, self.timer != nil else { return }
                self.pending = nil
                guard self.currentNetwork()?.1 == identity,
                      (try? Data(contentsOf: self.profile)) == self.source else {
                    self.reset()
                    self.tick()
                    return
                }
                if deep { self.lastDeep = Date() }
                self.quality = completed
                self.verifiedSince = started
                self.apply(samples, interface: interface)
            }
        }
    }

    private func apply(_ samples: RouteSelection.Samples, interface: String) {
        var measured = state.measuredCountries
        var details = [String]()
        pingToken?.cancel()
        pingToken = nil
        for index in routes.indices {
            let tag = routes[index].tag
            guard let result = samples[tag] else { continue }
            if let country = result.country {
                measured[tag] = country
                routes[index].observedCountry = country
            }
        }
        let previous = choice.current
        let selected = choice.choose(routes, samples, now: ProcessInfo.processInfo.systemUptime)
        for route in routes where route.tag != selected?.tag {
            guard let result = samples[route.tag] else { continue }
            let country = result.country.map { " · " + $0 } ?? ""
            let source = result.secondary ? " · OVH" : ""
            let partial = result.degraded ? String(localized: " · partial") : ""
            details.append("\(route.tag)\(country) · \(result.ms) \(String(localized: "ms"))\(source)\(partial)")
        }
        guard let chosen = selected, let sample = samples[chosen.tag] else {
            worker?.stop()
            worker = nil
            state = AutoStatus(title: String(localized: "No verified route · retrying"), details: details, measuredCountries: measured)
            return
        }
        if previous != chosen.tag || worker?.ready != true {
            worker?.stop()
            worker = nil
            do {
                worker = try RouteCore(binary: binary, config: link.worker(chosen, interface: interface),
                                       port: link.port)
            } catch {
                choice = RouteSelection(choice.policy)
                state = AutoStatus(title: String(localized: "Channel unavailable · retrying"), details: details, measuredCountries: measured)
                return
            }
        }
        let response = String(format: String(localized: "response %d ms"), sample.ms)
        let metrics = RouteMetrics(response: sample, quality: quality[chosen.tag] ?? RouteQuality())
        state = AutoStatus(title: chosen.tag + " · " + response, tag: chosen.tag, metrics: metrics,
                           details: details, measuredCountries: measured)
        // The status callback may synchronously fail activation and stop us.
        guard timer != nil, let server = chosen.outbound["server"] as? String else { return }
        let token = BlockOperation(), check = ping
        pingToken = token
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let result = check(server, interface, { token.isCancelled })
            DispatchQueue.main.async { [weak self] in
                guard let self, !token.isCancelled, self.pingToken === token,
                      self.state.tag == chosen.tag, self.readySupervisor != nil else { return }
                self.pingToken = nil
                self.state.metrics?.ping = result
            }
        }
    }
}
