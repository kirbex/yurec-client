import Foundation

@main
private enum RouteSelectorStoreTests {
    static func main() throws {
        try testSelectorDiscovery()
        try testRuntime()
        try testApplyingSelections()
        testPerProfilePersistenceAndFallback()
        testRefreshFallbackReporting()
        testSelectionDuringRefresh()
        print("RouteSelectorStore tests passed")
    }

    private static func testRuntime() throws {
        let suite = "SelectorTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = RouteSelectorStore(defaults: defaults)
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
        let data = Data("""
        {"outbounds":[{"type":"selector","tag":"choose","outbounds":["A","B"],"default":"A"},
                      {"type":"direct","tag":"A"},{"type":"direct","tag":"B"}],"route":{"final":"choose"}}
        """.utf8)
        try data.write(to: path)
        defer { try? FileManager.default.removeItem(at: path) }
        let original = try store.runtime(for: path)
        expect(original == nil, "leave unmodified profiles intact")
        store.setSelectedOption("B", selectorTag: "choose", profileURL: path)
        let runtime = try store.runtime(for: path)
        let tun = try ConfigTransformer.makeTunConfig(from: path.path, runtime: runtime)!
        defer { try? FileManager.default.removeItem(at: tun) }
        let socks = try ConfigTransformer.makeSocks5Config(from: path.path, port: 2080, runtime: runtime)
        defer { try? FileManager.default.removeItem(at: socks) }
        for file in [tun, socks] {
            expect(store.selectors(for: file).first?.configDefault == "B", "manual selection lost")
        }
        let after = try Data(contentsOf: path)
        expect(after == data, "source changed")
        store.clear(for: path)
        let cleared = try store.runtime(for: path)
        expect(cleared == nil, "stale override survived removal")
    }

    private static func testSelectionDuringRefresh() {
        let suite = "RefreshTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = RouteSelectorStore(defaults: defaults)
        let profile = URL(fileURLWithPath: "/tmp/example.json")
        let old = PersistedRouteSelection(selectorTag: "choice", option: "removed")
        store.setSelectedOption("selected", selectorTag: "choice", profileURL: profile)
        let selector = RouteSelectorDescriptor(tag: "choice", options: ["default", "selected"], configDefault: nil)
        let fallbacks = store.reconcileSelectionsAfterRefresh(
            previousSelections: [old], refreshedSelectors: [selector], profileURL: profile
        )
        expect(fallbacks.isEmpty, "a valid new choice must supersede the stale snapshot")
        expect(store.selectedOption(for: selector, profileURL: profile) == "selected", "new choice must survive")
    }

    private static func testSelectorDiscovery() throws {
        let data = Data(
            """
            {
              "outbounds": [
                {"type":"direct","tag":"direct"},
                {
                  "type":"selector",
                  "tag":"proxy",
                  "outbounds":["Finland","USA","Finland","direct"],
                  "default":"Finland"
                },
                {
                  "type":"selector",
                  "tag":"media",
                  "outbounds":["one","two"],
                  "default":"missing"
                },
                {
                  "type":"selector",
                  "tag":"proxy",
                  "outbounds":["duplicate"]
                }
              ]
            }
            """.utf8
        )

        let selectors = try RouteSelectorConfig.selectors(in: data)
        expect(
            selectors == [
                RouteSelectorDescriptor(
                    tag: "proxy",
                    options: ["Finland", "USA", "direct"],
                    configDefault: "Finland",
                    directOptions: ["direct"]
                ),
                RouteSelectorDescriptor(
                    tag: "media",
                    options: ["one", "two"],
                    configDefault: nil
                )
            ],
            "selector discovery must preserve order, remove duplicate options/tags, and validate defaults"
        )
    }

    private static func testApplyingSelections() throws {
        let data = Data(
            """
            {
              "outbounds": [
                {
                  "type":"selector",
                  "tag":"proxy",
                  "outbounds":["Finland","USA"],
                  "default":"Finland"
                }
              ]
            }
            """.utf8
        )
        guard var config = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            fatalError("test fixture is invalid")
        }

        expect(
            RouteSelectorConfig.apply(defaults: ["proxy": "USA"], to: &config),
            "a valid different route must update the runtime config"
        )
        let outbounds = config["outbounds"] as? [[String: Any]]
        expect(outbounds?.first?["default"] as? String == "USA", "selected route must become default")

