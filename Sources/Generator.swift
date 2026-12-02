import Foundation

// settings.json -> config.yaml for mihomo.
//
// Groups, in the order "Auto" tries them (a fallback group: the first one that passes its health check wins,
// and it moves back up as soon as a better rung is alive again):
//   <provider 1> · <tier 1> ... <provider 1> · <tier n>, <provider 1> · any,
//   <provider 2> · <tier 1> ... and so on.
// Every rung is a url-test group (its fastest live node). An empty rung holds only REJECT, so it fails its check and is
// skipped: there is no path to DIRECT anywhere, the Mac never goes out without the VPN unless the user pauses it
// or turns on split routing (then the home country's sites, addresses and chosen apps go direct, see splitRules).
// "VPN" is the selector the rules use: Auto by default, or any rung pinned from the menu.

let countryFlags: [String: String] = [
    "Romania": "🇷🇴", "Kyrgyzstan": "🇰🇬", "Kazakhstan": "🇰🇿", "Moldova": "🇲🇩", "Hungary": "🇭🇺", "Poland": "🇵🇱",
    "Latvia": "🇱🇻", "Lithuania": "🇱🇹", "Estonia": "🇪🇪", "Bulgaria": "🇧🇬", "Serbia": "🇷🇸", "Slovakia": "🇸🇰",
    "Czechia": "🇨🇿", "Netherlands": "🇳🇱", "Germany": "🇩🇪", "Finland": "🇫🇮", "France": "🇫🇷", "Sweden": "🇸🇪",
    "Austria": "🇦🇹", "Switzerland": "🇨🇭", "Albania": "🇦🇱", "Europe": "🇪🇺", "Russia": "🇷🇺", "Hong Kong": "🇭🇰",
    "China": "🇨🇳", "Belarus": "🇧🇾", "Iran": "🇮🇷", "Turkey": "🇹🇷", "UAE": "🇦🇪", "USA": "🇺🇸", "Canada": "🇨🇦",
    "Japan": "🇯🇵", "Singapore": "🇸🇬", "India": "🇮🇳", "Brazil": "🇧🇷", "Nigeria": "🇳🇬", "Georgia": "🇬🇪",
    "Armenia": "🇦🇲", "Uzbekistan": "🇺🇿", "United Kingdom": "🇬🇧", "Spain": "🇪🇸", "Italy": "🇮🇹",
]

func regexAlternation(_ words: [String]) -> String {
    var parts: [String] = []
    for w in words {
        parts.append(NSRegularExpression.escapedPattern(for: w))
        if let f = countryFlags[w] { parts.append(f) }
    }
    return "(?i)(" + parts.joined(separator: "|") + ")"
}

func slug(_ s: String) -> String {
    let x = s.lowercased().unicodeScalars.map { CharacterSet.alphanumerics.contains($0) && $0.isASCII ? Character($0) : "-" }
    return String(x).split(separator: "-").joined(separator: "-")
}

/// YAML double-quoted scalar.
func q(_ s: String) -> String {
    var out = "\""
    for ch in s.unicodeScalars {
        switch ch {
        case "\"": out += "\\\""
        case "\\": out += "\\\\"
        case "\n": out += "\\n"
        default: out.unicodeScalars.append(ch)
        }
    }
    return out + "\""
}

// Split routing lists, from MetaCubeX/meta-rules-dat: the home country's sites (geosite category-<cc>, not every
// country has one) and addresses (geoip <cc>). Fetched by `lightvpn gen`, then kept fresh by the core daily.
let ruleListBase = "https://github.com/MetaCubeX/meta-rules-dat/raw/meta/geo/"

struct RuleList {
    let name: String, behavior: String, url: String
    var file: URL { Paths.rules.appendingPathComponent(name + ".mrs") }
}

func splitLists(_ s: Settings) -> [RuleList] {
    let cc = s.homeCountryCode.lowercased()
    return [RuleList(name: "home-sites", behavior: "domain", url: ruleListBase + "geosite/category-\(cc).mrs"),
            RuleList(name: "home-ips", behavior: "ipcidr", url: ruleListBase + "geoip/\(cc).mrs")]
}

/// Domain suffixes as written in settings: "example.com", ".example.com" or "+.example.com"; nothing a rule can't hold.
func cleanSuffixes(_ list: [String]?) -> [String] {
    (list ?? []).map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
        .map { $0.hasPrefix("+.") ? String($0.dropFirst(2)) : $0.hasPrefix(".") ? String($0.dropFirst()) : $0 }
        .filter { !$0.isEmpty && !$0.contains(",") && !$0.contains(" ") }
}

/// The home country's top-level domains: its ccTLD, plus .su and .рф for Russia.
func homeTLDs(_ cc: String) -> [String] { cc == "RU" ? ["ru", "su", "xn--p1ai"] : [cc.lowercased()] }

