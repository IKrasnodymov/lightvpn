import Foundation

// The user's settings: ~/Library/Application Support/LightVPN/settings.json (0600, holds the subscription URLs).
// Everything else (config.yaml for mihomo) is generated from it by `lightvpn gen`.

struct Provider: Codable {
    var name: String
    var url: String
    /// "direct": fetch the subscription without the VPN (the server is reachable from Russia);
    /// "vpn": fetch it through the tunnel (falls back to the cached copy when that is down).
    var fetch: String? = nil
    var enabled: Bool? = nil
    var isEnabled: Bool { enabled ?? true }
    var fetchVia: String { fetch ?? "vpn" }
}

/// Split routing: the home country's sites, addresses and chosen apps go out directly (from your real address),
/// everything else through the VPN. Off by default.
struct Split: Codable {
    var enabled: Bool? = nil
    /// More domain suffixes that go direct, e.g. "example.com" (the home country's list is built in).
    var domains: [String]? = nil
    /// Mac apps whose traffic goes direct, by bundle name: "Yandex" matches /Yandex.app/ and its helper processes.
    var apps: [String]? = nil
    /// The same for the Android export, by package name: "com.vkontakte.android".
    var androidApps: [String]? = nil
    /// Domain suffixes that always go through the VPN, even when they match the direct lists.
    var vpn: [String]? = nil
}

/// A rung of the country ladder: inside each provider the nodes are tried rung by rung, the fastest node of a rung wins.
struct Tier: Codable {
    var name: String
    var countries: [String]
}

struct Settings: Codable {
    var providers: [Provider]
    var tiers: [Tier]
    /// Never used: exit countries many services (OpenAI, Anthropic...) refuse, and special-purpose nodes.
    var exclude: [String]
    var checkURL: String
    /// Seconds between health checks of every node.
    var checkInterval: Int
    var controllerPort: Int
    var mixedPort: Int
    /// The kill switch (pf): without a working tunnel nothing but the core and Tailscale leaves the Mac. Default on.
    var killSwitch: Bool? = nil
    /// Offer the post-quantum X25519MLKEM768 key share on REALITY (as Chrome does; newer Xray servers expect it). Default on.
    var pqKeyShare: Bool? = nil
    /// The country you are in (ISO code, default RU): an exit there means the VPN is not used, the icon turns red.
    var homeCountry: String? = nil
    var homeCountryCode: String { (homeCountry ?? "RU").uppercased() }
    /// A rung pinned from the menu or `lightvpn use`; nil = automatic (the guard keeps the first rung while it holds).
    var pinned: String? = nil
    /// Split routing (see Split).
    var split: Split? = nil
    var splitEnabled: Bool { split?.enabled ?? false }
    var killSwitchEnabled: Bool { killSwitch ?? true }
    /// false: LightVPN is switched off (menu or `lightvpn off`). The guard stops the core, its tunnel and the kill
    /// switch, gives the DNS back and keeps the core from starting at boot, so another VPN can run. Default on.
    var enabled: Bool? = nil
    var isOn: Bool { enabled ?? true }
    var pqKeyShareEnabled: Bool { pqKeyShare ?? true }

    static let `default` = Settings(
        providers: [],
        tiers: [
            // Put the primary provider's exit country first (accounts then see one country), e.g.
            // Tier(name: "Romania", countries: ["Romania"]); then the fastest live node among close countries
            // (pings change all the time, so inside a rung the fastest wins); every provider ends with "any".
            Tier(name: "near", countries: ["Kyrgyzstan", "Kazakhstan", "Moldova", "Hungary", "Poland", "Latvia", "Lithuania",
                                           "Estonia", "Bulgaria", "Serbia", "Slovakia", "Czechia", "Netherlands", "Germany",
                                           "Finland", "France", "Sweden", "Austria", "Switzerland", "Albania", "Europe"]),
        ],
        exclude: ["Russia", "Hong Kong", "China", "Belarus", "Iran", "Torrent", "LTE ONLY"],
        checkURL: "https://www.gstatic.com/generate_204",
        checkInterval: 60,
        controllerPort: 9097,
        mixedPort: 7897
    )
}

enum Paths {
    static let home: URL = {
        if let h = ProcessInfo.processInfo.environment["LIGHTVPN_HOME"] { return URL(fileURLWithPath: h) }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/LightVPN")
    }()
    static var settings: URL { home.appendingPathComponent("settings.json") }
    static var config: URL { home.appendingPathComponent("config.yaml") }
    static var secret: URL { home.appendingPathComponent("secret") }
    static var providers: URL { home.appendingPathComponent("providers") }
    static var rules: URL { home.appendingPathComponent("rules") }
}

extension Settings {
    static func load() throws -> Settings {
        let data = try Data(contentsOf: Paths.settings)
        return try JSONDecoder().decode(Settings.self, from: data)
    }

    func save() throws {
        try FileManager.default.createDirectory(at: Paths.home, withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try enc.encode(self).write(to: Paths.settings, options: .atomic)
        chmod(Paths.settings.path, 0o600)
    }
}

func apiSecret() -> String {
    if let s = try? String(contentsOf: Paths.secret, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty {
        return s
    }
    var bytes = [UInt8](repeating: 0, count: 24)
    _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
    let s = bytes.map { String(format: "%02x", $0) }.joined()
    try? FileManager.default.createDirectory(at: Paths.home, withIntermediateDirectories: true)
    try? s.write(to: Paths.secret, atomically: true, encoding: .utf8)
    chmod(Paths.secret.path, 0o600)
    return s
}
