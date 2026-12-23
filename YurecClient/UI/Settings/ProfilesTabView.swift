import SwiftUI
import AppKit

struct ProfilesTabView: View {
    @ObservedObject private var profileManager: ProfileManager
    @ObservedObject private var proxy = ProxyManager.shared

    init(profileManager: ProfileManager = .shared) {
        self.profileManager = profileManager
    }

    @ObservedObject private var routingStore = AppRoutingStore.shared
    @State private var selectedProfileID: UUID?
    @State private var profileToRename: Profile?
    @State private var labelOptions: [RouteLabelOption] = []
    @State private var showNewProfileSheet = false
    @State private var showAddSubscriptionSheet = false
    @State private var refreshingProfileID: UUID?
    @State private var errorMessage: String?
    @State private var showError = false
    @State private var importResultMessage = ""
    @State private var showImportResult = false
    @State private var socks5PortText: String = ""
    // Per-profile app routing state
    @State private var profileOverride: Bool = false
    @State private var profileEntries: [AppRoutingEntry] = []

    var selectedProfile: Profile? {
        profileManager.profiles.first(where: { $0.id == selectedProfileID })
    }

    private var selectedIsConnected: Bool {
        guard let profile = selectedProfile else { return false }
        return (proxy.isRunning || proxy.preparingMode != nil) && proxy.currentProfilePath == profile.path.path
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            // The profile list and application list scroll independently. Keep actions
            // outside both lists, regardless of how many items the profile inherits.
            GeometryReader { space in
                HStack(alignment: .top, spacing: 16) {
                    profileList
                        .frame(width: min(320, max(194, space.size.width * 0.33)))
                    if let profile = selectedProfile {
                        profileSettings(for: profile)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    } else {
                        Text("Choose a profile or add a subscription.")
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            }
            Divider()
            toolbar
        }
        .padding(12)
        .sheet(item: $profileToRename) { profile in
            RenameProfileSheet(profile: profile) { name in
                try profileManager.renameProfile(profile, to: name)
            }
        }
        .sheet(isPresented: $showNewProfileSheet) {
            NewProfileSheet(isPresented: $showNewProfileSheet) { name in
                createProfile(name: name)
            }
        }
        .sheet(isPresented: $showAddSubscriptionSheet) {
            AddSubscriptionSheet(isPresented: $showAddSubscriptionSheet) { name, url in
                addFromSubscription(name: name, url: url)
            }
        }
        .alert("Error", isPresented: $showError, presenting: errorMessage) { _ in
            Button("OK") {}
        } message: { msg in Text(msg) }
        .alert("Profiles", isPresented: $showImportResult) {
            Button("OK") {}
        } message: {
            Text(importResultMessage)
        }
    }

    private var profileList: some View {
        List(profileManager.profiles, selection: $selectedProfileID) { profile in
            HStack(spacing: 10) {
                let host = profileManager.subscriptionURL(for: profile)?.host
                Image(systemName: host == nil ? "doc.text" : "link")
                    .foregroundStyle(.secondary)
                    .frame(width: 20)
                VStack(alignment: .leading, spacing: 2) {
                    Text(profile.name).font(.body).lineLimit(1)
                    Text(verbatim: host ?? profile.path.lastPathComponent)
                        .font(.caption).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                }
                Spacer()
                if profileManager.activeProfile?.id == profile.id {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.tint)
                        .accessibilityLabel("Active")
                }
            }
            .help(profile.name)
            .tag(profile.id)
        }
        .listStyle(.inset)
        .scrollIndicators(.visible)
        .accessibilityIdentifier("profiles.list")
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color(nsColor: .separatorColor)))
        .onAppear {
            if selectedProfileID == nil { selectedProfileID = profileManager.activeProfile?.id }
        }
        .onChange(of: profileManager.profiles.map(\.id)) { ids in
            if selectedProfileID.map({ !ids.contains($0) }) ?? true {
                selectedProfileID = profileManager.activeProfile?.id ?? ids.first
            }
        }
        .onChange(of: selectedProfileID) { _ in loadSettingsForSelected() }
        .onReceive(profileManager.$profiles) { _ in loadLabelOptions() }
    }

    private var toolbar: some View {
        HStack(spacing: 8) {
            Button("Add from URL...") { showAddSubscriptionSheet = true }
                .accessibilityIdentifier("profiles.add")
            Menu("Add Other") {
                Button("Add JSON File...") { pickFile() }
                Button("Import Folder...") { importFolder() }
                Button("New Profile...") { showNewProfileSheet = true }
            }
            .fixedSize()
            Spacer()
            Button("Remove") { removeSelected() }
                .disabled(selectedProfile == nil || selectedProfileID == refreshingProfileID || selectedIsConnected)
                .help(selectedIsConnected ? String(localized: "Disconnect this profile before removing it.") : String(localized: "Remove the selected profile"))
                .accessibilityIdentifier("profiles.remove")
            Button("Open in Editor") { openSelected() }
                .disabled(selectedProfileID == nil)
                .accessibilityIdentifier("profiles.editor")
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: - Per-profile settings panel

    @ViewBuilder
    private func profileSettings(for profile: Profile) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            // Port
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(verbatim: profile.name)
                        .font(.headline)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(profile.name)
                    Spacer()
                    Button("Rename...") { profileToRename = profile }
                        .fixedSize()
                        .accessibilityIdentifier("profiles.rename")
                        .controlSize(.small)
                        .disabled(refreshingProfileID != nil)
                }
                HStack(spacing: 8) {
                    Text("SOCKS5 Port:")
                    TextField("2080", text: $socks5PortText)
                        .frame(width: 70)
                        .onSubmit { savePort() }
                    Spacer()
                    if !labelOptions.isEmpty {
                        Menu("Route labels") {
                            ForEach(labelOptions) { route in
                                Button { editLabel(route, profile: profile) } label: {
                                    Text(verbatim: route.tag)
                                }
                            }
                        }
                        .fixedSize()
                        .controlSize(.small)
                        .accessibilityIdentifier("profiles.routeLabels")
                        .help("Set a country or group for automatic routing. This does not switch routes.")
                        .disabled(selectedIsConnected || refreshingProfileID != nil)
                    }
                }
            }

            // Subscription section
            if let subURL = profileManager.subscriptionURL(for: profile) {
                Divider()
                subscriptionSection(for: profile, url: subURL)
            }

            Divider()

            // App routing override section
            appRoutingSection(for: profile)
        }
    }

    @ViewBuilder
    private func subscriptionSection(for profile: Profile, url: URL) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Subscription")
                .font(.caption)
                .foregroundColor(.secondary)
            HStack(spacing: 8) {
                Text(verbatim: url.host ?? String(localized: "Subscription"))
                    .font(.caption)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundColor(.secondary)
                Spacer()
                if refreshingProfileID == profile.id {
                    ProgressView()
                        .scaleEffect(0.7)
                        .frame(width: 50, height: 20)
                } else {
                    Button("Update") { refreshSubscription(profile) }
                        .accessibilityIdentifier("profiles.refresh")
                        .disabled(proxy.preparingMode != nil && selectedIsConnected)
                        .controlSize(.small)
                        .disabled(refreshingProfileID != nil)
                }
            }
        }
    }

    @ViewBuilder
    private func appRoutingSection(for profile: Profile) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            // Header + override toggle
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("App Routing · SOCKS5")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    if !profileOverride {
                        Text(String(format: String(localized: "Shared list · %d"), routingStore.globalEntries.count))
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                }
                Spacer()
                Toggle("Override global", isOn: Binding(
                    get: { profileOverride },
                    set: { value in
                        // Loading another profile must not seed an intentionally empty list.
                        profileOverride = value
                        routingStore.setOverridesGlobal(value, for: profile)
                        if value && profileEntries.isEmpty {
                            profileEntries = routingStore.globalEntries
                            routingStore.setEntries(profileEntries, for: profile)
                        }
                    }
                ))
                .toggleStyle(.switch)
                .controlSize(.small)
            }

            if profileOverride {
                // Editable profile-specific list
                AppRoutingListView(
                    entries: profileEntries,
                    onAdd: { addProfileApp(for: profile) },
                    onRemove: { id in
                        profileEntries.removeAll { $0.id == id }
                        routingStore.setEntries(profileEntries, for: profile)
                    }
                )
                .frame(minHeight: 80)
            } else {
                // Read-only view of inherited global list
                ScrollView {
                    inheritedGlobalView
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .scrollIndicators(.visible)
                .accessibilityIdentifier("profiles.inheritedApps")
            }

            reconnectNoteIfNeeded
        }
        .padding(.bottom, 4)
    }

    // Read-only list showing the global entries the profile inherits
    @ViewBuilder
    private var inheritedGlobalView: some View {
        let globals = routingStore.globalEntries
        if globals.isEmpty {
            Text("No global defaults configured — go to General to add apps.")
                .font(.caption)
                .foregroundStyle(.secondary)
        } else {
            LazyVStack(spacing: 0) {
                ForEach(globals) { entry in
                    HStack(spacing: 8) {
                        Image(nsImage: entry.icon(size: 16))
                            .resizable().frame(width: 16, height: 16)
                        Text(entry.displayName).font(.callout).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Text("inherited")
                            .fixedSize()
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(Color(NSColor.tertiaryLabelColor).opacity(0.15))
                            .clipShape(Capsule())
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    if entry.id != globals.last?.id { Divider() }
                }
            }
            .background(Color(NSColor.controlBackgroundColor).opacity(0.5))
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .stroke(Color(NSColor.separatorColor), lineWidth: 0.5)
            )
        }
    }

    @ViewBuilder
    private var reconnectNoteIfNeeded: some View {
        if proxy.isRunning, case .socks5 = proxy.currentMode {
            Label("Changes take effect after reconnecting SOCKS5.", systemImage: "info.circle")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - Profile actions

    private func pickFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        if panel.runModal() == .OK, let url = panel.url {
            do { try profileManager.addProfile(from: url) }
            catch { present(error) }
        }
    }

    private func removeSelected() {
        guard let profile = selectedProfile, !selectedIsConnected, profile.id != refreshingProfileID else { return }
        let confirm = NSAlert()
        confirm.messageText = String(localized: "Remove profile?")
        confirm.informativeText = String(format: String(localized: "The local file for “%@” will be deleted."), profile.name)
        confirm.addButton(withTitle: String(localized: "Cancel"))
        confirm.addButton(withTitle: String(localized: "Remove")).hasDestructiveAction = true
        guard confirm.runModal() == .alertSecondButtonReturn,
              selectedProfile?.id == profile.id, !selectedIsConnected, profile.id != refreshingProfileID else { return }
        do {
            try profileManager.removeProfile(profile)
            selectedProfileID = profileManager.activeProfile?.id
        } catch { present(error) }
    }

    private func importFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let summary = try profileManager.importProfiles(from: url)
            importResultMessage = String(format: String(localized: "Imported %d profiles. Skipped %d existing files."),
                                         summary.imported, summary.skipped)
            showImportResult = true
        } catch { present(error) }
    }

    private func openSelected() {
        guard let profile = selectedProfile else { return }
        profileManager.openInEditor(profile)
    }

    private func createProfile(name: String) {
        do { try profileManager.createNewProfile(name: name) }
        catch { present(error) }
    }

    private func addFromSubscription(name: String, url: URL) {
        Task {
            do {
                let imported = try await profileManager.addProfileFromSubscription(name: name, subscriptionURL: url)
                selectedProfileID = imported.id
            } catch {
                await MainActor.run { present(error) }
            }
        }
    }

    private func refreshSubscription(_ profile: Profile) {
        refreshingProfileID = profile.id
        let store = RouteSelectorStore.shared
        let before = store.persistedSelectionSnapshot(for: store.selectors(for: profile.path), profileURL: profile.path)
        Task { @MainActor in
            defer { refreshingProfileID = nil }
            do {
                try await profileManager.refreshProfile(profile)
                let fallbacks = store.reconcileSelectionsAfterRefresh(
                    previousSelections: before, refreshedSelectors: store.selectors(for: profile.path),
                    profileURL: profile.path
                )
                if proxy.currentProfilePath == profile.path.path, let mode = proxy.currentMode {
                    if let automatic = proxy.automatic {
                        // Do not silently relax the country policy or replace the outer tunnel.
                        try automatic.reloadSubscription()
                        return
                    }
                    guard await proxy.stopForRestart(),
                          profileManager.activeProfile?.path == profile.path,
                          proxy.start(profilePath: profile.path.path, mode: mode) else {
                        errorMessage = proxy.lastStartFailure ?? String(localized: "Subscription updated. Please reconnect.")
                        showError = true
                        return
                    }
                }
                if !fallbacks.isEmpty {
                    importResultMessage = String(localized: "The selected route disappeared. Check the new profile default in Route.")
                    showImportResult = true
                }
            } catch { present(error) }
        }
    }

    private func present(_ error: Error) {
        errorMessage = error.localizedDescription
        showError = true
    }

    // MARK: - Settings load/save

    private func loadLabelOptions() {
        guard let profile = selectedProfile, let data = try? Data(contentsOf: profile.path),
              let catalog = RouteCatalog(data) else { labelOptions = []; return }
        labelOptions = catalog.routes.map { RouteLabelOption(id: $0.id, tag: $0.tag) }
    }

    private func editLabel(_ route: RouteLabelOption, profile: Profile) {
        guard !selectedIsConnected, selectedProfileID == profile.id else { return }
        let old = RoutePreferences.read(profile.path).labels[route.id]
        guard let label = RouteLabelOption.edit(route, old: old),
              !selectedIsConnected, selectedProfileID == profile.id,
              let data = try? Data(contentsOf: profile.path),
              RouteCatalog(data)?.routes.contains(where: { $0.id == route.id }) == true else { return }
        var preferences = RoutePreferences.read(profile.path)
        preferences.labels[route.id] = label.country == nil && label.group == nil ? nil : label
        preferences.save(profile.path)
        NotificationCenter.default.post(name: RoutePreferences.labelsChanged, object: profile.path)
    }

    private func loadSettingsForSelected() {
        loadLabelOptions()
        guard let profile = selectedProfile else {
            socks5PortText = ""
            profileOverride = false
            profileEntries = []
            return
        }
        socks5PortText = "\(profileManager.socks5Port(for: profile))"
        profileOverride = routingStore.overridesGlobal(for: profile)
        profileEntries = routingStore.entries(for: profile)
    }

    private func savePort() {
        guard let profile = selectedProfile else { return }
        guard let port = Int(socks5PortText), (1024...65_535).contains(port) else {
            socks5PortText = "\(profileManager.socks5Port(for: profile))"
            errorMessage = String(localized: "Choose a SOCKS5 port between 1024 and 65535.")
            showError = true
            return
        }
        profileManager.setSocks5Port(port, for: profile)
    }

    // MARK: - App routing helpers

    private func addProfileApp(for profile: Profile) {
        let new = pickAppsForRouting(existing: profileEntries)
        profileEntries.append(contentsOf: new)
        routingStore.setEntries(profileEntries, for: profile)
    }
}

