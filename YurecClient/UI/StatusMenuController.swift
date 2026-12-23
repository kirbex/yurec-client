import AppKit
import Combine

private final class RouteSelectionMenuValue: NSObject {
    let profileURL: URL
    let selectorTag: String
    let option: String

    init(profileURL: URL, selectorTag: String, option: String) {
        self.profileURL = profileURL
        self.selectorTag = selectorTag
        self.option = option
    }
}

class StatusMenuController: NSObject {
    private let statusItem: NSStatusItem
    private var cancellables = Set<AnyCancellable>()

    private let proxyManager = ProxyManager.shared
    private let profileManager: ProfileManager

    // MARK: - Connecting animation state
    // We track a "pending" target mode so the connecting icon shows immediately
    // after the user taps a menu item, before ProxyManager finishes start().
    private var pendingMode: ConnectionMode?
    private var pulseTimer: Timer?
    private var showingPreparation = false

    init(statusItem: NSStatusItem, profileManager: ProfileManager = .shared) {
        self.profileManager = profileManager
        self.statusItem = statusItem
        super.init()
        setupBindings()
        applyIconState(derivedState())
        buildMenu()
    }

    // MARK: - Bindings

    private func setupBindings() {
        proxyManager.$isRunning
            .receive(on: DispatchQueue.main)
            .sink { [weak self] isRunning in
                guard let self else { return }
                // When isRunning turns true, process is launched — clear pending.
                if isRunning { self.pendingMode = nil }
                self.applyIconState(self.derivedState())
                self.buildMenu()
            }
            .store(in: &cancellables)

        proxyManager.$currentMode
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.applyIconState(self.derivedState())
            }
            .store(in: &cancellables)