/// The apps that go direct: Mac bundle names ("Yandex", for /Yandex.app/) or Android package names.
func splitApps(_ s: Settings, for target: Target = .mac) -> [String] {
    guard s.splitEnabled else { return [] }
    let list = target == .mac ? (s.split?.apps ?? []).map { $0.hasSuffix(".app") ? String($0.dropLast(4)) : $0 }
                              : s.split?.androidApps ?? []
    return list.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty && !$0.contains(",") }
}

/// The rules split routing adds in front of MATCH: the VPN exceptions first, then everything that goes direct.
/// Addresses match only connections made to an IP (no-resolve): looking up every name would slow everything down.
func splitRules(_ s: Settings, for target: Target = .mac) -> [String] {
    guard s.splitEnabled else { return [] }
    var r = cleanSuffixes(s.split?.vpn).map { "DOMAIN-SUFFIX,\($0),VPN" }
    r += (homeTLDs(s.homeCountryCode) + cleanSuffixes(s.split?.domains)).map { "DOMAIN-SUFFIX,\($0),DIRECT" }
    let lists = splitLists(s).filter { FileManager.default.fileExists(atPath: $0.file.path) }
    r += lists.filter { $0.behavior == "domain" }.map { "RULE-SET,\($0.name),DIRECT" }
    r += splitApps(s, for: target).map {
        target == .mac ? "PROCESS-PATH-REGEX,(?i)/\(NSRegularExpression.escapedPattern(for: $0))\\.app/,DIRECT" : "PROCESS-NAME,\($0),DIRECT"
    }
    r += lists.filter { $0.behavior == "ipcidr" }.map { "RULE-SET,\($0.name),DIRECT,no-resolve" }
    return r
}

/// Downloads the split routing lists that are missing (a country without a site list is skipped: its ccTLD still works).
func fetchSplitLists(_ s: Settings) {
    guard s.splitEnabled else { return }
    try? FileManager.default.createDirectory(at: Paths.rules, withIntermediateDirectories: true)
    for l in splitLists(s) where !FileManager.default.fileExists(atPath: l.file.path) {
        guard let url = URL(string: l.url) else { continue }
        for _ in 1...2 {
            guard let (data, resp) = try? syncData(URLSession(configuration: .ephemeral), URLRequest(url: url, timeoutInterval: 25)) else { continue }
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if code == 200, !data.isEmpty { try? data.write(to: l.file, options: .atomic) }
            if code != 0 { break }   // 404: this country has no such list
        }
    }
}

func rungName(_ p: Provider, _ tier: String) -> String { "\(p.name) · \(tier)" }

/// The rungs that have at least one usable node in the provider's cached subscription, in the order Auto tries them.
/// A provider whose cache is missing or unreadable keeps all its rungs (better an empty rung than a missing provider).
func rungs(_ s: Settings) -> [String] {
    plan(s).map(\.name)
}

struct Rung { let name: String; let provider: Provider; let tier: Tier }

func plan(_ s: Settings) -> [Rung] {
    let ex = try? NSRegularExpression(pattern: regexAlternation(s.exclude))
    var out: [Rung] = []
    for p in s.providers where p.isEnabled {
        let names = cachedNodeNames(p).map { "\(p.name) · \($0)" }
        let usable = names.filter { n in !(ex.map { matches($0, n) } ?? false) }
        for t in s.tiers + [Tier(name: "any", countries: [])] {
            if !names.isEmpty {
                if t.countries.isEmpty { if usable.isEmpty { continue } } else {
                    guard let re = try? NSRegularExpression(pattern: regexAlternation(t.countries)),
                          usable.contains(where: { matches(re, $0) }) else { continue }
                }
            }
            out.append(Rung(name: rungName(p, t.name), provider: p, tier: t))
        }
    }
    return out
}

func matches(_ re: NSRegularExpression, _ s: String) -> Bool {
    re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil
}

func cacheFile(_ p: Provider) -> URL { Paths.providers.appendingPathComponent(slug(p.name) + ".yaml") }

/// Node names in a cached subscription: a list of share links (plain or base64) or a Clash YAML.
func cachedNodeNames(_ p: Provider) -> [String] {
    guard let raw = try? String(contentsOf: cacheFile(p), encoding: .utf8) else { return [] }
    return nodeNames(raw)
}

