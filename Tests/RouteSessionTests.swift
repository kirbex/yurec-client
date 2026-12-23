import Foundation

/// Real loopback listeners and the production session state machine. Measurements
/// are gated in memory so no proxy, DNS server or external service is contacted.
@main
private enum RouteSessionTests {
    private static func spin(_ condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(6)
        while !condition() && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        precondition(condition(), "session transition timed out")
    }

    private final class Gate {
        let started = DispatchSemaphore(value: 0)
        let resume = DispatchSemaphore(value: 0)
        let done = DispatchSemaphore(value: 0)

        func probe(_ routes: [AutoRoute], _ deep: Set<String>, _ binary: URL, _ interface: String,
                   _ verify: Bool, _ cancelled: @escaping () -> Bool) -> RouteSelection.Samples {
            precondition(interface == "lo0" && verify && routes.count == 1)
            let tag = routes[0].tag
            started.signal()
            precondition(resume.wait(timeout: .now() + 8) == .success)
            done.signal()
            // Even a transport that ignores cancellation must not reactivate a stale route.
            return [tag: RouteSample(ms: 80, full: deep.contains(tag), country: routes[0].country, degraded: false)]
        }

        func waitForProbe() { precondition(started.wait(timeout: .now() + 4) == .success) }
        func complete() {
            resume.signal()
            precondition(done.wait(timeout: .now() + 4) == .success)
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        }
    }

    static func main() throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let source = """
        trojan://change-me@192.0.2.1:443#JP-1
        trojan://change-me@192.0.2.2:443#DE-1
        """
        let data = try SubscriptionParser.buildSingboxConfig(from: Data(source.utf8))
        try data.write(to: path)
        defer { try? FileManager.default.removeItem(at: path) }
        let binary = URL(fileURLWithPath: CommandLine.arguments[1])
        let initial = Gate(), gate = Gate()
        var identity: String? = "first"
        var status = AutoStatus(title: "")
        let session = try AutomaticConnection(profile: path, binary: binary, preferences: .init(),
                                              policy: .only("JP"), network: { identity.map { ("lo0", $0) } },
                                              probe: { paths, deep, binary, interface, verify, cancelled in
            let selectedGate = paths.first?.tag == "JP-1" ? initial : gate
            return selectedGate.probe(paths, deep, binary, interface, verify, cancelled)
        }, ping: { _, interface, _ in
            precondition(interface == "lo0")
            return .noReply
        })
        defer { session.stop() }
        func listening() -> Bool { LocalPort.ready(session.link.port) }

        // The menu and the outer connection must never observe a candidate as
        // usable before its worker is listening.
        var firstActivation = 0
        session.begin { current in
            status = current
            if current.tag != nil, firstActivation == 0 {
                precondition(session.readySupervisor != nil && listening())
                firstActivation += 1
            }
        }
        initial.waitForProbe()
        precondition(firstActivation == 0 && session.readySupervisor == nil && !listening())
        session.change(to: .only("DE"))
        // Finish the old probe before allowing the new one to complete.
        gate.waitForProbe()
        initial.complete()
        precondition(status.tag == nil && !listening(), "old policy restarted")
        gate.complete()
        spin { status.tag == "DE-1" && listening() }

        precondition(firstActivation == 1)
        spin { status.metrics?.ping == .noReply }
        precondition(session.readySupervisor != nil && status.metrics?.quality.total == 1)
        precondition(status.metrics?.quality.clean == 1 && status.metrics?.response.ms == 80)
        precondition(status.details.isEmpty && status.title.contains("response 80 ms"))
        session.refresh()
        gate.waitForProbe()
        gate.complete()
        spin { status.metrics?.quality.total == 2 }