        profileManager.$profiles
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.buildMenu() }
            .store(in: &cancellables)

        profileManager.$activeProfile
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.buildMenu() }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: RoutePreferences.labelsChanged)
            .sink { [weak self] _ in self?.buildMenu() }
            .store(in: &cancellables)

        proxyManager.$automaticStatus.combineLatest(proxyManager.$preparingMode)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.applyIconState(self.derivedState())
                self.buildMenu()
            }
            .store(in: &cancellables)

        proxyManager.$singBoxVersion
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.buildMenu() }
            .store(in: &cancellables)

        proxyManager.$lastStartFailure
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.buildMenu() }
            .store(in: &cancellables)
    }

    // MARK: - Icon state machine

    /// Derives the current visual state from ProxyManager + local pending state.
    private func derivedState() -> StatusBarIconState {
        let waiting = proxyManager.automaticStatus.map { $0.tag == nil } ?? false
        return StatusBarIconState(
            isRunning: proxyManager.isRunning,
            isConnecting: pendingMode != nil || proxyManager.preparingMode != nil || waiting,
            mode: pendingMode ?? proxyManager.preparingMode ?? proxyManager.currentMode
        )
    }

    /// Crossfades to the new icon and manages the connecting pulse.
    private func applyIconState(_ state: StatusBarIconState) {
        crossfade(to: StatusBarIconProvider.image(for: state))
        state.isConnecting ? startPulse() : stopPulse()
    }

    // MARK: - Crossfade transition

    /// Replaces the button image with a 0.15 s CATransition fade.
    ///
    /// CATransition on the button's backing layer is the lightest way to get a
    /// true crossfade in NSStatusBar — no extra views, no alpha hacks.
    /// `wantsLayer` is set lazily and is idempotent after the first call.
    private func crossfade(to image: NSImage) {
        guard let button = statusItem.button else { return }
        button.wantsLayer = true

        if let layer = button.layer {
            let t = CATransition()
            t.type = .fade
            t.duration = 0.15
            t.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            layer.add(t, forKey: kCATransition)
        }

        button.image = image
        button.alphaValue = 1.0
    }

    // MARK: - Pulse animation (connecting states)

    /// Alpha pulse 1.0 ↔ 0.5, animated over 0.55 s with easeInEaseOut.
    /// NSAnimationContext gives a smooth organic fade rather than a hard jump.
    /// RunLoop.common keeps the timer firing while the menu is open.
    private func startPulse() {
        guard pulseTimer == nil else { return }
        var bright = true
        let timer = Timer(timeInterval: 0.75, repeats: true) { [weak self] _ in
            guard let button = self?.statusItem.button else { return }
            bright.toggle()
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.55
                ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                button.animator().alphaValue = bright ? 1.0 : 0.5
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        pulseTimer = timer
    }

    private func stopPulse() {
        pulseTimer?.invalidate()
        pulseTimer = nil
        // Restore alpha with a short ease-out so the pulse doesn't cut off abruptly.
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.2
            statusItem.button?.animator().alphaValue = 1.0
        }
    }

    // MARK: - Menu Construction

    func buildMenu() {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let preparing = proxyManager.preparingMode != nil

        // Profile label
        let profileName = profileManager.activeProfile?.name ?? String(localized: "None")
        let profileLabel = NSMenuItem(title: String(format: String(localized: "Profile: %@"), profileName), action: nil, keyEquivalent: "")
        profileLabel.isEnabled = false
        menu.addItem(profileLabel)

        // Profiles submenu
        let profilesItem = NSMenuItem(title: String(localized: "Profiles"), action: nil, keyEquivalent: "")
        let profilesSubmenu = NSMenu(title: String(localized: "Profiles"))
        for profile in profileManager.profiles {
            let item = NSMenuItem(
                title: profile.name,
                action: #selector(selectProfile(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = profile
            if profile.id == profileManager.activeProfile?.id {
                item.state = .on
            }
            profilesSubmenu.addItem(item)
        }
        if profileManager.profiles.isEmpty {
            let empty = NSMenuItem(title: String(localized: "No profiles"), action: nil, keyEquivalent: "")
            empty.isEnabled = false
            profilesSubmenu.addItem(empty)
        }
        profilesItem.isEnabled = !preparing
        profilesItem.submenu = profilesSubmenu
        menu.addItem(profilesItem)

        if let profile = profileManager.activeProfile {
            let path = profile.path
            let ownsSession = proxyManager.automatic?.profile == path
            let status = ownsSession ? proxyManager.automaticStatus : nil
            let autoItem = AutomaticRouteMenu.make(profile: path, running: proxyManager.isRunning,
                status: status, update: { [weak self] value in
                    guard let self, self.profileManager.activeProfile?.path == path else { return }
                    if self.proxyManager.isRunning {
                        guard let session = self.proxyManager.automatic, session.profile == path,
                              let policy = value.policy else { return }
                        session.change(to: policy)
                    }
                    value.save(path)
                    self.buildMenu()
                }, refresh: { [weak self] in
                    guard let session = self?.proxyManager.automatic, session.profile == path else { return }
                    session.refresh()
                })
            autoItem.isEnabled = !preparing
            menu.addItem(autoItem)

            let selectors = RouteSelectorStore.shared.selectors(for: path)
            if !selectors.isEmpty {
                let routesItem = NSMenuItem(title: String(localized: "Route"), action: nil, keyEquivalent: "")
                let routesSubmenu = NSMenu(title: String(localized: "Route"))

                if selectors.count == 1, let selector = selectors.first {
                    addRouteOptions(selector, profile: profile, to: routesSubmenu)
                } else {
                    for selector in selectors {
                        let selectorItem = NSMenuItem(title: selector.tag, action: nil, keyEquivalent: "")
                        let selectorSubmenu = NSMenu(title: selector.tag)
                        addRouteOptions(selector, profile: profile, to: selectorSubmenu)
                        selectorItem.submenu = selectorSubmenu
                        routesSubmenu.addItem(selectorItem)
                    }
                }

                routesItem.isEnabled = !preparing
                routesItem.submenu = routesSubmenu
                menu.addItem(routesItem)
            }
        }

        menu.addItem(.separator())

        // Connection status label
        let statusTitle: String
        if let mode = proxyManager.preparingMode {
            if proxyManager.automatic?.switchingMode == true {
                statusTitle = String(format: String(localized: "Switching to %@…"), mode.displayName)
            } else if proxyManager.automaticStatus?.checking == true {
                statusTitle = String(format: String(localized: "Checking routes for %@ · not connected"), mode.displayName)
            } else {
                statusTitle = String(localized: "Waiting for a verified route · VPN not connected")
            }
        } else if let status = proxyManager.automaticStatus {
            let checking = status.checking && status.tag != nil ? String(localized: " · checking…") : ""
            statusTitle = status.title + checking
        } else if proxyManager.isRunning, let mode = proxyManager.currentMode {
            statusTitle = String(format: String(localized: "Connected · %@"), mode.displayName)
        } else {
            statusTitle = proxyManager.lastStartFailure ?? String(localized: "Disconnected")
        }
        let statusLabel = NSMenuItem(title: statusTitle, action: nil, keyEquivalent: "")
        statusLabel.isEnabled = false
        menu.addItem(statusLabel)

        let hasProfile = profileManager.activeProfile != nil && !preparing
        let port = profileManager.activeProfile.map { profileManager.socks5Port(for: $0) }
            ?? ProfileManager.defaultSocks5Port
        let activeMode = proxyManager.currentMode

        // SOCKS5 connect (always visible; checkmark when active)
        let socks5Item = NSMenuItem(
            title: String(format: String(localized: "SOCKS5  (port %d)"), port),
            action: #selector(connectSocks5),
            keyEquivalent: ""
        )
        socks5Item.target = self
        socks5Item.isEnabled = hasProfile
        if case .socks5 = activeMode { socks5Item.state = .on }
        menu.addItem(socks5Item)

        // TUN connect (always visible; checkmark when active)
        let tunItem = NSMenuItem(
            title: String(localized: "TUN  (full VPN)"),
            action: #selector(connectTun),
            keyEquivalent: ""
        )
        tunItem.target = self
        tunItem.isEnabled = hasProfile
        if activeMode == .tun { tunItem.state = .on }
        menu.addItem(tunItem)

        if proxyManager.isRunning || preparing {
            let title = preparing ? String(localized: "Cancel connection") : String(localized: "Disconnect")
            let disconnectItem = NSMenuItem(title: title, action: #selector(disconnect), keyEquivalent: "")
            disconnectItem.target = self
            menu.addItem(disconnectItem)
        }

        menu.addItem(.separator())

        // Logs
        let logsItem = NSMenuItem(title: String(localized: "Open Logs"), action: #selector(openLogs), keyEquivalent: "")
        logsItem.target = self
        menu.addItem(logsItem)

        // Settings
        let settingsItem = NSMenuItem(title: String(localized: "Settings..."), action: #selector(openSettings), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)

        // Version info
        let appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? ""
        let sbVersion = proxyManager.singBoxVersion
        let sbPart = sbVersion.isEmpty ? String(localized: "sing-box: not found") : "sing-box \(sbVersion)"
        let versionTitle = "YurecClient \(appVersion) (\(build))  ·  \(sbPart)"
        let versionItem = NSMenuItem(title: versionTitle, action: nil, keyEquivalent: "")
        versionItem.isEnabled = false
        menu.addItem(versionItem)

        // Quit
        let quitItem = NSMenuItem(title: String(localized: "Quit"), action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        // A ping result can arrive while AppKit is tracking the submenu.
        if let ping = proxyManager.automaticStatus?.metrics?.ping,
           let row = statusItem.menu?.items.compactMap(\.submenu).flatMap(\.items)
               .first(where: { $0.identifier == AutomaticRouteMenu.pingRow }) {
            row.title = AutomaticRouteMenu.pingTitle(ping)
        }
        // AppKit continues tracking the original menu while it is open.
        // Update that instance during startup, including the final transition
        // from "Cancel connection" to "Disconnect" or a failed start.
        if showingPreparation, let visible = statusItem.menu {
            visible.removeAllItems()
            for item in menu.items {
                menu.removeItem(item)
                visible.addItem(item)
            }
        } else {
            statusItem.menu = menu
        }
        showingPreparation = preparing
    }

    private func addRouteOptions(
        _ selector: RouteSelectorDescriptor,
        profile: Profile,
        to menu: NSMenu
    ) {
        let selected = RoutePreferences.read(profile.path).policy == nil
            ? RouteSelectorStore.shared.selectedOption(for: selector, profileURL: profile.path)
            : proxyManager.automaticStatus?.tag
        for option in selector.options {
            let item = NSMenuItem(
                title: selector.directOptions.contains(option) ? option + String(localized: " · without VPN") : option,
                action: #selector(selectRoute(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = RouteSelectionMenuValue(
                profileURL: profile.path,
                selectorTag: selector.tag,
                option: option
            )
            item.state = option == selected ? .on : .off
            menu.addItem(item)
        }
    }

    // MARK: - Actions

    @objc private func selectProfile(_ sender: NSMenuItem) {
        guard let profile = sender.representedObject as? Profile else { return }
        guard profile.path != profileManager.activeProfile?.path else { return }
        let previousMode = proxyManager.currentMode
        afterStopping {
            guard let current = self.profileManager.profiles.first(where: { $0.id == profile.id }) else { return }
            self.profileManager.setActiveProfile(current)
            if let mode = previousMode {
                let port = self.profileManager.socks5Port(for: current)
                self.beginConnect(to: mode == .tun ? .tun : .socks5(port: port), profile: current)
            }
        }
    }

    private func afterStopping(_ action: @escaping () -> Void) {
        guard proxyManager.preparingMode == nil else { return }
        guard proxyManager.isRunning else { action(); return }
        let path = profileManager.activeProfile?.path
        Task { @MainActor in
            guard await proxyManager.stopForRestart() else {
                if !proxyManager.isRunning { showStartFailureAlert() }
                return
            }
            guard profileManager.activeProfile?.path == path else { return }
            action()
        }
    }

    @objc private func selectRoute(_ sender: NSMenuItem) {
        guard let value = sender.representedObject as? RouteSelectionMenuValue,
              let profile = profileManager.activeProfile,
              profile.path.standardizedFileURL == value.profileURL.standardizedFileURL else {
            return
        }

        let selectors = RouteSelectorStore.shared.selectors(for: profile.path)
        guard let selector = selectors.first(where: { $0.tag == value.selectorTag }),
              selector.options.contains(value.option),
              RoutePreferences.read(profile.path).policy != nil ||
                RouteSelectorStore.shared.selectedOption(for: selector, profileURL: profile.path) != value.option else {
            return
        }

        let previousMode = proxyManager.currentMode
        if previousMode != nil {
            let alert = NSAlert()
            alert.messageText = String(localized: "Switch to a manual route?")
            alert.informativeText = String(localized: "This turns off automatic routing and briefly disconnects the VPN.")
            alert.addButton(withTitle: String(localized: "Switch"))
            alert.addButton(withTitle: String(localized: "Cancel"))
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        afterStopping {
            guard self.profileManager.activeProfile?.path == profile.path,
                  RouteSelectorStore.shared.selectors(for: profile.path).contains(selector) else { return }
            var preferences = RoutePreferences.read(profile.path)
            preferences.policy = nil
            preferences.save(profile.path)
            RouteSelectorStore.shared.setSelectedOption(
                value.option, selectorTag: value.selectorTag, profileURL: profile.path
            )
            self.buildMenu()
            if let mode = previousMode { self.beginConnect(to: mode, profile: profile) }
        }
    }

    @objc private func connectSocks5() {
        guard let profile = profileManager.activeProfile else { showNoProfileAlert(); return }
        if case .socks5 = proxyManager.currentMode { return }
        let port = profileManager.socks5Port(for: profile)
        connect(to: .socks5(port: port), profile: profile)
    }

    @objc private func connectTun() {
        guard let profile = profileManager.activeProfile else { showNoProfileAlert(); return }
        if proxyManager.currentMode == .tun { return }
        connect(to: .tun, profile: profile)
    }

    private func connect(to mode: ConnectionMode, profile: Profile) {
        guard proxyManager.preparingMode == nil else { return }
        guard proxyManager.isRunning else { beginConnect(to: mode, profile: profile); return }
        Task { @MainActor in
            if !(await proxyManager.switchMode(to: mode, profilePath: profile.path.path)),
               !proxyManager.isRunning { showStartFailureAlert() }
        }
    }

    @objc private func disconnect() {
        pendingMode = nil
        stopPulse()
        proxyManager.stop()
    }

    /// Shows the connecting icon immediately, then calls proxyManager.start().
    /// If start() fails synchronously (returns with isRunning still false),
    /// pendingMode is cleared and the off icon is restored.
    private func beginConnect(to mode: ConnectionMode, profile: Profile) {
        pendingMode = mode
        applyIconState(derivedState())
        let started = proxyManager.start(profilePath: profile.path.path, mode: mode)
        pendingMode = nil
        if !started {
            applyIconState(derivedState())
            showStartFailureAlert()
        }
    }

    @objc private func openLogs() {
        let logFile = ProxyManager.singBoxLogURL
        if FileManager.default.fileExists(atPath: logFile.path) {
            NSWorkspace.shared.activateFileViewerSelecting([logFile])
        } else {
            NSWorkspace.shared.open(logFile.deletingLastPathComponent())
        }
    }

    @objc private func openSettings() {
        SettingsWindowController.shared.showWindow()
    }

    @objc private func quitApp() {
        proxyManager.stop()
        NSApplication.shared.terminate(nil)
    }

    private func showNoProfileAlert() {
        let alert = NSAlert()
        alert.messageText = String(localized: "No Profile Selected")
        alert.informativeText = String(localized: "Please create or select a profile in Settings before enabling.")
        alert.alertStyle = .warning
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    private func showStartFailureAlert() {
        guard let message = proxyManager.lastStartFailure else { return }
        let alert = NSAlert()
        alert.messageText = String(localized: "Connection Not Started")
        alert.informativeText = message
        alert.alertStyle = .warning
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }
}
