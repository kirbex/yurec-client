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
        hit("Check now", active)
        precondition(refreshCount == 1)
        hit("Profile default", start)
        precondition(saved.policy == nil)
        print("AppKit menu passed: offline options, detected country, fallback, check now and reset")
    }
}
