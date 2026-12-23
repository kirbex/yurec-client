import Foundation

private final class SubscriptionFixtureProtocol: URLProtocol {
    struct Reply {
        var title: String? = nil
        var status = 200
        var body = Data(#"{"outbounds":[{"type":"direct","tag":"fixture"}]}"#.utf8)
    }
    static var replies: [String: Reply] = [:]
    static var requests: [URL] = []
    static var beforeReply: (() -> Void)?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url, url.host?.lowercased() == "subscription.example.test" else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        if url.path == "/offline" {
            let error = NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut,
                                userInfo: [NSLocalizedDescriptionKey: url.absoluteString])
            client?.urlProtocol(self, didFailWithError: error)
            return
        }
        Self.requests.append(url)
        Self.beforeReply?()
        let reply = Self.replies[url.path] ?? Reply()
        let headers = reply.title.map { ["profile-title": $0] }
        let response = HTTPURLResponse(url: url, statusCode: reply.status, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: reply.body)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@MainActor private final class Fixture {
    let directory: URL
    let suite = "SubscriptionImportTests.\(UUID().uuidString)"
    let defaults: UserDefaults
    let session: URLSession
    let manager: ProfileManager
    init() throws {
        directory = URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent(UUID().uuidString)
        defaults = UserDefaults(suiteName: suite)!
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SubscriptionFixtureProtocol.self]
        session = URLSession(configuration: configuration)
        manager = ProfileManager(profilesDirectory: directory, defaults: defaults,
                                 subscriptionSession: session, watchesChanges: false)
        SubscriptionFixtureProtocol.replies = [:]
        SubscriptionFixtureProtocol.requests = []
        SubscriptionFixtureProtocol.beforeReply = nil
    }
    func url(_ path: String) -> URL { URL(string: "https://subscription.example.test/\(path)")! }
    func profile(_ name: String) -> Profile { manager.profiles.first(where: { $0.name == name })! }
    var preferences: NSDictionary { (defaults.persistentDomain(forName: suite) ?? [:]) as NSDictionary }
    deinit {
        session.invalidateAndCancel()
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: directory)
    }
}

@main @MainActor private enum SubscriptionImportTests {
    static func main() async throws {
        try await sameHostPreservesLegacyProfile()
        try await serverTitlesAndIndependentRefresh()
        try await duplicateLabelsGetSuffixes()
        try await manualNameTakesPriority()
        try await duplicateURLIsRejectedWithoutFetching()
        try await concurrentDuplicateImportIsRejected()
        try await invalidOrMissingTitlesFallBack()
        try await failedImportsLeaveNoArtifacts()
        try await newNamesAndURLsSurviveReload()
        try await deletedProfileStaysDeleted()
        try await localEditWinsDuringRefresh()
        try await invalidRefreshPreservesProfile()
        try await firstProfileBecomesActive()
        try await queryValuesRemainDistinct()
        try await URLIsNotADisplayName()
        try await privateURLInErrors()
        print("Subscription import tests passed (16 scenarios, offline HTTP and isolated profiles)")
    }

    private static func privateURLInErrors() async throws {
        let f = try Fixture()
        let url = f.url("offline?token=change-me")
        do {
            try await f.manager.addProfileFromSubscription(name: "", subscriptionURL: url)
            fatalError("offline import should fail")
        } catch {
            expect(!error.localizedDescription.contains("change-me"), "download errors must hide subscription URLs")
        }
        let profile = Profile(path: f.directory.appendingPathComponent("safe.json"), name: url.absoluteString)
        expect(profile.name == "safe", "legacy labels must not reveal a URL")
    }

