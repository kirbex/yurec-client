import Foundation
import Combine
import AppKit
import IOKit

struct Profile: Identifiable, Equatable {
    let id: UUID
    let name: String
    let path: URL

    init(path: URL, name: String? = nil, id: UUID = UUID()) {
        self.id = id
        let fallback = path.deletingPathExtension().lastPathComponent
        self.name = name.flatMap { $0.contains("://") ? nil : $0 } ?? fallback
        self.path = path
    }
}

class ProfileManager: ObservableObject {
    static let shared = ProfileManager()

    @Published var profiles: [Profile] = []
    @Published var activeProfile: Profile?

    private let profilesDir: URL
    private let defaults: UserDefaults
    private let subscriptionSession: URLSession
    private var fsEventStream: FSEventStreamRef?

    private convenience init() {
        self.init(profilesDirectory: FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".singbox/profiles", isDirectory: true))
    }

    /// Explicit dependencies allow tests without real profiles, preferences or network.
    init(profilesDirectory: URL, defaults: UserDefaults = .standard,
         subscriptionSession: URLSession = URLSession(configuration: .ephemeral), watchesChanges: Bool = true) {
        profilesDir = profilesDirectory
        self.defaults = defaults
        self.subscriptionSession = subscriptionSession
        createProfilesDirIfNeeded()
        loadProfiles()
        restoreActiveProfile()
        if watchesChanges { startWatching() }
    }

    // MARK: - Directory Setup

    private func createProfilesDirIfNeeded() {
        try? FileManager.default.createDirectory(at: profilesDir, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
    }

    // MARK: - Profile Loading

    func loadProfiles() {
        guard let contents = try? FileManager.default.contentsOfDirectory(
            at: profilesDir,
            includingPropertiesForKeys: nil
        ) else { return }

        let jsonFiles = contents
            .filter { $0.pathExtension.lowercased() == "json" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }

        let previousIDs = Dictionary(uniqueKeysWithValues: profiles.map { ($0.path, $0.id) })
        let newProfiles = jsonFiles.map { url in
            Profile(path: url, name: defaults.string(forKey: displayNameKey(for: url)),
                    id: previousIDs[url] ?? UUID())
        }

        // Всегда вызывается из main queue (init + FSEvents через DispatchQueue.main)
        // Обновляем синхронно, чтобы restoreActiveProfile() видел актуальный список
        profiles = newProfiles
        if let active = activeProfile {
            activeProfile = newProfiles.first(where: { $0.path == active.path }) ?? newProfiles.first
            if activeProfile?.path != active.path { persistActiveProfile() }
        } else if let first = newProfiles.first {
            // Do not overwrite a saved selection before restoreActiveProfile runs.
            activeProfile = first
        }
    }

    private func restoreActiveProfile() {
        let stored = defaults.string(forKey: "activeProfilePath")
        if let stored = stored, let url = URL(string: stored) {
            activeProfile = profiles.first(where: { $0.path == url }) ?? profiles.first
        } else {
            activeProfile = profiles.first
        }
        persistActiveProfile()
    }

    func setActiveProfile(_ profile: Profile) {
        activeProfile = profile
        persistActiveProfile()
    }

    /// Ищет профиль по пути к файлу и делает его активным.
    func activateProfileByPath(_ path: String) {
        guard let match = profiles.first(where: { $0.path.path == path }) else { return }
        setActiveProfile(match)
    }

    private func persistActiveProfile() {
        defaults.set(activeProfile?.path.absoluteString, forKey: "activeProfilePath")
    }

    // MARK: - Profile CRUD

    private func displayNameKey(for url: URL) -> String {
        "profileDisplayName.v1.\(url.standardizedFileURL.absoluteString)"
    }

    /// Change only the local display label. The path is the identity used by
    /// subscription, routing, port settings and the active connection.
    func renameProfile(_ profile: Profile, to proposedName: String) throws {
        let name = proposedName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.isValidSubscriptionName(name) else {
            throw ProfileError.invalidDisplayName
        }
        guard let index = profiles.firstIndex(where: { $0.path == profile.path }),
              FileManager.default.fileExists(atPath: profiles[index].path.path) else {
            throw ProfileError.profileNotFound
        }
        guard !profiles.contains(where: {
            $0.path != profile.path && $0.name.compare(name, options: .caseInsensitive) == .orderedSame
        }) else { throw ProfileError.duplicateDisplayName }

        let previous = profiles[index]
        defaults.set(name, forKey: displayNameKey(for: previous.path))
        let renamed = Profile(path: previous.path, name: name, id: previous.id)
        profiles[index] = renamed
        if activeProfile?.path == previous.path { activeProfile = renamed }
    }

    private func profileData(_ source: URL) throws -> Data {
        guard source.pathExtension.lowercased() == "json",
              let kind = try? source.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
              kind.isRegularFile == true, kind.isSymbolicLink == false,
              let data = try? Data(contentsOf: source),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              root["outbounds"] != nil || root["route"] != nil else { throw ProfileError.invalidProfile }
        return data
    }

    func addProfile(from sourceURL: URL) throws {
        let data = try profileData(sourceURL)
        let destination = profilesDir.appendingPathComponent(sourceURL.lastPathComponent)
        guard !FileManager.default.fileExists(atPath: destination.path) else { throw ProfileError.alreadyExists }
        try writeProfile(data, to: destination, replacing: false)
        loadProfiles()
    }

    /// Copy snapshots only. No overwrite and no links to the source directory.
    func importProfiles(from directory: URL) throws -> (imported: Int, skipped: Int) {
        let fm = FileManager.default
        let paths = try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil,
                                                options: [.skipsHiddenFiles])
            .filter { $0.pathExtension.lowercased() == "json" }
        guard !paths.isEmpty else { throw ProfileError.noProfiles }
        var pending: [(URL, Data)] = []
        for source in paths {
            let destination = profilesDir.appendingPathComponent(source.lastPathComponent)
            guard !fm.fileExists(atPath: destination.path) else { continue }
            pending.append((destination, try profileData(source)))
        }
        defer { loadProfiles() }
        for (destination, data) in pending { try writeProfile(data, to: destination, replacing: false) }
        return (pending.count, paths.count - pending.count)
    }

    func removeProfile(_ profile: Profile) throws {
        // Resolve metadata identity while the file still exists. Foundation's
        // standardized file URL may differ after removal of the final component.
        let nameKey = displayNameKey(for: profile.path)
        try FileManager.default.removeItem(at: profile.path)
        RouteSelectorStore(defaults: defaults).clear(for: profile.path)
        RoutePreferences().save(profile.path, defaults: defaults)
        defaults.removeObject(forKey: "socks5Port_\(profile.path.absoluteString)")
        setSubscriptionURL(nil, for: profile)
        defaults.removeObject(forKey: nameKey)
        loadProfiles()
    }

    func createNewProfile(name: String) throws {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.isValidSubscriptionName(name), !name.contains("/"), !name.hasPrefix(".") else {
            throw ProfileError.invalidFileName
        }
        let fileName = name.hasSuffix(".json") ? name : "\(name).json"
        let destination = profilesDir.appendingPathComponent(fileName)
        if FileManager.default.fileExists(atPath: destination.path) {
            throw ProfileError.alreadyExists
        }
        let template = emptyProfileTemplate()
        try writeProfile(Data(template.utf8), to: destination, replacing: false)
        loadProfiles()
    }

    func openInEditor(_ profile: Profile) {
        NSWorkspace.shared.open(profile.path)
    }

    // MARK: - Subscription Support

    func subscriptionURL(for profile: Profile) -> URL? {
        guard let stored = defaults.string(forKey: subscriptionKey(for: profile)) else { return nil }
        return URL(string: stored)
    }

    private func setSubscriptionURL(_ url: URL?, for profile: Profile) {
        if let url = url {
            defaults.set(url.absoluteString, forKey: subscriptionKey(for: profile))
        } else {
            defaults.removeObject(forKey: subscriptionKey(for: profile))
        }
    }

    private func subscriptionKey(for profile: Profile) -> String {
        "subscriptionURL_\(profile.path.absoluteString)"
    }

    @MainActor @discardableResult
    func addProfileFromSubscription(name: String, subscriptionURL: URL) async throws -> Profile {
        let manualName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !manualName.isEmpty && !Self.isValidSubscriptionName(manualName) {
            throw ProfileError.invalidDisplayName
        }
        try requireNewSubscription(subscriptionURL)
        let downloaded = try await fetchSubscription(from: subscriptionURL)
        try Task.checkCancellation()
        // Another import can complete while the request is suspended.
        try requireNewSubscription(subscriptionURL)
        loadProfiles()
        let preferredName = manualName.isEmpty
            ? (downloaded.title ?? subscriptionURL.host ?? String(localized: "Subscription")) : manualName
        let displayName = availableSubscriptionName(preferredName)
        // Credentials and display labels never become filenames. Existing paths
        // remain the identity of all previously imported profiles and settings.
        let destination = profilesDir.resolvingSymlinksInPath().standardizedFileURL
            .appendingPathComponent("subscription-\(UUID().uuidString).json")
        try writeProfile(downloaded.data, to: destination, replacing: false)
        let profile: Profile
        do {
            // Match the URL spelling returned by loadProfiles for path-keyed metadata.
            guard let storedPath = try FileManager.default.contentsOfDirectory(
                at: profilesDir, includingPropertiesForKeys: nil
            ).first(where: { $0.lastPathComponent == destination.lastPathComponent }) else {
                throw ProfileError.profileNotFound
            }
            profile = Profile(path: storedPath)
        } catch {
            try? FileManager.default.removeItem(at: destination)
            throw error
        }
        defaults.set(displayName, forKey: displayNameKey(for: profile.path))
        setSubscriptionURL(subscriptionURL, for: profile)
        loadProfiles()
        guard let imported = profiles.first(where: { $0.path == profile.path }) else {
            throw ProfileError.profileNotFound
        }
        persistActiveProfile()
        return imported
    }

    /// Keep path and query bytes significant. Fragments never reach the server.
    static func subscriptionIdentity(_ url: URL) -> String? {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = parts.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = parts.host, !host.isEmpty else { return nil }
        parts.fragment = nil
        parts.scheme = scheme
        parts.host = host.lowercased()
        if parts.port == (scheme == "https" ? 443 : 80) { parts.port = nil }
        if parts.percentEncodedPath.isEmpty { parts.percentEncodedPath = "/" }
        return parts.string
    }

    private func requireNewSubscription(_ url: URL) throws {
        guard let identity = Self.subscriptionIdentity(url) else { throw ProfileError.invalidSubscriptionURL }
        let files = try FileManager.default.contentsOfDirectory(at: profilesDir, includingPropertiesForKeys: nil)
        for file in files where file.pathExtension == "json" {
            if let stored = subscriptionURL(for: Profile(path: file)), Self.subscriptionIdentity(stored) == identity {
                throw ProfileError.duplicateSubscription
            }
        }
    }

    private static func isValidSubscriptionName(_ name: String) -> Bool {
        !name.isEmpty && name.count <= 80 && !name.contains("://") && !name.unicodeScalars.contains {
            CharacterSet.controlCharacters.union(.newlines).contains($0)
        }
    }

    private func availableSubscriptionName(_ proposedName: String) -> String {
        let base = String(proposedName.prefix(80))
        var candidate = base
        var number = 2
        while profiles.contains(where: { $0.name.compare(candidate, options: .caseInsensitive) == .orderedSame }) {
            let suffix = " (\(number))"
            candidate = String(base.prefix(80 - suffix.count)) + suffix
            number += 1
        }
        return candidate
    }

    @MainActor
    func refreshProfile(_ profile: Profile) async throws {
        guard let url = subscriptionURL(for: profile) else { throw ProfileError.noSubscriptionURL }
        guard Self.subscriptionIdentity(url) != nil else { throw ProfileError.invalidSubscriptionURL }
        let original = try Data(contentsOf: profile.path)
        let downloaded = try await fetchSubscription(from: url)
        try Task.checkCancellation()
        // The editor, Remove and another Update can all run during the download.
        guard profiles.contains(where: { $0.id == profile.id && $0.path == profile.path }),
              subscriptionURL(for: profile) == url,
              (try? Data(contentsOf: profile.path)) == original else {
            throw ProfileError.profileChanged
        }
        try writeProfile(downloaded.data, to: profile.path, replacing: true)
    }

    /// Publish complete files with private permissions even in a legacy directory.
    private func writeProfile(_ data: Data, to destination: URL, replacing: Bool) throws {
        let fm = FileManager.default
        let staging = profilesDir.appendingPathComponent(".import-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: false,
                               attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: staging) }
        let file = staging.appendingPathComponent("profile")
        try data.write(to: file, options: .withoutOverwriting)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        if replacing {
            guard rename(file.path, destination.path) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        } else {
            try fm.moveItem(at: file, to: destination)
        }
    }

    private func fetchSubscription(from url: URL) async throws -> (data: Data, title: String?) {
        var request = URLRequest(url: url)
        if let hwid = Self.hardwareUUID() {
            request.setValue(hwid, forHTTPHeaderField: "x-hwid")
        }
        request.setValue("macOS",                                            forHTTPHeaderField: "x-device-os")
        request.setValue(Self.osVersion(),                                   forHTTPHeaderField: "x-ver-os")
        request.setValue(Self.deviceModel(),                                 forHTTPHeaderField: "x-device-model")
        request.setValue("YurecClient/1.0 (macOS; \(Self.osVersion()))",     forHTTPHeaderField: "User-Agent")

        request.cachePolicy = .reloadIgnoringLocalCacheData
        let data: Data, response: URLResponse
        do {
            (data, response) = try await subscriptionSession.data(for: request)
        } catch {
            // URLSession errors can contain the complete subscription URL.
            throw ProfileError.downloadFailed
        }
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw ProfileError.downloadFailed
        }
        var title = http.value(forHTTPHeaderField: "profile-title")?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let encoded = title, encoded.lowercased().hasPrefix("base64:") {
            title = Data(base64Encoded: String(encoded.dropFirst(7))).flatMap { String(data: $0, encoding: .utf8) }
        }
        title = title?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let decoded = title, !Self.isValidSubscriptionName(decoded) || decoded.contains("://") {
            title = nil
        }
        let config = try SubscriptionParser.buildSingboxConfig(from: data)
        // The parser also accepts arbitrary JSON with a route or outbounds key.
        guard let object = try JSONSerialization.jsonObject(with: config) as? [String: Any],
              let outbounds = object["outbounds"] as? [[String: Any]], !outbounds.isEmpty,
              outbounds.allSatisfy({ ($0["type"] as? String)?.isEmpty == false }),
              object["route"] == nil || object["route"] is [String: Any] else {
            throw ProfileError.invalidSubscription
        }
        return (config, title)
    }

    static func hardwareUUID() -> String? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPlatformExpertDevice"))
        defer { IOObjectRelease(service) }
        guard service != 0 else { return nil }
        let ref = IORegistryEntryCreateCFProperty(service, "IOPlatformUUID" as CFString, kCFAllocatorDefault, 0)
        return ref?.takeRetainedValue() as? String
    }

    private static func osVersion() -> String {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
    }

    private static func deviceModel() -> String {
        var size = 0
        sysctlbyname("hw.model", nil, &size, nil, 0)
        guard size > 0 else { return "Mac" }
        var buf = [CChar](repeating: 0, count: size)
        sysctlbyname("hw.model", &buf, &size, nil, 0)
        return String(cString: buf)
    }

    // MARK: - Per-Profile Settings

    static let defaultSocks5Port = 2080

    func socks5Port(for profile: Profile) -> Int {
        let key = "socks5Port_\(profile.path.absoluteString)"
        let stored = defaults.integer(forKey: key)
        return (1024...65_535).contains(stored) ? stored : ProfileManager.defaultSocks5Port
    }

    func setSocks5Port(_ port: Int, for profile: Profile) {
        defaults.set(port, forKey: "socks5Port_\(profile.path.absoluteString)")
    }

    private func emptyProfileTemplate() -> String {
        """
        {
          "log": {
            "level": "info",
            "timestamp": true
          },
          "dns": {
            "servers": [
              {
                "tag": "remote",
                "address": "tls://1.1.1.1"
              }
            ]
          },
          "inbounds": [],
          "outbounds": [
            {
              "type": "direct",
              "tag": "direct"
            },
            {
              "type": "block",
              "tag": "block"
            }
          ],
          "route": {
            "final": "direct"
          }
        }
        """
    }

    // MARK: - FSEvents

    private func startWatching() {
        let paths = [profilesDir.path] as CFArray
        var ctx = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil,
            release: nil,
            copyDescription: nil
        )

        let callback: FSEventStreamCallback = { _, info, _, _, _, _ in
            guard let info = info else { return }
            let manager = Unmanaged<ProfileManager>.fromOpaque(info).takeUnretainedValue()
            manager.loadProfiles()
        }

        fsEventStream = FSEventStreamCreate(
            nil,
            callback,
            &ctx,
            paths,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            1.0,
            FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagUseCFTypes)
        )

        if let stream = fsEventStream {
            FSEventStreamSetDispatchQueue(stream, DispatchQueue.main)
            FSEventStreamStart(stream)
        }
    }

    deinit {
        if let stream = fsEventStream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
    }
}

