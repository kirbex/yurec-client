import Foundation

/// Intercepts every request; these tests can never use a real subscription/server.
private final class OfflineSubscription: URLProtocol {
    static let body = Data(#"{"outbounds":[{"type":"direct","tag":"updated"}]}"#.utf8)
    static var requests: [URL] = []
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url, url.host == "subscription.example.test" else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        Self.requests.append(url)
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Self.body)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

private final class Fixture {
    let suite = "ProfileRenameTests.\(UUID().uuidString)"
    let directory: URL
    let defaults: UserDefaults
    let session: URLSession
    let manager: ProfileManager
    let original = Data(#"{"outbounds":[{"type":"direct","tag":"original"}]}"#.utf8)

    init() throws {
        directory = URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        for file in ["a.json", "b.json"] {
            let url = directory.appendingPathComponent(file)
            try original.write(to: url)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
        defaults = UserDefaults(suiteName: suite)!
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [OfflineSubscription.self]
        session = URLSession(configuration: config)
        manager = ProfileManager(profilesDirectory: directory, defaults: defaults,
                                 subscriptionSession: session, watchesChanges: false)
    }

    var first: Profile { manager.profiles.first(where: { $0.path.lastPathComponent == "a.json" })! }
    var second: Profile { manager.profiles.first(where: { $0.path.lastPathComponent == "b.json" })! }
    var subscription: URL { URL(string: "https://subscription.example.test/change-me")! }
    func key(_ prefix: String, _ profile: Profile) -> String { prefix + profile.path.absoluteString }
    var preferences: NSDictionary { (defaults.persistentDomain(forName: suite) ?? [:]) as NSDictionary }

    deinit {
        session.invalidateAndCancel()
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: directory)
    }
}

@main
private enum ProfileRenameTests {
    @MainActor static func main() async throws {
        try displayNameDoesNotMutateFileOrSettings()
        try nameSurvivesReloadAndNewManager()
        try await liveUpdateUsesOriginalSubscriptionAndPath()
        try invalidNamesAreRejectedAtomically()
        try duplicateNamesAreRejected()
        try missingAndForeignProfilesAreRejected()
        try deletingProfileClearsNameOnlyAfterSuccess()
        try nonActiveRenameDoesNotChangeSelection()
        try rejectInvalidFilenamesAndPorts()
        try importFolder()
        print("Profile rename tests passed (10 scenarios, isolated preferences and mocked HTTP)")
    }

    private static func importFolder() throws {
        let f = try Fixture()
        let dir = f.directory.appendingPathComponent("source")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("c.json")
        try f.original.write(to: file)
        try f.original.write(to: dir.appendingPathComponent("a.json"))
        let invalid = dir.appendingPathComponent("invalid.json")
        try Data("[]".utf8).write(to: invalid)
        expectThrows { _ = try f.manager.importProfiles(from: dir) }
        expect(f.manager.profiles.count == 2, "invalid batch must not partially import")
        try FileManager.default.removeItem(at: invalid)
        let result = try f.manager.importProfiles(from: dir)
        expect(result.imported == 1 && result.skipped == 1, "preserve existing files")
        let attrs = try FileManager.default.attributesOfItem(atPath: f.directory.appendingPathComponent("c.json").path)
        expect(attrs[.posixPermissions] as? Int == 0o600, "private file permissions")
        let repeated = try f.manager.importProfiles(from: dir)
        expect(repeated.imported == 0 && repeated.skipped == 2, "repeated import")
    }

    private static func rejectInvalidFilenamesAndPorts() throws {
        let f = try Fixture()
        for name in ["", "one/two", ".hidden", "bad\nname"] {
            expectThrows { try f.manager.createNewProfile(name: name) }
        }
        f.manager.setSocks5Port(80, for: f.first)
        expect(f.manager.socks5Port(for: f.first) == ProfileManager.defaultSocks5Port, "reject a privileged port")
        f.manager.setSocks5Port(65_535, for: f.first)
        expect(f.manager.socks5Port(for: f.first) == 65_535, "accept the last allowed port")
    }

    private static func displayNameDoesNotMutateFileOrSettings() throws {
        let f = try Fixture()
        let profile = f.first
        f.manager.setActiveProfile(profile)
        f.defaults.set(f.subscription.absoluteString, forKey: f.key("subscriptionURL_", profile))
        f.manager.setSocks5Port(2081, for: profile)
        f.defaults.set(true, forKey: f.key("appRouting.profile.override.", profile))
        f.defaults.set(Data("test-routing-settings".utf8), forKey: f.key("appRouting.profile.entries.", profile))
        f.defaults.set("test-route", forKey: f.key("route-selector-choice.", profile))
        let before = f.preferences
        let attributes = try FileManager.default.attributesOfItem(atPath: profile.path.path)
        try f.manager.renameProfile(profile, to: "  Основной 🇫🇮  ")
        expect(f.first.name == "Основной 🇫🇮", "trimmed Unicode name must be displayed immediately")
        expect(f.first.id == profile.id && f.first.path == profile.path, "identity must not change")
        expect(f.manager.activeProfile == f.first, "active header gets the same display name")
        try expect(try Data(contentsOf: profile.path) == f.original, "rename must not rewrite config")
        let afterAttributes = try FileManager.default.attributesOfItem(atPath: profile.path.path)
        for key in [FileAttributeKey.modificationDate, .posixPermissions, .systemFileNumber] {
            expect((attributes[key] as? NSObject) == (afterAttributes[key] as? NSObject), "file metadata must stay unchanged")
        }
        let after = f.preferences.mutableCopy() as! NSMutableDictionary
        after.removeObject(forKey: "profileDisplayName.v1.\(profile.path.standardizedFileURL.absoluteString)")
        expect(after == before, "only the display-name preference may change")
        expect(f.manager.subscriptionURL(for: f.first) == f.subscription, "subscription binding stays live")
        expect(f.manager.socks5Port(for: f.first) == 2081, "per-profile port is retained")
        try expect(try FileManager.default.contentsOfDirectory(atPath: f.directory.path).sorted() == ["a.json", "b.json"],
               "no renamed, duplicate or temporary profile files are created")
    }