    private static func sameHostPreservesLegacyProfile() async throws {
        let f = try Fixture()
        try f.manager.createNewProfile(name: "subscription.example.test")
        f.manager.loadProfiles()
        let legacy = f.profile("subscription.example.test")
        let before = try Data(contentsOf: legacy.path)
        f.manager.setActiveProfile(legacy)
        f.manager.setSocks5Port(2087, for: legacy)
        let legacyURL = f.url("legacy-change-me")
        f.defaults.set(legacyURL.absoluteString, forKey: "subscriptionURL_\(legacy.path.absoluteString)")
        try await f.manager.addProfileFromSubscription(name: "subscription.example.test", subscriptionURL: f.url("new-change-me"))
        expect(f.manager.profiles.count == 2, "same hostname must permit a second subscription")
        let imported = f.profile("subscription.example.test (2)")
        expect(imported.path != legacy.path, "new subscription gets its own file")
        try expect(try Data(contentsOf: legacy.path) == before, "legacy file must not change")
        expect(f.manager.activeProfile?.path == legacy.path, "adding a subscription must not switch the active profile")
        expect(f.manager.socks5Port(for: legacy) == 2087 && f.manager.subscriptionURL(for: legacy) == legacyURL,
               "legacy settings and original subscription must survive")
    }

    private static func serverTitlesAndIndependentRefresh() async throws {
        let f = try Fixture()
        SubscriptionFixtureProtocol.replies["/alice-change-me"] = .init(title: "base64:" + Data("Алиса 🇫🇮".utf8).base64EncodedString())
        SubscriptionFixtureProtocol.replies["/bob-change-me"] = .init(title: "Bob")
        try await f.manager.addProfileFromSubscription(name: "", subscriptionURL: f.url("alice-change-me"))
        try await f.manager.addProfileFromSubscription(name: "", subscriptionURL: f.url("bob-change-me"))
        let alice = f.profile("Алиса 🇫🇮")
        let bob = f.profile("Bob")
        expect(f.manager.subscriptionURL(for: bob) == f.url("bob-change-me"),
               "new subscription metadata must use the same path returned by loadProfiles")
        let aliceBefore = try Data(contentsOf: alice.path)
        f.manager.setSocks5Port(2088, for: bob)
        let fresh = Data(#"{"outbounds":[{"type":"direct","tag":"updated-bob"}]}"#.utf8)
        SubscriptionFixtureProtocol.replies["/bob-change-me"] = .init(title: "Renamed on server", body: fresh)
        try await f.manager.refreshProfile(bob)
        f.manager.loadProfiles()
        try expect(try Data(contentsOf: bob.path) == fresh, "Update writes only the selected subscription's file")
        try expect(try Data(contentsOf: alice.path) == aliceBefore, "Update must not touch another subscription on the same host")
        expect(SubscriptionFixtureProtocol.requests.last == f.url("bob-change-me"), "Update uses its own stored URL")
        expect(f.profile("Bob").path == bob.path && f.manager.socks5Port(for: bob) == 2088,
               "Update preserves custom name, path and settings")
    }

    private static func duplicateLabelsGetSuffixes() async throws {
        let f = try Fixture()
        for index in 1...3 {
            SubscriptionFixtureProtocol.replies["/\(index)"] = .init(title: "Shared")
            try await f.manager.addProfileFromSubscription(name: "", subscriptionURL: f.url("\(index)"))
        }
        expect(Set(f.manager.profiles.map(\.name)) == Set(["Shared", "Shared (2)", "Shared (3)"]), "equal server titles must not collide")
        expect(Set(f.manager.profiles.map(\.path)).count == 3, "all subscriptions need separate files")
        let long = String(repeating: "я", count: 80)
        try await f.manager.addProfileFromSubscription(name: long, subscriptionURL: f.url("long-1"))
        try await f.manager.addProfileFromSubscription(name: long, subscriptionURL: f.url("long-2"))
        expect(f.manager.profiles.allSatisfy { $0.name.count <= 80 }, "suffixes respect the name limit")
    }

    private static func manualNameTakesPriority() async throws {
        let f = try Fixture()
        SubscriptionFixtureProtocol.replies["/change-me"] = .init(title: "Server title")
        try await f.manager.addProfileFromSubscription(name: "  Мой / VPN  ", subscriptionURL: f.url("change-me"))
        let profile = f.profile("Мой / VPN")
        let files = try FileManager.default.contentsOfDirectory(at: f.directory, includingPropertiesForKeys: nil)
        expect(files.contains(profile.path), "display text must never create a nested or escaped path")
        expect(profile.path.lastPathComponent.hasPrefix("subscription-") && !profile.path.lastPathComponent.contains("change-me"),
               "filenames use an opaque identity, never credentials or display text")
        let attributes = try FileManager.default.attributesOfItem(atPath: profile.path.path)
        expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600, "imported profiles must be private")
    }