enum ProfileError: LocalizedError {
    case duplicateSubscription
    case invalidSubscriptionURL
    case invalidDisplayName
    case duplicateDisplayName
    case profileChanged
    case invalidSubscription
    case profileNotFound
    case alreadyExists
    case downloadFailed
    case noSubscriptionURL
    case invalidFileName
    case invalidProfile
    case noProfiles

    var errorDescription: String? {
        switch self {
        case .duplicateSubscription: return String(localized: "This subscription is already imported. Select its profile and use Update.")
        case .invalidSubscriptionURL: return String(localized: "Enter an HTTP or HTTPS subscription URL.")
        case .invalidDisplayName: return String(localized: "Use a name of 1–80 characters without URLs, line breaks or control characters.")
        case .duplicateDisplayName: return String(localized: "Another profile already uses this display name.")
        case .profileChanged: return String(localized: "The profile changed during download. Review it before updating again.")
        case .invalidSubscription: return String(localized: "The subscription has no usable outbound configuration.")
        case .profileNotFound: return String(localized: "This profile is no longer available. Reload the profile list.")
        case .alreadyExists: return String(localized: "A profile with that name already exists.")
        case .downloadFailed: return String(localized: "Failed to download profile from the subscription URL.")
        case .noSubscriptionURL: return String(localized: "This profile has no subscription URL.")
        case .invalidFileName: return String(localized: "Use 1–80 characters without slashes, leading dots or line breaks.")
        case .noProfiles: return String(localized: "No JSON profiles found in this folder.")
        case .invalidProfile: return String(localized: "The selected profile is not a valid sing-box JSON object.")
        }
    }
}