func nodeNames(_ raw: String) -> [String] {
    if raw.contains("proxies:") {
        let re = try! NSRegularExpression(pattern: #"(?m)^\s*-?\s*\{?\s*name:\s*['"]?([^'",}\n]+)"#)
        return re.matches(in: raw, range: NSRange(raw.startIndex..., in: raw)).compactMap {
            Range($0.range(at: 1), in: raw).map { raw[$0].trimmingCharacters(in: .whitespaces) }
        }
    }
    var text = raw
    if !raw.contains("://") {
        var b = raw.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while b.count % 4 != 0 { b += "=" }
        if let d = Data(base64Encoded: b, options: .ignoreUnknownCharacters), let t = String(data: d, encoding: .utf8) { text = t }
    }
    return text.split(whereSeparator: \.isNewline).compactMap { line in
        guard line.contains("://"), let hash = line.lastIndex(of: "#") else { return nil }
        let frag = String(line[line.index(after: hash)...])
        return (frag.removingPercentEncoding ?? frag).trimmingCharacters(in: .whitespaces)
    }
}

/// Downloads a subscription into its cache file (the first install, `lightvpn update`); the core keeps it fresh later.
func fetchSubscription(_ p: Provider) throws {
    guard let url = URL(string: p.url) else { throw LVError("bad URL for \(p.name)") }
    var req = URLRequest(url: url, timeoutInterval: 25)
    req.setValue("clash.meta", forHTTPHeaderField: "User-Agent")
    let (data, resp) = try syncData(URLSession(configuration: .ephemeral), req)
    let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
    guard code == 200, let text = String(data: data, encoding: .utf8), !nodeNames(text).isEmpty else {
        throw LVError("\(p.name): subscription answered HTTP \(code) without nodes")
    }
    try FileManager.default.createDirectory(at: Paths.providers, withIntermediateDirectories: true)
    try data.write(to: cacheFile(p), options: .atomic)
}

/// Where a config runs: this Mac (the LaunchDaemon core with its own TUN, controller and Tailscale next to it) or an
/// Android mihomo client (Clash Meta for Android, FlClash), which brings its own VPN, ports and controller. On a phone
/// the checks are sparser and lazy, for the battery.
enum Target { case mac, android }

func generate(_ s: Settings, secret: String, for target: Target = .mac) -> String {
    let mac = target == .mac
    let providers = s.providers.filter(\.isEnabled)
    let exclude = regexAlternation(s.exclude)
    let nodeCheck = mac ? s.checkInterval : max(s.checkInterval, 300)
    let lazy = mac ? "false" : "true"
    var y = "# Generated by `lightvpn \(mac ? "gen" : "export android")` from settings.json. Do not edit: changes are overwritten.\n"
    if mac {
        y += """
        mixed-port: \(s.mixedPort)
        bind-address: 127.0.0.1
        allow-lan: false

        """
    }
    // ipv6: with it off mihomo leaves IPv6 out of its TUN, and every app that dials IPv6 itself (Telegram's built-in
    // addresses, its own DNS) goes straight out of the network card, past the VPN. On: IPv6 goes into the tunnel and
    // the rules like IPv4 (the DNS still answers IPv4 only, so ordinary apps keep using IPv4).
    y += """
    mode: rule
    log-level: warning
    ipv6: \(mac ? "true" : "false")
    unified-delay: true
    tcp-concurrent: true
    find-process-mode: \(splitApps(s, for: target).isEmpty ? "off" : "strict")
    geodata-mode: false
    geo-auto-update: false
    keep-alive-interval: 30

    """
    if mac {
        y += """
        external-controller: 127.0.0.1:\(s.controllerPort)
        secret: \(q(secret))

        """
    }
    y += """
    profile:
      store-selected: true
      store-fake-ip: false


    """
    if mac {
        y += """
        tun:
          enable: true
          stack: mixed
          auto-route: true
          auto-detect-interface: true
          dns-hijack: ["any:53", "tcp://any:53"]
          route-exclude-address:
            - 100.64.0.0/10      # Tailscale
            - 10.0.0.0/8
            - 172.16.0.0/12
            - 192.168.0.0/16
            - 169.254.0.0/16
            - fc00::/7           # Tailscale and local IPv6
            - fe80::/10


        """
    }
    y += """
    dns:
      enable: true

    """
    if mac { y += "  listen: 127.0.0.1:1053\n" }
    y += """
      ipv6: false
      enhanced-mode: fake-ip
      fake-ip-range: 198.18.0.1/16
      fake-ip-filter: ["+.lan", "+.local", "+.ts.net", "+.arpa", "time.apple.com", "+.pool.ntp.org", "+.msftconnecttest.com", "localhost"]

    """
    if mac {
        y += """
          nameserver-policy:
            "+.ts.net": [100.100.100.100]

        """
    }
    y += """
      nameserver: ["https://1.1.1.1/dns-query", "https://8.8.8.8/dns-query"]
      proxy-server-nameserver: ["https://1.1.1.1/dns-query", "https://77.88.8.8/dns-query", "77.88.8.8"]
      direct-nameserver: \(s.splitEnabled && s.homeCountryCode == "RU"
          ? #"["https://77.88.8.8/dns-query", "77.88.8.8"]  # Yandex: Russian sites get their Russian addresses"#
          : #"["https://1.1.1.1/dns-query", "77.88.8.8"]"#)

    sniffer:
      enable: true
      force-dns-mapping: true
      parse-pure-ip: true
      sniff:
        TLS: {ports: [443, 8443]}
        HTTP: {ports: [80, 8080-8880], override-destination: true}
        QUIC: {ports: [443]}
      skip-domain: ["+.ts.net"]

    proxy-providers:

    """
    for p in providers {
        y += """
          \(q(p.name)):
            type: http
            url: \(q(p.url))
            path: ./providers/\(slug(p.name)).yaml
            interval: 3600
            proxy: \(p.fetchVia == "direct" ? "DIRECT" : "Auto")
            override:
              additional-prefix: \(q(p.name + " · "))\(s.pqKeyShareEnabled ? """

                  override-expr:
                    - '(select(."reality-opts" != null) | ."reality-opts"."support-x25519mlkem768") = true'
            """ : "")
            health-check:
              enable: true
              url: \(q(s.checkURL))
              interval: \(nodeCheck)
              timeout: 4000
              lazy: \(lazy)

        """
    }
    // The lists the Mac could download (a country without a site list has none): the phone's client fetches the same.
    // The Mac has them before the core starts; the phone fetches them at its first start, when the VPN is not up yet,
    // so it takes them directly (GitHub answers from Russia).
    let lists = s.splitEnabled ? splitLists(s).filter { FileManager.default.fileExists(atPath: $0.file.path) } : []
    if !lists.isEmpty {
        y += "\nrule-providers:\n"
        for l in lists {
            y += """
              \(l.name):
                type: http
                behavior: \(l.behavior)
                format: mrs
                url: \(q(l.url))
                path: ./rules/\(l.name).mrs
                interval: \(mac ? 86400 : 21600)
                proxy: \(mac ? "VPN" : "DIRECT")

            """
        }
    }
    y += "\nproxy-groups:\n"
    let all = rungs(s)
    y += """
      - name: VPN
        type: select
        proxies: [\((["Auto"] + all).map(q).joined(separator: ", "))]
      - name: Auto
        type: fallback
        proxies: [\(all.map(q).joined(separator: ", "))]
        url: \(q(s.checkURL))
        interval: \(mac ? 20 : 120)
        timeout: 4000
        max-failed-times: 2
        lazy: \(lazy)

    """
    for r in plan(s) {
        let p = r.provider, t = r.tier
        y += """
          - name: \(q(r.name))
            type: url-test
            use: [\(q(p.name))]

        """
        if !t.countries.isEmpty { y += "    filter: \(q(regexAlternation(t.countries)))\n" }
        y += """
            exclude-filter: \(q(exclude))
            empty-fallback: REJECT
            url: \(q(s.checkURL))
            interval: \(nodeCheck)
            tolerance: 50
            lazy: \(lazy)

        """
    }
    y += "\nrules:\n"
    if mac {
        y += """
          - IP-CIDR,100.64.0.0/10,DIRECT,no-resolve
          - DOMAIN-SUFFIX,ts.net,DIRECT

        """
    }
    y += """
      - DOMAIN-SUFFIX,local,DIRECT
      - IP-CIDR,127.0.0.0/8,DIRECT,no-resolve
      - IP-CIDR,10.0.0.0/8,DIRECT,no-resolve
      - IP-CIDR,172.16.0.0/12,DIRECT,no-resolve
      - IP-CIDR,192.168.0.0/16,DIRECT,no-resolve
      - IP-CIDR,169.254.0.0/16,DIRECT,no-resolve
      - IP-CIDR,224.0.0.0/4,DIRECT,no-resolve

    """
    for r in splitRules(s, for: target) { y += "  - \(q(r))\n" }
    y += "  - MATCH,VPN\n"
    return y
}

func writeConfig(_ s: Settings) throws {
    let fm = FileManager.default
    try fm.createDirectory(at: Paths.providers, withIntermediateDirectories: true)
    fetchSplitLists(s)
    for p in s.providers where p.isEnabled && cachedNodeNames(p).isEmpty {
        do { try fetchSubscription(p) } catch { FileHandle.standardError.write("warning: \(error)\n".data(using: .utf8)!) }
    }
    let text = generate(s, secret: apiSecret())
    let tmp = Paths.config.appendingPathExtension("tmp")
    try text.write(to: tmp, atomically: true, encoding: .utf8)
    chmod(tmp.path, 0o600)
    _ = try? fm.removeItem(at: Paths.config)
    try fm.moveItem(at: tmp, to: Paths.config)
}