        let preferences = RoutePreferences(policy: .only("DE"))
        let owner = session.readySupervisor!
        precondition(session.reusableSupervisor(binary: binary, preferences: preferences,
                                               now: .now + .seconds(71)) == nil)
        precondition(session.pauseForModeSwitch(binary: binary, preferences: .init(policy: .only("JP"))) == nil)
        var edited = preferences
        edited.labels["other"] = .init(country: "JP")
        precondition(session.pauseForModeSwitch(binary: binary, preferences: edited) == nil)
        precondition(session.pauseForModeSwitch(binary: path, preferences: preferences) == nil)
        for _ in 0..<4 {
            precondition(session.pauseForModeSwitch(binary: binary, preferences: preferences) == owner)
            precondition(session.pauseForModeSwitch(binary: binary, preferences: preferences) == nil)
            session.refresh()
            precondition(!status.checking && listening() && session.switchingMode)
            session.resumeAfterModeSwitch()
            precondition(session.readySupervisor == owner && !session.switchingMode && !status.checking)
        }
        session.refresh()
        gate.waitForProbe()
        precondition(session.pauseForModeSwitch(binary: binary, preferences: preferences) == nil)
        identity = nil
        precondition(session.readySupervisor == nil, "network changed during startup")
        gate.complete()
        spin { !listening() && status.title.contains("network") }
        identity = "second"
        session.refresh()
        gate.waitForProbe()
        gate.complete()
        spin { status.tag == "DE-1" && listening() }

        let changed = try SubscriptionParser.buildSingboxConfig(from:
            Data(source.replacingOccurrences(of: "DE-1", with: "DE-2").utf8))
        precondition(status.metrics?.quality.total == 1, "quality from previous network")
        precondition(session.pauseForModeSwitch(binary: binary, preferences: preferences) != nil)
        identity = "third"
        precondition(session.reusableSupervisor(binary: binary, preferences: preferences) == nil)
        session.resumeAfterModeSwitch()
        gate.waitForProbe()
        gate.complete()
        spin { status.tag == "DE-1" && listening() }

        try changed.write(to: path, options: .atomic)
        precondition(session.pauseForModeSwitch(binary: binary, preferences: preferences) == nil)
        try session.reloadSubscription()
        gate.waitForProbe()
        gate.complete()
        spin { status.tag == "DE-2" && listening() }
        let removed = try SubscriptionParser.buildSingboxConfig(from:
            Data(source.replacingOccurrences(of: "DE-1", with: "FR-1").utf8))
        try removed.write(to: path, options: .atomic)
        do {
            try session.reloadSubscription()
            preconditionFailure("strict country was lost during update")
        } catch AutoRouteError.invalidProfile {}
        spin { !listening() && status.tag == nil }
        try data.write(to: path, options: .atomic)
        try session.reloadSubscription()
        gate.waitForProbe()
        gate.complete()
        spin { status.tag == "DE-1" && listening() }

        precondition(session.pauseForModeSwitch(binary: binary, preferences: preferences) != nil)
        session.stop()
        session.resumeAfterModeSwitch()
        precondition(!listening() && session.readySupervisor == nil && !session.switchingMode)
        session.begin { status = $0 }
        gate.waitForProbe()
        gate.complete()
        spin { status.tag == "DE-1" && listening() }
        session.refresh()
        gate.waitForProbe()
        try Data("{}".utf8).write(to: path, options: .atomic)
        gate.complete()
        spin { !listening() && status.title.contains("Profile changed") }
        try data.write(to: path, options: .atomic)
        session.refresh()
        gate.waitForProbe()
        session.stop()
        let final = status
        gate.complete()
        precondition(status == final && !listening(), "late completion restarted a stopped session")
        precondition(session.readySupervisor == nil)

        let cancelled = Gate()
        let other = try AutomaticConnection(profile: path, binary: binary, preferences: .init(),
                                            policy: .only("JP"), network: { ("lo0", "third") },
                                            probe: cancelled.probe)
        other.begin { precondition($0.tag == nil, "cancelled selection was activated") }
        cancelled.waitForProbe()
        other.stop()
        cancelled.complete()
        precondition(other.readySupervisor == nil && !LocalPort.ready(other.link.port))
        print("Session passed: mode switches, stale route, cancellation, policy change, network loss and return, changed profile and late result after stop")
    }
}
