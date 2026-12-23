import AppKit

enum AutomaticRouteMenu {
    private final class ActionItem: NSMenuItem {
        var handler: (() -> Void)?

        @objc func performAction() { handler?() }
    }

    private static func item(_ title: String, enabled: Bool = true, action: @escaping () -> Void) -> NSMenuItem {
        let row = ActionItem(title: title, action: #selector(ActionItem.performAction), keyEquivalent: "")
        row.target = row
        row.handler = action
        row.isEnabled = enabled
        return row
    }

    static let pingRow = NSUserInterfaceItemIdentifier("automatic.entryPing")

    static func pingTitle(_ ping: EntryPing) -> String {
        let value: String
        switch ping {
        case .measuring: value = String(localized: "Measuring…")
        case .unavailable: value = String(localized: "Unavailable")
        case .noReply: value = String(localized: "No ICMP reply")
        case .measured(let ms, let replies):
            let time = ms == 0 ? String(localized: "<1 ms") : String(format: String(localized: "%d ms"), ms)
            value = replies == 3 ? time : time + String(format: String(localized: " · %d/3 replies"), replies)
        }
        return String(format: String(localized: "Ping to entry · %@"), value)
    }

    static func make(profile: URL, running: Bool, status: AutoStatus?,
                     update: @escaping (RoutePreferences) -> Void,
                     refresh: @escaping () -> Void) -> NSMenuItem {
        let options = NSMenu()
        options.autoenablesItems = false
        let preferences = RoutePreferences.read(profile)
        let policy = preferences.policy
        let root = NSMenuItem(title: String(localized: "Automatic routes · ") + (policy?.title ?? String(localized: "Off")), action: nil, keyEquivalent: "")
        root.submenu = options
        let live = status != nil
        @discardableResult
        func note(_ text: String, hint: String? = nil) -> NSMenuItem {
            let item = NSMenuItem(title: text, action: nil, keyEquivalent: "")
            item.isEnabled = false
            item.toolTip = hint
            options.addItem(item)
            return item
        }

        let manual = item(String(localized: "Profile default"), enabled: !running) {
            var value = preferences
            value.policy = nil
            update(value)
        }
        manual.state = policy == nil ? .on : .off
        options.addItem(manual)
        guard let data = try? Data(contentsOf: profile),
              let catalog = RouteCatalog(data, preferences: preferences) else {
            note(String(localized: "No compatible final selector"))
            if running { note(String(localized: "Disconnect to change mode")) }
            return root
        }

        if running { note(String(localized: "Disconnect to enable or disable automatic routing")) }
        var measured = [String: String]()
        for route in catalog.routes {
            if let code = status?.measuredCountries[route.tag], code != route.country { measured[route.id] = code }
        }
        let available = catalog.policies(observed: Set(measured.values))
        if let policy, !available.contains(policy) { note(String(localized: "Saved choice is unavailable")) }
        options.addItem(.separator())
        for choice in available {
            let row = item(choice.title, enabled: !running || live) {
                guard policy != choice else { return }
                var value = preferences
                value.policy = choice
                // Remember observations only for a country explicitly selected by the user.
                if case .only(let code) = choice {
                    for (id, observed) in measured where observed == code {
                        value.labels[id, default: .init()].country = code
                    }
                }
                update(value)
            }
            row.state = choice == policy ? .on : .off
            options.addItem(row)
        }
        options.addItem(.separator())
        note(String(localized: "Checks about once a minute · IP may change"))
        if let status {
            options.addItem(.separator())
            note(status.tag ?? status.title)
            if let metrics = status.metrics {
                note(pingTitle(metrics.ping), hint: String(localized: "Median of up to three ICMP replies from the first server. Requires a numeric server address."))
                    .identifier = pingRow
                let source = metrics.response.secondary ? "OVH" : "Cloudflare"
                note(String(format: String(localized: "Response · %d ms · %@"), metrics.response.ms, source),
                     hint: String(localized: "Time to the first byte over the full route, including HTTPS setup."))
                note(String(format: String(localized: "Quality · %d/%d clean checks"), metrics.quality.clean, metrics.quality.total),
                     hint: String(localized: "Last 10 attempts on this route. Failed or partial downloads and failed strict country checks count against quality."))
            }
            options.addItem(item(status.checking ? String(localized: "Checking…") : String(localized: "Check now"), enabled: !status.checking, action: refresh))
            if !status.details.isEmpty {
                options.addItem(.separator())
                note(String(localized: "Other routes · response time"))
                for line in status.details { note(line) }
            }
        }
        return root
    }
}
