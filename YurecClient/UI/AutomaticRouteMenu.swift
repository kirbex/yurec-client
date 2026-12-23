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
        let labels = NSMenuItem(title: String(localized: "Countries and groups"), action: nil, keyEquivalent: "")
        let menu = NSMenu()
        labels.submenu = menu
        for route in catalog.routes {
            let country = route.country.map(RouteCountry.name) ?? String(localized: "Unknown")
            let group = route.group.map { " · " + $0 } ?? ""
            menu.addItem(item("\(route.tag) · \(country)\(group)…") {
                var value = preferences
                guard let label = edit(route, old: value.labels[route.id]) else { return }
                value.labels[route.id] = (label.country == nil && label.group == nil) ? nil : label
                update(value)
            })
        }
        labels.isEnabled = !running
        options.addItem(labels)
        note(String(localized: "Checks about once a minute · IP may change"))
        if let status {
            options.addItem(.separator())
            note(status.title)
            options.addItem(item(status.checking ? String(localized: "Checking…") : String(localized: "Check now"), enabled: !status.checking, action: refresh))
            for line in status.details { note(line) }
        }
        return root
    }

    private static func edit(_ route: AutoRoute, old: RoutePreferences.Label?) -> RoutePreferences.Label? {
        let dialog = NSAlert()
        dialog.messageText = route.tag
        dialog.informativeText = String(localized: "Choose a country hint and an optional failover group. Country-only mode still verifies the exit.")
        let country = NSPopUpButton(frame: NSRect(x: 0, y: 38, width: 310, height: 28))
        country.addItem(withTitle: String(localized: "Detect automatically"))
        for code in RouteCountry.regions.sorted(by: { RouteCountry.name($0) < RouteCountry.name($1) }) {
            country.addItem(withTitle: RouteCountry.name(code) + " (\(code))")
            country.lastItem?.representedObject = code
            if old?.country == code { country.selectItem(at: country.numberOfItems - 1) }
        }
        let group = NSTextField(frame: NSRect(x: 0, y: 0, width: 310, height: 24))
        group.placeholderString = String(localized: "Group name (optional)")
        group.stringValue = old?.group ?? ""
        let view = NSView(frame: NSRect(x: 0, y: 0, width: 310, height: 68))
        view.addSubview(country)
        view.addSubview(group)
        dialog.accessoryView = view
        dialog.addButton(withTitle: String(localized: "Save"))
        dialog.addButton(withTitle: String(localized: "Cancel"))
        guard dialog.runModal() == .alertFirstButtonReturn else { return nil }
        let name = group.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard name.count <= 64 && name.rangeOfCharacter(from: .controlCharacters) == nil else {
            let error = NSAlert()
            error.messageText = String(localized: "Use up to 64 characters on one line.")
            error.runModal()
            return nil
        }
        return .init(country: country.selectedItem?.representedObject as? String, group: name.isEmpty ? nil : name)
    }
}