// MARK: - Rename Profile Sheet

struct RenameProfileSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var errorMessage: String?
    private let onRename: (String) throws -> Void

    init(profile: Profile, onRename: @escaping (String) throws -> Void) {
        _name = State(initialValue: profile.name)
        self.onRename = onRename
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Rename Profile").font(.headline)
            TextField("Profile name", text: $name)
                .onSubmit { save() }
            Text("Only the display name changes. The subscription, settings and current connection stay the same.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let errorMessage {
                Text(errorMessage).font(.caption).foregroundColor(.red)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 380)
    }

    private func save() {
        do {
            try onRename(name)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

// MARK: - Add Subscription Sheet

struct AddSubscriptionSheet: View {
    @Binding var isPresented: Bool
    var onAdd: (String, URL) -> Void

    @State private var urlText = ""
    @State private var name = ""

    private var parsedURL: URL? {
        let trimmed = urlText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard let url = URL(string: trimmed),
              ProfileManager.subscriptionIdentity(url) != nil else { return nil }
        return url
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Add Subscription").font(.headline)

            VStack(alignment: .leading, spacing: 4) {
                Text("Subscription URL").font(.caption).foregroundColor(.secondary)
                SecureField("https://...", text: $urlText)
                    .frame(width: 360)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("Profile Name (optional)").font(.caption).foregroundColor(.secondary)
                TextField("Use subscription name", text: $name)
                    .frame(width: 360)
                Text("Leave blank to use the name provided by the server.")
                    .font(.caption).foregroundColor(.secondary)
            }

            HStack {
                Spacer()
                Button("Cancel") { isPresented = false }
                Button("Add") { submit() }
                    .disabled(parsedURL == nil)
                    .keyboardShortcut(.return)
            }
        }
        .padding(20)
        .frame(width: 420)
    }

    private func submit() {
        guard let url = parsedURL else { return }
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        isPresented = false
        onAdd(trimmedName, url)
    }
}

// MARK: - New Profile Sheet

struct NewProfileSheet: View {
    @Binding var isPresented: Bool
    var onCreate: (String) -> Void
    @State private var name = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("New Profile").font(.headline)
            TextField("Profile name", text: $name).frame(width: 260)
            HStack {
                Spacer()
                Button("Cancel") { isPresented = false }
                Button("Create") {
                    isPresented = false
                    onCreate(name)
                }
                .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
                .keyboardShortcut(.return)
            }
        }
        .padding(20)
        .frame(width: 320)
    }
}

/// Only display metadata is needed by the settings panel.
private struct RouteLabelOption: Identifiable {
    let id: String
    let tag: String

    static func edit(_ route: RouteLabelOption, old: RoutePreferences.Label?) -> RoutePreferences.Label? {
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