    private static func duplicateURLIsRejectedWithoutFetching() async throws {
        let f = try Fixture()
        try await f.manager.addProfileFromSubscription(name: "First", subscriptionURL: f.url("change-me"))
        let count = SubscriptionFixtureProtocol.requests.count
        let equivalent = URL(string: "https://SUBSCRIPTION.example.test:443/change-me#label")!
        do {
            try await f.manager.addProfileFromSubscription(name: "Other name", subscriptionURL: equivalent)
            fatalError("same subscription URL must not be imported twice")
        } catch {
            expect(error.localizedDescription.contains("already imported"), "duplicate URL gets an actionable Update error")
        }
        expect(SubscriptionFixtureProtocol.requests.count == count && f.manager.profiles.count == 1,
               "duplicate detection must not fetch or create a profile")
    }

    private static func concurrentDuplicateImportIsRejected() async throws {
        let f = try Fixture()
        let first = Task { try await f.manager.addProfileFromSubscription(name: "A", subscriptionURL: f.url("same")) }
        let second = Task { try await f.manager.addProfileFromSubscription(name: "B", subscriptionURL: f.url("same")) }
        var successes = 0
        for task in [first, second] {
            do { _ = try await task.value; successes += 1 } catch {}
        }
        expect(successes == 1 && f.manager.profiles.count == 1, "suspending HTTP must not allow duplicate URL imports")
    }

    private static func invalidOrMissingTitlesFallBack() async throws {
        let f = try Fixture()
        let titles: [String?] = [nil, "base64:%%%", "base64:" + Data("bad\nname".utf8).base64EncodedString(), "base64:" + Data(String(repeating: "x", count: 81).utf8).base64EncodedString()]
        for (index, title) in titles.enumerated() {
            SubscriptionFixtureProtocol.replies["/\(index)"] = .init(title: title)
            try await f.manager.addProfileFromSubscription(name: "", subscriptionURL: f.url("\(index)"))
        }
        expect(f.manager.profiles.count == 4 && f.manager.profiles.allSatisfy { $0.name.hasPrefix("subscription.example.test") },
               "invalid or absent metadata uses a unique hostname label")
    }

    private static func failedImportsLeaveNoArtifacts() async throws {
        let f = try Fixture()
        let before = f.preferences
        SubscriptionFixtureProtocol.replies["/bad-http"] = .init(status: 403)
        SubscriptionFixtureProtocol.replies["/bad-body"] = .init(body: Data("not-a-subscription".utf8))
        for path in ["bad-http", "bad-body"] {
            do { try await f.manager.addProfileFromSubscription(name: "", subscriptionURL: f.url(path)); fatalError("Expected failed import") } catch {}
        }
        do { try await f.manager.addProfileFromSubscription(name: "bad\nname", subscriptionURL: f.url("unused")); fatalError("Expected invalid name") } catch {}
        expect(f.manager.profiles.isEmpty && f.preferences == before, "failed imports must not leave preferences or profiles")
        try expect(try FileManager.default.contentsOfDirectory(atPath: f.directory.path).isEmpty, "failed imports leave no files")
    }

    private static func newNamesAndURLsSurviveReload() async throws {
        let f = try Fixture()
        SubscriptionFixtureProtocol.replies["/change-me"] = .init(title: "Saved title")
        try await f.manager.addProfileFromSubscription(name: "", subscriptionURL: f.url("change-me"))
        let original = f.profile("Saved title")
        let reloaded = ProfileManager(profilesDirectory: f.directory, defaults: f.defaults,
                                      subscriptionSession: f.session, watchesChanges: false)
        expect(reloaded.profiles.first?.name == "Saved title" && reloaded.profiles.first?.path == original.path,
               "display name and identity survive restart")
        expect(reloaded.subscriptionURL(for: reloaded.profiles[0]) == f.url("change-me"), "subscription URL survives restart")
    }

