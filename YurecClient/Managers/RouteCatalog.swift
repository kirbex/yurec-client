import Foundation
import CryptoKit
import Darwin

/// Hints for building the menu offline. A hint is never evidence of the exit country.
enum RouteCountry {
    static let regions = Set(Locale.Region.isoRegions.map(\.identifier).filter { $0.count == 2 })
    static func name(_ code: String) -> String {
        let locale = Locale(identifier: Bundle.main.preferredLocalizations.first ?? "en")
        if code == "US", locale.language.languageCode?.identifier == "ru" { return "США" }
        return locale.localizedString(forRegionCode: code) ?? code
    }

    private static let names: [String: String] = {
        var index: [String: String] = [:]
        for locale in [Locale(identifier: "en_US"), Locale(identifier: "ru_RU"), .current] {
            for code in regions {
                if let title = locale.localizedString(forRegionCode: code) {
                    index[title.lowercased()] = code
                }
            }
        }
        // Common short names, independent of the current locale's choice of long form.
        index["сша"] = "US"
        index["usa"] = "US"
        index["uk"] = "GB"
        return index
    }()

    static func hint(_ tag: String) -> String? {
        // For a labelled chain use its destination, never the entry location.
        let text = tag.components(separatedBy: "→").last ?? tag
        var flags = Set<String>()
        for ch in text {
            let scalars = ch.unicodeScalars
            guard scalars.count == 2, scalars.allSatisfy({ (0x1F1E6...0x1F1FF).contains($0.value) }) else { continue }
            let code = String(decoding: scalars.map { UInt8($0.value - 0x1F1E6 + 65) }, as: UTF8.self)
            if regions.contains(code) { flags.insert(code) }
        }
        if !flags.isEmpty { return flags.count == 1 ? flags.first : nil }
        let words = text.split(whereSeparator: { !$0.isLetter }).map(String.init)
        var found = Set<String>()
        var i = 0
        while i < words.count {
            var length = min(words.count - i, 8)
            while length > 0 {
                let phrase = words[i..<(i + length)].joined(separator: " ").lowercased()
                if let code = names[phrase] { found.insert(code); break }
                length -= 1
            }
            if length == 0, regions.contains(words[i]) { found.insert(words[i]) }
            i += max(1, length)
        }
        return found.count == 1 ? found.first : nil
    }
}

enum RoutePolicy: Codable, Equatable {
    case failover, fastest, only(String), prefer(String), group(String)

    var title: String {
        switch self {
        case .failover: return String(localized: "Switch on failure")
        case .fastest: return String(localized: "Lowest latency")
        case .only(let code): return String(format: String(localized: "Only %@"), RouteCountry.name(code))
        case .prefer(let code): return String(format: String(localized: "Prefer %@"), RouteCountry.name(code))
        case .group(let name): return String(format: String(localized: "Group · %@"), name)
        }
    }
}

struct RoutePreferences: Codable {
    static let labelsChanged = Notification.Name("YurecClient.routeLabelsChanged")

    struct Label: Codable, Equatable {
        var country: String?
        var group: String?
    }
    var policy: RoutePolicy?
    var labels: [String: Label] = [:]

    private static func key(_ profile: URL) -> String {
        "automaticRoutes.v1." + profile.standardizedFileURL.path
    }

    static func read(_ profile: URL, defaults: UserDefaults = .standard) -> Self {
        guard let data = defaults.data(forKey: key(profile)),
              let value = try? JSONDecoder().decode(Self.self, from: data) else { return Self() }
        return value
    }

    func save(_ profile: URL, defaults: UserDefaults = .standard) {
        let key = Self.key(profile)
        if policy == nil && labels.isEmpty { defaults.removeObject(forKey: key) }
        else { defaults.set(try? JSONEncoder().encode(self), forKey: key) }
    }
}

struct AutoRoute {
    typealias Object = [String: Any]
    let tag: String
    let outbound: Object
    let resolver: Object?
    let id: String
    var country: String?
    var group: String?
    var observedCountry: String?
}

/// Select only leaf proxies explicitly listed in the profile's final selector.
/// Workers receive no user-provided listeners, rules, files, plugins or API settings.
struct RouteCatalog {
    typealias Object = AutoRoute.Object
    let selector: String
    let routes: [AutoRoute]

    func policies(observed: Set<String> = []) -> [RoutePolicy] {
        let countries = Set(routes.compactMap(\.country)).union(observed)
        let codes = countries.sorted { RouteCountry.name($0) < RouteCountry.name($1) }
        var result: [RoutePolicy] = [.failover, .fastest]
        result += codes.map(RoutePolicy.only)
        if codes.count > 1 { result += codes.map(RoutePolicy.prefer) }
        result += Set(routes.compactMap(\.group)).sorted().map(RoutePolicy.group)
        return result
    }

