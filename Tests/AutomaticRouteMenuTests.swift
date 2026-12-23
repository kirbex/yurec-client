import AppKit

@main @MainActor private enum AutomaticRouteMenuTests {
    static func main() throws {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let payload = """
        trojan://change-me@192.0.2.1:443#Premium
        trojan://change-me@192.0.2.2:443#TJ-02
        """
        let data = try SubscriptionParser.buildSingboxConfig(from: Data(payload.utf8))
        try data.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        var saved = RoutePreferences()
        var refreshCount = 0
        func menu(_ status: AutoStatus? = nil) -> NSMenu {
            let item = AutomaticRouteMenu.make(profile: url, running: status != nil, status: status,
                                                update: { saved = $0 }, refresh: { refreshCount += 1 })
            return item.submenu!
        }
        func hit(_ title: String, _ menu: NSMenu) {
            let action = menu.item(withTitle: title)!
            precondition(action.isEnabled)
            precondition(app.sendAction(action.action!, to: action.target, from: action))
        }
        let start = menu()
        precondition(start.items.first?.state == .on)
        precondition(start.items.allSatisfy { $0.submenu == nil })
        precondition(!start.items.contains { $0.title.contains("Premium") })
        precondition(start.item(withTitle: RoutePolicy.prefer("TJ").title) == nil)
        for policy in [RoutePolicy.failover, .fastest, .only("TJ")] {
            hit(policy.title, start)
            precondition(saved.policy == policy)
        }
        let active = menu(AutoStatus(title: "Ready", measuredCountries: ["Premium": "DE"]))
        precondition(active.items.first?.isEnabled == false)
        hit(RoutePolicy.prefer("TJ").title, active)
        precondition(saved.policy == .prefer("TJ"))
        hit(RoutePolicy.only("DE").title, active)
        precondition(saved.policy == .only("DE"))
        let catalog = RouteCatalog(data, preferences: saved)!
        precondition(catalog.routes.first?.country == "DE")
        var quality = RouteQuality()
        let response = RouteSample(ms: 321, full: true, country: "TJ", degraded: false)
        quality.record(nil, policy: .failover)
        quality.record(response, policy: .failover)
        let metrics = RouteMetrics(ping: .measured(ms: 31, replies: 3), response: response, quality: quality)
        let measured = menu(AutoStatus(title: "Premium · response 321 ms", tag: "Premium", metrics: metrics))
        precondition(measured.item(withTitle: "Ping to entry · 31 ms")?.isEnabled == false)
        precondition(measured.item(withTitle: "Response · 321 ms · Cloudflare")?.toolTip != nil)
        precondition(measured.item(withTitle: "Quality · 1/2 clean checks")?.isEnabled == false)
        precondition(AutomaticRouteMenu.pingTitle(.measured(ms: 0, replies: 1)).contains("<1 ms"))
        precondition(AutomaticRouteMenu.pingTitle(.noReply).contains("No ICMP reply"))
        precondition(AutomaticRouteMenu.pingTitle(.unavailable).contains("Unavailable"))
        precondition(measured.items.filter { $0.title.contains("Premium") }.count == 1)
        let fallback = RouteSample(ms: 55, full: true, country: nil, degraded: true, secondary: true)
        let partial = menu(AutoStatus(title: "test", metrics: RouteMetrics(response: fallback, quality: quality)))
        precondition(partial.item(withTitle: "Response · 55 ms · OVH") != nil)
        hit("Check now", active)
        precondition(refreshCount == 1)
        hit("Profile default", start)
        precondition(saved.policy == nil)
        print("AppKit menu passed: offline options, detected country, fallback, check now and reset")
    }
}