    private static func deletedProfileStaysDeleted() async throws {
        let f = try Fixture()
        try await f.manager.addProfileFromSubscription(name: "Temporary", subscriptionURL: f.url("change-me"))
        let profile = f.profile("Temporary")
        SubscriptionFixtureProtocol.beforeReply = { try! FileManager.default.removeItem(at: profile.path) }
        do {
            try await f.manager.refreshProfile(profile)
            fatalError("Update recreated a deleted profile")
        } catch { }
        expect(!FileManager.default.fileExists(atPath: profile.path.path), "a late reply cannot resurrect a removed file")
    }

    private static func localEditWinsDuringRefresh() async throws {
        let f = try Fixture()
        try await f.manager.addProfileFromSubscription(name: "Edited", subscriptionURL: f.url("change-me"))
        let profile = f.profile("Edited")
        let local = Data(#"{"outbounds":[{"type":"direct","tag":"edited"}]}"#.utf8)
        SubscriptionFixtureProtocol.beforeReply = { try! local.write(to: profile.path, options: .atomic) }
        do {
            try await f.manager.refreshProfile(profile)
            fatalError("Update overwrote a local edit")
        } catch { }
        try expect(try Data(contentsOf: profile.path) == local, "preserve edits made during the request")
    }

    private static func invalidRefreshPreservesProfile() async throws {
        let f = try Fixture()
        try await f.manager.addProfileFromSubscription(name: "Original", subscriptionURL: f.url("change-me"))
        let profile = f.profile("Original")
        let before = try Data(contentsOf: profile.path)
        let preferences = f.preferences
        for response in [#"{"outbounds":null}"#, #"{"route":"error"}"#, "not a profile"] {
            SubscriptionFixtureProtocol.replies["/change-me"] = .init(body: Data(response.utf8))
            do {
                try await f.manager.refreshProfile(profile)
                fatalError("Invalid response replaced a working profile")
            } catch { }
        }
        try expect(try Data(contentsOf: profile.path) == before && f.preferences == preferences,
                   "a failed Update preserves both the file and its metadata")
    }

    private static func firstProfileBecomesActive() async throws {
        let f = try Fixture()
        try await f.manager.addProfileFromSubscription(name: "First", subscriptionURL: f.url("change-me"))
        let first = f.profile("First")
        expect(f.manager.activeProfile == first, "first import must be usable immediately")
        f.manager.loadProfiles()
        expect(f.manager.activeProfile == first, "reload must retain the selected ID")
        try f.manager.removeProfile(first)
        expect(f.manager.activeProfile == nil && f.manager.profiles.isEmpty, "remove must update selection immediately")
        try await f.manager.addProfileFromSubscription(name: "First", subscriptionURL: f.url("change-me"))
        expect(f.manager.activeProfile?.name == "First", "removing a subscription must allow reimport")
    }

    private static func queryValuesRemainDistinct() async throws {
        let f = try Fixture()
        for value in ["a", "A"] {
            try await f.manager.addProfileFromSubscription(name: "", subscriptionURL: f.url("change-me?id=\(value)"))
        }
        expect(f.manager.profiles.count == 2, "query values must stay case-sensitive")
    }

    private static func URLIsNotADisplayName() async throws {
        let f = try Fixture()
        let url = f.url("change-me")
        SubscriptionFixtureProtocol.replies["/change-me"] = .init(title: "base64:" + Data(url.absoluteString.utf8).base64EncodedString())
        try await f.manager.addProfileFromSubscription(name: "", subscriptionURL: url)
        expect(f.manager.profiles.first?.name == url.host, "never display a URL echoed by the server")
    }

    private static func expect(_ condition: @autoclosure () throws -> Bool, _ message: String) rethrows {
        guard try condition() else { fatalError(message) }
    }
}
