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
        func note(_ text: String) {
            let item = NSMenuItem(title: text, action: nil, keyEquivalent: "")
            item.isEnabled = false
            options.addItem(item)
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
            note(status.title)
            options.addItem(item(status.checking ? String(localized: "Checking…") : String(localized: "Check now"), enabled: !status.checking, action: refresh))
            for line in status.details { note(line) }
        }
        return root
    }
}