    init?(_ data: Data, preferences: RoutePreferences = .init()) {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? Object,
              let routing = root["route"] as? Object,
              let final = routing["final"] as? String, !final.isEmpty,
              let nodes = root["outbounds"] as? [Object],
              let selector = nodes.first(where: { $0["tag"] as? String == final }),
              selector["type"] as? String == "selector",
              let options = selector["outbounds"] as? [String],
              options.count <= 256, Set(options).count == options.count else { return nil }
        var byTag: [String: Object] = [:]
        for node in nodes {
            guard let tag = node["tag"] as? String, byTag[tag] == nil else { return nil }
            byTag[tag] = node
        }
        let dns = root["dns"] as? Object
        let servers = dns?["servers"] as? [Object] ?? []
        self.selector = final
        self.routes = options.compactMap { tag in
            guard let node = byTag[tag], !tag.isEmpty, tag.count <= 160,
                  tag.rangeOfCharacter(from: .controlCharacters) == nil,
                  let type = node["type"] as? String,
                  let server = node["server"] as? String,
                  let port = node["server_port"] as? Int, (1...65535).contains(port),
                  Self.supported(node, type: type) else { return nil }
            var proxy = node
            let resolver: Object?
            if Self.isPublicAddress(server) {
                resolver = nil
                proxy.removeValue(forKey: "domain_resolver")
            } else {
                // Use only the bootstrap resolver chosen by the profile for this
                // server, never the system resolver inside our own TUN.
                guard Self.isHostname(server), let name = node["domain_resolver"] as? String,
                      let dns = servers.first(where: { $0["tag"] as? String == name }),
                      let address = dns["server"] as? String, Self.isPublicAddress(address),
                      ["udp", "tcp"].contains(dns["type"] as? String ?? ""),
                      Set(dns.keys).isSubset(of: ["tag", "type", "server", "server_port", "detour"]),
                      dns["detour"] == nil || byTag[dns["detour"] as? String ?? ""]?["type"] as? String == "direct"
                else { return nil }
                resolver = dns.filter { $0.key != "detour" }
            }
            let identity = [final, tag, type, server, String(port)].joined(separator: "\u{0}")
            let id = Data(SHA256.hash(data: Data(identity.utf8))).base64EncodedString()
            let label = preferences.labels[id]
            return AutoRoute(tag: tag, outbound: proxy, resolver: resolver, id: id,
                             country: label?.country ?? RouteCountry.hint(tag), group: label?.group)
        }
        if routes.isEmpty { return nil }
    }

    private static func supported(_ node: Object, type: String) -> Bool {
        var keys: Set<String> = ["tag", "type", "server", "server_port", "domain_resolver", "network"]
        switch type {
        case "vless", "vmess":
            guard let id = node["uuid"] as? String, UUID(uuidString: id) != nil else { return false }
            keys.formUnion(["uuid", "flow", "security", "alter_id", "packet_encoding", "tls", "transport"])
        case "shadowsocks", "trojan", "hysteria2":
            guard let password = node["password"] as? String, !password.isEmpty else { return false }
            if type == "shadowsocks" {
                guard let method = node["method"] as? String, !["", "none", "plain"].contains(method) else { return false }
                keys.formUnion(["method", "password"])
            } else {
                keys.formUnion(["password", "tls", "transport", "obfs", "up_mbps", "down_mbps"])
            }
        default: return false
        }
        guard Set(node.keys).isSubset(of: keys) else { return false }
        if let raw = node["tls"] {
            guard let tls = raw as? Object, Set(tls.keys).isSubset(of: ["enabled", "server_name", "alpn", "utls", "reality", "insecure",
                                             "min_version", "max_version", "disable_sni"]),
                  tls["insecure"] as? Bool != true else { return false }
        }
        if let raw = node["transport"] {
            guard let transport = raw as? Object, ["ws", "http", "httpupgrade", "grpc"].contains(transport["type"] as? String ?? "") else { return false }
        }
        return true
    }

    private static func isHostname(_ name: String) -> Bool {
        guard name.count <= 253, name.contains("."), name.last?.isLetter == true,
              !name.lowercased().hasSuffix(".local"), !name.lowercased().hasSuffix(".localhost") else { return false }
        return name.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { label in
            (1...63).contains(label.count) && label.first != "-" && label.last != "-"
                && label.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
        }
    }

    private static func isPublicAddress(_ server: String) -> Bool {
        guard !server.utf8.contains(0) else { return false }
        var v4 = in_addr(), v6 = in6_addr()
        if inet_pton(AF_INET6, server, &v6) == 1 {
            return withUnsafeBytes(of: v6) { $0[0] & 0xe0 == 0x20 }
        }
        guard inet_pton(AF_INET, server, &v4) == 1 else { return false }
        let ip = UInt32(bigEndian: v4.s_addr)
        return ![0, 10, 127].contains(ip >> 24) && ip >> 24 < 224
            && ip >> 16 != 0xa9fe && ip >> 16 != 0xc0a8 && ip >> 20 != 0xac1 && ip >> 22 != 0x191
    }
}