        expect(
            !RouteSelectorConfig.apply(defaults: ["proxy": "missing"], to: &config),
            "a stale route must be ignored"
        )
        let unchangedOutbounds = config["outbounds"] as? [[String: Any]]
        expect(
            unchangedOutbounds?.first?["default"] as? String == "USA",
            "invalid selection must not alter config"
        )
    }

    private static func testPerProfilePersistenceAndFallback() {
        let suiteName = "RouteSelectorStoreTests.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            fatalError("cannot create isolated defaults suite")
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = RouteSelectorStore(defaults: defaults)
        let profileURL = URL(fileURLWithPath: "/tmp/test-profile.json")
        let original = RouteSelectorDescriptor(
            tag: "proxy",
            options: ["Finland", "USA"],
            configDefault: "Finland"
        )

        expect(
            store.selectedOption(for: original, profileURL: profileURL) == "Finland",
            "config default must be used before the user chooses a route"
        )
        store.setSelectedOption("USA", selectorTag: "proxy", profileURL: profileURL)
        expect(
            store.resolvedDefaults(for: profileURL, selectors: [original]) == ["proxy": "USA"],
            "user choice must persist per profile"
        )

        let refreshed = RouteSelectorDescriptor(
            tag: "proxy",
            options: ["Finland"],
            configDefault: "Finland"
        )
        expect(
            store.selectedOption(for: refreshed, profileURL: profileURL) == "Finland",
            "a removed route must fall back safely after subscription refresh"
        )
    }

    private static func testRefreshFallbackReporting() {
        let suiteName = "RouteSelectorStoreRefreshTests.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            fatalError("cannot create isolated defaults suite")
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = RouteSelectorStore(defaults: defaults)
        let profileURL = URL(fileURLWithPath: "/tmp/refresh-profile.json")
        let original = RouteSelectorDescriptor(
            tag: "proxy",
            options: ["Finland", "USA", "Kazakhstan"],
            configDefault: "Finland"
        )

        store.setSelectedOption("USA", selectorTag: "proxy", profileURL: profileURL)
        let snapshot = store.persistedSelectionSnapshot(
            for: [original],
            profileURL: profileURL
        )
        expect(
            snapshot == [PersistedRouteSelection(selectorTag: "proxy", option: "USA")],
            "refresh must capture an explicit selection before replacing the profile"
        )
        let stillAvailable = RouteSelectorDescriptor(
            tag: "proxy",
            options: ["Finland", "USA"],
            configDefault: "Finland"
        )
        expect(
            store.reconcileSelectionsAfterRefresh(
                previousSelections: snapshot,
                refreshedSelectors: [stillAvailable],
                profileURL: profileURL
            ).isEmpty,
            "a route that remains available must not produce a fallback"
        )
        expect(
            store.selectedOption(for: stillAvailable, profileURL: profileURL) == "USA",
            "a route that remains available must stay selected"
        )

        let removedOption = RouteSelectorDescriptor(
            tag: "proxy",
            options: ["Finland", "Kazakhstan"],
            configDefault: "Finland"
        )
        expect(
            store.reconcileSelectionsAfterRefresh(
                previousSelections: snapshot,
                refreshedSelectors: [removedOption],
                profileURL: profileURL
            ) == [
                RouteSelectionFallback(
                    selectorTag: "proxy",
                    unavailableOption: "USA",
                    fallbackOption: "Finland"
                )
            ],
            "a removed saved route must report its effective fallback"
        )
        expect(
            store.selectedOption(for: removedOption, profileURL: profileURL) == "Finland",
            "a removed saved route must be cleared from persistence"
        )

        store.setSelectedOption("Kazakhstan", selectorTag: "proxy", profileURL: profileURL)
        let selectorRemovalSnapshot = store.persistedSelectionSnapshot(
            for: [removedOption],
            profileURL: profileURL
        )
        expect(
            store.reconcileSelectionsAfterRefresh(
                previousSelections: selectorRemovalSnapshot,
                refreshedSelectors: [],
                profileURL: profileURL
            ) == [
                RouteSelectionFallback(
                    selectorTag: "proxy",
                    unavailableOption: "Kazakhstan",
                    fallbackOption: nil
                )
            ],
            "removing an entire selector must report that no selector fallback exists"
        )

        defaults.removePersistentDomain(forName: suiteName)
        let serverDefaultOnly = RouteSelectorDescriptor(
            tag: "proxy",
            options: ["Finland", "USA"],
            configDefault: "Finland"
        )
        expect(
            store.persistedSelectionSnapshot(
                for: [serverDefaultOnly],
                profileURL: profileURL
            ).isEmpty,
            "an implicit server default must not become a sticky client choice"
        )
    }

    private static func expect(
        _ condition: @autoclosure () -> Bool,
        _ message: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        guard condition() else {
            fatalError("\(message) (\(file):\(line))")
        }
    }
}
