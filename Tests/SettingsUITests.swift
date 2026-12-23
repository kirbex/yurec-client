import AppKit
import SwiftUI
/// Run inside a disposable app bundle so SwiftUI and AppKit both use the
/// requested localization. Never use the real profile folder or app domain.
@main @MainActor private enum SettingsUITests {
    static func main() throws {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        precondition(Bundle.main.bundleIdentifier == "org.example.YurecSettingsTests")
        let defaults = UserDefaults.standard
        defaults.removePersistentDomain(forName: Bundle.main.bundleIdentifier!)
        defer { defaults.removePersistentDomain(forName: Bundle.main.bundleIdentifier!) }
        let dir = URL(fileURLWithPath: CommandLine.arguments[1]).resolvingSymlinksInPath()
        let source = """
        trojan://change-me@192.0.2.1:443#JP-1
        trojan://change-me@192.0.2.2:443#TJ-2
        trojan://change-me@192.0.2.3:443#US-3
        """
        let data = try SubscriptionParser.buildSingboxConfig(from: Data(source.utf8))
        for i in 1...23 {
            let path = dir.appendingPathComponent(String(format: "%02d", i) + " Example Profile.json")
            try data.write(to: path)
        }
        let manager = ProfileManager(profilesDirectory: dir, watchesChanges: false)
        precondition(manager.profiles.count == 23)
        for loaded in manager.profiles {
            defaults.set("https://sub.example.org/change-me?token=change-me",
                         forKey: "subscriptionURL_" + loaded.path.absoluteString)
        }
        let profile = manager.activeProfile!
        precondition(manager.subscriptionURL(for: profile)?.host == "sub.example.org")
        try manager.renameProfile(profile, to: "Образец очень длинного названия для теста")
        let entries = (1...25).map { AppRoutingEntry(executableURL: URL(fileURLWithPath: "/tmp/Example Application " + String($0))) }
        AppRoutingStore.shared.setGlobal(entries)
        let item = NSStatusBar.system.statusItem(withLength: 0)
        defer { NSStatusBar.system.removeStatusItem(item) }
        let controller = StatusMenuController(statusItem: item, profileManager: manager)
        let lang = Bundle.main.preferredLocalizations.first!
        let ru = lang == "ru"
        precondition(lang == CommandLine.arguments[2])
        precondition(item.menu!.item(withTitle: ru ? "Профили" : "Profiles") != nil)
        func manual() -> NSMenu { item.menu!.item(withTitle: ru ? "Маршрут" : "Route")!.submenu! }
        let auto = item.menu!.items.first{$0.title.hasPrefix(ru ? "Автовыбор" : "Automatic routes")}!.submenu!
        let response = RouteSample(ms: 324, full: true, country: "JP", degraded: false)
        var quality = RouteQuality()
        quality.record(response, policy: .only("JP"))
        let metrics = RouteMetrics(ping: .measured(ms: 31, replies: 3), response: response, quality: quality)
        let measured = AutoStatus(title: "Example", tag: "JP-1", metrics: metrics)
        let panel = AutomaticRouteMenu.make(profile: profile.path, running: true, status: measured,
                                             update: { _ in }, refresh: {}).submenu!
        let expected = ru ? ["Пинг до входного сервера · 31 мс", "Отклик · 324 мс · Cloudflare",
                             "Качество · без сбоев 1 из 1"]
                          : ["Ping to entry · 31 ms", "Response · 324 ms · Cloudflare", "Quality · 1/1 clean checks"]
        precondition(expected.allSatisfy { panel.item(withTitle: $0)?.toolTip != nil })
        precondition(manual().items.count == 4)
        precondition(auto.items.allSatisfy { $0.submenu == nil })
        precondition(manual().items.last?.title == (ru ? "direct · без VPN" : "direct · without VPN"))
        precondition(auto.item(withTitle: ru ? "Только США" : "Only United States") != nil)
        let policy = auto.item(withTitle: RoutePolicy.only("TJ").title)!
        precondition(app.sendAction(policy.action!, to: policy.target, from: policy))
        precondition(RoutePreferences.read(profile.path).policy == .only("TJ"))
        let choice = manual().item(withTitle: "JP-1")!
        precondition(app.sendAction(choice.action!, to: controller, from: choice))
        precondition(RoutePreferences.read(profile.path).policy == nil)
        precondition(manual().item(withTitle: "JP-1")!.state == .on)
        precondition(!ProxyManager.shared.isRunning)
        let route = RouteCatalog(data)!.routes.first!
        var labeled = RoutePreferences.read(profile.path)
        labeled.labels[route.id] = .init(country: "JP", group: "Example")
        labeled.save(profile.path)
        NotificationCenter.default.post(name: RoutePreferences.labelsChanged, object: profile.path)
        let updated = item.menu!.items.first { $0.title.hasPrefix(ru ? "Автовыбор" : "Automatic routes") }!.submenu!
        precondition(updated.item(withTitle: RoutePolicy.group("Example").title) != nil)
        precondition(manual().item(withTitle: "JP-1")!.state == .on)
        func render<V: View>(_ root: V, _ width: Int, _ height: Int, _ name: String) throws {
            let view = NSHostingController(rootView: root.background(Color(nsColor: .windowBackgroundColor)))
            let window = NSWindow(contentViewController: view)
            window.styleMask = [.titled,.closable,.resizable]
            window.setContentSize(NSSize(width: width, height: height))
            window.setFrameOrigin(NSPoint(x: -30000, y: -30000))
            window.orderBack(nil)
            RunLoop.main.run(until: Date().addingTimeInterval(0.45))
            let content = window.contentView!
            content.layoutSubtreeIfNeeded()
            if name != "add" {
                precondition(content.frame.size == NSSize(width: width, height: height))
            }
            // A standalone grouped Form reports its entire scrolling document.
            // Measure the settings window, not the document in that scroll view.
            if ["small", "normal", "override"].contains(name) {
                precondition(content.fittingSize.height <= CGFloat(height), "vertical overflow \(name) \(content.fittingSize)")
                precondition(content.fittingSize.width <= CGFloat(width), "horizontal overflow \(name) \(content.fittingSize)")
            }
            if let output = ProcessInfo.processInfo.environment["SETTINGS_PREVIEWS"] {
                let image = content.bitmapImageRepForCachingDisplay(in: content.bounds)!
                content.cacheDisplay(in: content.bounds, to: image)
                // Native material in the tab strip expects an opaque window behind it.
                if let context = NSGraphicsContext(bitmapImageRep: image) {
                    NSGraphicsContext.saveGraphicsState()
                    NSGraphicsContext.current = context
                    NSColor.windowBackgroundColor.setFill()
                    content.bounds.fill(using: .destinationOver)
                    NSGraphicsContext.restoreGraphicsState()
                }
                let file = URL(fileURLWithPath: output).appendingPathComponent(lang + "-" + name + ".png")
                try image.representation(using: .png, properties: [:])!.write(to: file)
            }
            print(lang, name, content.frame.size)
            window.orderOut(nil)
        }
        try render(SettingsView(profileManager: manager),640,430,"small")
        try render(SettingsView(profileManager: manager),820,590,"normal")
        AppRoutingStore.shared.setOverridesGlobal(true, for: profile)
        AppRoutingStore.shared.setEntries(entries,for: profile)
        try render(SettingsView(profileManager: manager),640,430,"override")
        try render(GeneralTabView(),610,360,"general")
        try render(AddSubscriptionSheet(isPresented: .constant(true), onAdd: { _, _ in }),420,255,"add")
        withExtendedLifetime(controller) {}
        print("Settings and route menu passed", lang)
    }
}