    private static func nameSurvivesReloadAndNewManager() throws {
        let f = try Fixture()
        let id = f.first.id
        try f.manager.renameProfile(f.first, to: "Рабочий / основной")
        f.manager.loadProfiles()
        expect(f.first.name == "Рабочий / основной" && f.first.id == id, "list reload preserves name and selection ID")
        let reloaded = ProfileManager(profilesDirectory: f.directory, defaults: UserDefaults(suiteName: f.suite)!,
                                      subscriptionSession: f.session, watchesChanges: false)
        expect(reloaded.activeProfile?.name == "Рабочий / основной", "fresh manager restores persisted display name")
        expect(reloaded.activeProfile?.path == f.first.path, "active path remains the same")
    }

    private static func liveUpdateUsesOriginalSubscriptionAndPath() async throws {
        let f = try Fixture()
        let originalProfile = f.first
        f.defaults.set(f.subscription.absoluteString, forKey: f.key("subscriptionURL_", originalProfile))
        f.manager.setSocks5Port(2082, for: originalProfile)
        try f.manager.renameProfile(originalProfile, to: "Live profile")
        let count = OfflineSubscription.requests.count
        // A pre-rename UI snapshot can still be used by an already queued update.
        try await f.manager.refreshProfile(originalProfile)
        f.manager.loadProfiles()
        expect(OfflineSubscription.requests.count == count + 1 && OfflineSubscription.requests.last == f.subscription,
               "Update must use the original subscription through mocked HTTP")
        try expect(try Data(contentsOf: originalProfile.path) == OfflineSubscription.body, "Update replaces original file contents")
        expect(f.first.name == "Live profile" && f.first.id == originalProfile.id, "Update retains display name and selection")
        expect(f.manager.activeProfile?.name == "Live profile", "active name survives Update")
        expect(f.manager.socks5Port(for: f.first) == 2082, "Update preserves port")
    }

    private static func invalidNamesAreRejectedAtomically() throws {
        let f = try Fixture()
        let profile = f.first
        for name in ["https://example.test/change-me", "", " \n ", "x\ny", "x\ty", "x\0y", "x\u{2028}y", String(repeating: "a", count: 81)] {
            let before = f.preferences
            expectThrows { try f.manager.renameProfile(profile, to: name) }
            expect(f.first == profile && f.preferences == before, "invalid name must not change any state")
        }
        try f.manager.renameProfile(profile, to: String(repeating: "я", count: 80))
        expect(f.first.name.count == 80, "80 characters are accepted")
    }

    private static func duplicateNamesAreRejected() throws {
        let f = try Fixture()
        try f.manager.renameProfile(f.first, to: "Primary")
        let before = f.preferences
        expectThrows { try f.manager.renameProfile(f.second, to: "primary") }
        expect(f.second.name == "b" && f.preferences == before, "case-insensitive duplicate is rejected without mutation")
        try f.manager.renameProfile(f.first, to: "PRIMARY")
        expect(f.first.name == "PRIMARY", "same profile may change only the case of its name")
    }

    private static func missingAndForeignProfilesAreRejected() throws {
        let f = try Fixture()
        let removed = f.first
        let before = f.preferences
        try FileManager.default.removeItem(at: removed.path)
        expectThrows { try f.manager.renameProfile(removed, to: "Missing") }
        let foreign = Profile(path: f.directory.appendingPathComponent("outside.json"))
        try f.original.write(to: foreign.path)
        expectThrows { try f.manager.renameProfile(foreign, to: "Not loaded") }
        expect(f.preferences == before, "missing or unowned entry must not create an alias")
    }

    private static func deletingProfileClearsNameOnlyAfterSuccess() throws {
        let f = try Fixture()
        let profile = f.first
        f.defaults.set(f.subscription.absoluteString, forKey: f.key("subscriptionURL_", profile))
        try f.manager.renameProfile(profile, to: "Old name")
        try f.manager.removeProfile(f.first)
        f.manager.loadProfiles()
        try f.original.write(to: profile.path)
        f.manager.loadProfiles()
        expect(f.first.name == "a", "a newly created file must not inherit the removed display name: \(f.first.name)")
        expect(f.manager.subscriptionURL(for: f.first) == nil, "a newly created file must not inherit the removed subscription")

        try f.manager.renameProfile(f.first, to: "Keep on failure")
        f.defaults.set(f.subscription.absoluteString, forKey: f.key("subscriptionURL_", f.first))
        try FileManager.default.removeItem(at: f.first.path)
        let before = f.preferences
        expectThrows { try f.manager.removeProfile(f.first) }
        expect(f.preferences == before, "failed delete must not discard profile metadata")
    }

    private static func nonActiveRenameDoesNotChangeSelection() throws {
        let f = try Fixture()
        let active = f.manager.activeProfile
        try f.manager.renameProfile(f.second, to: "Backup")
        expect(f.manager.activeProfile == active, "renaming another profile must not select or connect it")
        f.manager.loadProfiles()
        expect(f.manager.activeProfile == active, "reload also keeps active identity")
    }

    private static func expect(_ condition: @autoclosure () throws -> Bool, _ message: String) rethrows {
        guard try condition() else { fatalError(message) }
    }
    private static func expectThrows(_ body: () throws -> Void) {
        do { try body(); fatalError("Expected a validation error") } catch {}
    }
}
