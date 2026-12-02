import Foundation

// `lightvpn guard` — the root LaunchDaemon com.lightvpn.guard. Every 5 s it:
//  1. holds the kill switch: a pf anchor that lets traffic leave the Mac's network cards only from root processes
//     (the mihomo core and Tailscale), to the local network, DHCP and link-local; everything else must go through a
//     tunnel. So if the core dies, hangs or loses its routes, apps (and the Colima VM) get no Internet instead of
//     going out from Russia. Inbound connections and replies to them are never touched (ssh, Tailscale Serve, Funnel).
//  2. watches the core: no API answer, routes not through its utun, or no working node for minutes -> health check,
//     fresh subscriptions, then a restart (with backoff). The core's launchd KeepAlive restarts it when it exits.
//  3. keeps config.good, the last config that carried traffic; core-run.sh falls back to it if config.yaml breaks.
//  4. writes /var/run/lightvpn/state.json for the menu icon.

let anchor = "com.apple/lightvpn"
let stateDir = URL(fileURLWithPath: "/var/run/lightvpn")
let guardLog = "/Library/Logs/LightVPN/guard.log"

@discardableResult
func run(_ path: String, _ args: [String], timeout: TimeInterval = 10, input: String? = nil) -> (code: Int32, out: String) {
    // The guard never returns to a run loop, so without a pool every Process/Pipe/FileHandle stays alive and the pipes'
    // descriptors pile up (thousands after a few hours), until no tool can be started at all.
    autoreleasepool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        let out = Pipe()
        p.standardOutput = out
        p.standardError = out
        let inp: Pipe? = input == nil ? nil : Pipe()
        p.standardInput = inp ?? FileHandle.nullDevice
        func closeAll(reader: Bool) {
            try? out.fileHandleForWriting.close()
            if reader { try? out.fileHandleForReading.close() }
            try? inp?.fileHandleForReading.close()
            try? inp?.fileHandleForWriting.close()
        }
        do { try p.run() } catch { closeAll(reader: true); return (-1, "\(error)") }
        try? out.fileHandleForWriting.close()   // our copy of the write end, or the read below never sees EOF
        if let input, let inp { inp.fileHandleForWriting.write(input.data(using: .utf8)!); try? inp.fileHandleForWriting.close() }
        let deadline = Date().addingTimeInterval(timeout)
        var data = Data()
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async { data = out.fileHandleForReading.readDataToEndOfFile(); done.signal() }
        while p.isRunning && Date() < deadline { usleep(50_000) }
        if p.isRunning { p.terminate(); usleep(200_000); if p.isRunning { kill(p.processIdentifier, SIGKILL) } }
        let read = done.wait(timeout: .now() + 2) == .success
        p.waitUntilExit()
        closeAll(reader: read)   // a reader still blocked (a grandchild holds the pipe) must not see its handle closed
        return (p.terminationStatus, read ? String(data: data, encoding: .utf8) ?? "" : "")
    }
}

/// Interfaces with their IPv4 addresses, straight from the kernel (no tool to start).
func interfaces() -> [(name: String, ip: String)] {
    var list: [(String, String)] = []
    var head: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&head) == 0, let first = head else { return [] }
    defer { freeifaddrs(head) }
    for p in sequence(first: first, next: { $0.pointee.ifa_next }) {
        let name = String(cString: p.pointee.ifa_name)
        var ip = ""
        if let a = p.pointee.ifa_addr, a.pointee.sa_family == UInt8(AF_INET) {
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(a, socklen_t(a.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                ip = String(cString: host)
            }
        }
        list.append((name, ip))
    }
    return list
}

func glog(_ s: String) {
    let df = DateFormatter(); df.dateFormat = "yyyy-MM-dd HH:mm:ss"
    let line = "\(df.string(from: Date())) \(s)\n"
    if let h = FileHandle(forWritingAtPath: guardLog) { h.seekToEndOfFile(); h.write(line.data(using: .utf8)!); try? h.close() }
    else { FileManager.default.createFile(atPath: guardLog, contents: line.data(using: .utf8)) }
}

/// Tunnel interfaces right now (Tailscale's and the core's utun among them).
func tunnelInterfaces() -> [String] {
    Array(Set(interfaces().map(\.name).filter { $0.hasPrefix("utun") })).sorted()
}

func killSwitchRules(tunnels: [String]) -> String {
    var r = """
    # LightVPN kill switch (lightvpn guard). Outbound only; inbound and its replies pass untouched.
    pass in quick all no state
    pass out quick on lo0 all no state

    """
    for t in tunnels { r += "pass out quick on \(t) all no state\n" }
    r += """
    pass out quick inet to { 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16, 169.254.0.0/16, 224.0.0.0/4, 255.255.255.255 } no state
    pass out quick inet6 to { fe80::/10, ff00::/8, fc00::/7 } no state
    pass out quick inet proto udp from any port 68 to any port 67 no state
    pass out quick proto { tcp, udp } all user root flags any keep state
    block return out quick all

    """
    return r
}

final class Guard {
    var settings: Settings
    var appliedRules = ""
    var lastAnchorCheck = Date.distantPast
    var apiFails = 0, routeFails = 0, probeFails = 0
    var lastProbe = Date.distantPast
    var lastRestart = Date.distantPast
    var restartBackoff: TimeInterval = 30
    var restarts = 0
    var lastProbeOK: Date?
    var killSwitchOn = false
    var ksBrokenUntil = Date.distantPast   // the rules cut the core itself off: stay off for a while
    var note = ""
    var lastSteer = Date.distantPast
    var primaryFails = 0, primaryOKs = 0
    /// LightVPN switched off: the core is stopped and kept from starting (see Settings.enabled).
    var off = false

    init() { settings = (try? Settings.load()) ?? .default }

    func loop() -> Never {
        glog("guard started (\(settings.isOn ? "kill switch \(settings.killSwitchEnabled ? "on" : "off")" : "LightVPN off"))")
        // the core not loaded at start (scripts/deactivate.sh, or a boot after switching off): on means start it
        off = !coreLoaded()
        while true {
            autoreleasepool {
                settings = (try? Settings.load()) ?? settings
                if settings.isOn {
                    if off { switchOn() }
                    killSwitch()
                    watchCore()
                } else {
                    switchOff()
                }
                writeState()
            }
            sleep(5)
        }
    }

    // MARK: on / off

    let coreJob = "system/com.lightvpn.core"

    func coreLoaded() -> Bool { run("/bin/launchctl", ["print", coreJob]).code == 0 }

    /// Off: no kill switch, no core (so no tunnel and no DNS catching), the network's own DNS back. `launchctl disable`
    /// keeps launchd from starting the core at boot. Checked every round: anything that starts the core again is undone.
    func switchOff() {
        if !appliedRules.isEmpty || killSwitchOn || !off {
            run("/sbin/pfctl", ["-a", anchor, "-F", "rules"])
            appliedRules = ""; killSwitchOn = false
        }
        if !off || coreLoaded() {
            glog("LightVPN off (settings): core stopped, kill switch off, DNS given back")
            run("/bin/launchctl", ["disable", coreJob])
            run("/bin/launchctl", ["bootout", coreJob], timeout: 20)
            for _ in 0..<40 { if !coreLoaded() { break }; usleep(250_000) }
            let r = run("/bin/zsh", ["/usr/local/lightvpn/restore-dns.sh"], timeout: 60)
            if r.code != 0 { glog("restore-dns.sh failed (\(r.code)): \(r.out.prefix(300))") }
        }
        off = true
        note = "LightVPN off"
    }

    func switchOn() {
        glog("LightVPN on (settings): starting the core")
        run("/bin/launchctl", ["enable", coreJob])
        for _ in 0..<5 {
            run("/bin/launchctl", ["bootstrap", "system", "/Library/LaunchDaemons/com.lightvpn.core.plist"], timeout: 20)
            if coreLoaded() { break }
            sleep(1)
        }
        off = false
        note = ""
        apiFails = 0; routeFails = 0; probeFails = 0
        lastRestart = Date()        // give it a moment before the watchdog may restart it
        lastAnchorCheck = .distantPast
    }

    // MARK: kill switch

    func killSwitch() {
        guard settings.killSwitchEnabled else {
            if killSwitchOn || !appliedRules.isEmpty {
                run("/sbin/pfctl", ["-a", anchor, "-F", "rules"])
                appliedRules = ""; killSwitchOn = false
                glog("kill switch off (settings)")
            }
            return
        }
        guard Date() > ksBrokenUntil else { return }
        let rules = killSwitchRules(tunnels: tunnelInterfaces())
        let stale = Date().timeIntervalSince(lastAnchorCheck) > 30
        if rules != appliedRules || stale {
            lastAnchorCheck = Date()
            let info = run("/sbin/pfctl", ["-s", "info"]).out
            let loaded = run("/sbin/pfctl", ["-a", anchor, "-s", "rules"]).out
            let present = loaded.contains("block return out")
            if rules != appliedRules || !present {
                // Self-test around the first load: root (the core, Tailscale) must still get out afterwards.
                let firstLoad = !present
                let before = firstLoad ? directInternet() : false
                let tunnelBefore = firstLoad ? userGetsOut(direct: false) : false
                let r = run("/sbin/pfctl", ["-a", anchor, "-f", "-"], input: rules)
                let nowLoaded = run("/sbin/pfctl", ["-a", anchor, "-s", "rules"]).out.contains("block return out")
                if r.code == 0, nowLoaded { glog("kill switch rules loaded (\(tunnelInterfaces().joined(separator: ", ")))") }
                else { glog("pfctl load failed (\(r.code), loaded: \(nowLoaded)): \(r.out.prefix(300))") }
                appliedRules = r.code == 0 && nowLoaded ? rules : ""
                if !appliedRules.isEmpty, firstLoad, before {
                    if !info.contains("Status: Enabled") { enablePF() }
                    let rootOK = directInternet()
                    let tunnelOK = !tunnelBefore || userGetsOut(direct: false)
                    if !rootOK || !tunnelOK {
                        run("/sbin/pfctl", ["-a", anchor, "-F", "rules"])
                        appliedRules = ""; killSwitchOn = false
                        ksBrokenUntil = Date().addingTimeInterval(600)
                        note = "kill switch removed: the rules cut off \(rootOK ? "the tunnel" : "the core itself") (see guard.log)"
                        glog("SELF-TEST FAILED: with the rules on \(rootOK ? "programs cannot use the tunnel" : "root cannot reach the Internet"); rules removed for 10 min")
                        return
                    }
                    if userGetsOut(direct: true) {
                        note = "kill switch ineffective: programs get out past the tunnel"
                        glog("SELF-TEST: programs still get out directly, past the tunnel; the rules do not work")
                    }
                    glog("self-test passed: root gets out, programs only through the tunnel\(tunnelBefore ? "" : " (the tunnel was down, not checked)")")
                }
            }
            if !run("/sbin/pfctl", ["-s", "info"]).out.contains("Status: Enabled") { enablePF() }
            killSwitchOn = !appliedRules.isEmpty
        }
    }

    func enablePF() {
        let e = run("/sbin/pfctl", ["-E"])
        if let tok = e.out.components(separatedBy: "Token : ").last?.split(separator: "\n").first {
            try? FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
            try? String(tok).write(to: stateDir.appendingPathComponent("pf.token"), atomically: true, encoding: .utf8)
        }
        glog("pf enabled")
    }

    // MARK: core

    func restartCore(_ why: String) {
        guard Date().timeIntervalSince(lastRestart) > restartBackoff else { return }
        glog("restarting core: \(why)")
        run("/bin/launchctl", ["kickstart", "-k", "system/com.lightvpn.core"], timeout: 20)
        lastRestart = Date(); restarts += 1
        restartBackoff = min(restartBackoff * 2, 600)
        apiFails = 0; routeFails = 0; probeFails = 0
    }

    func watchCore() {
        let api = API(settings: settings)
        guard (try? api.call("GET", "/version", timeout: 3)) != nil else {
            apiFails += 1
            note = "the core does not answer"
            if apiFails >= 4 { restartCore("API silent for \(apiFails * 5) s") }
            return
        }
        apiFails = 0
        let mode = (try? api.mode()) ?? "rule"

        // the default path must go through the core's tunnel (mihomo's utun carries 198.18.0.1)
        let route = run("/sbin/route", ["-n", "get", "1.1.1.1"])
        let iface = route.out.split(separator: "\n").first { $0.contains("interface:") }?.split(separator: ":").last?.trimmingCharacters(in: .whitespaces) ?? ""
        if route.code == 0, !iface.isEmpty {
            let coreTun = interfaces().contains { $0.name == iface && $0.ip == "198.18.0.1" }
            if !coreTun { routeFails += 1; note = "the route bypasses the tunnel (\(iface))" } else { routeFails = 0 }
        }   // no route at all = no network: restarting the core would not help
        if routeFails >= 3 { restartCore("default route via \(iface), not the core's tunnel") ; return }

        if mode == "rule" { steer(api) }
        guard mode == "rule", Date().timeIntervalSince(lastProbe) >= 30 else { return }
        lastProbe = Date()
        if probeThroughCore() {
            if probeFails > 0 { glog("traffic flows again after \(probeFails) failed probes") }
            probeFails = 0; lastProbeOK = Date(); restartBackoff = 30; note = ""
            saveGoodConfig()
            return
        }
        // nothing works through the VPN: is the network itself up? (root may go out directly)
        guard directInternet() else { note = "no Internet from the ISP"; return }
        probeFails += 1
        note = "no VPN server answers"
        glog("probe through the core failed (\(probeFails))")
        switch probeFails {
        case 2: for p in settings.providers where p.isEnabled { try? api.checkProvider(p.name) }
        case 4:
            for p in settings.providers where p.isEnabled {
                if (try? api.updateProvider(p.name)) == nil { try? fetchSubscription(p) }
            }
            if (try? writeConfig(settings)) != nil { try? api.reload() }
        case 8, 16, 32: restartCore("no node carried traffic for \(probeFails / 2) min")
        default: break
        }
    }

    /// Sticky primary. mihomo's fallback group leaves the first rung on a single failed check, and a provider with a
    /// single entry server that refuses a connection now and then made every blip move the traffic to another provider
    /// and country. So unless
    /// a rung is pinned, VPN points straight at the first rung, and only 3 failed checks in a row (~30 s) hand the
    /// traffic to Auto (the backups); 3 good checks in a row bring it back.
    func steer(_ api: API) {
        guard Date().timeIntervalSince(lastSteer) >= 10 else { return }
        lastSteer = Date()
        func enc(_ s: String) -> String { s.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? s }
        let now = (try? api.call("GET", "/proxies/VPN") as? [String: Any])?["now"] as? String
        if let pin = settings.pinned {
            if let now, now != pin, (try? api.select("VPN", pin)) != nil { glog("VPN pinned to \(pin) again") }   // e.g. after a core restart
            return
        }
        guard let primary = ((try? api.call("GET", "/proxies/Auto") as? [String: Any])?["all"] as? [String])?.first else { return }
        let ok = (try? api.call("GET", "/proxies/\(enc(primary))/delay?timeout=5000&url=\(enc(settings.checkURL))", timeout: 8)) != nil
        if ok { primaryFails = 0; primaryOKs += 1 } else { primaryOKs = 0; primaryFails += 1 }
        if now == primary, primaryFails >= 3 {
            if (try? api.select("VPN", "Auto")) != nil { glog("\(primary) failed 3 checks in a row: traffic to the backups") }
        } else if now != primary, primaryOKs >= 3 {
            if (try? api.select("VPN", primary)) != nil { glog("traffic back on \(primary)") }
        }
    }

    func probeThroughCore() -> Bool {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 8
        c.connectionProxyDictionary = [
            kCFNetworkProxiesHTTPSEnable: true, kCFNetworkProxiesHTTPSProxy: "127.0.0.1", kCFNetworkProxiesHTTPSPort: settings.mixedPort,
            kCFNetworkProxiesHTTPEnable: true, kCFNetworkProxiesHTTPProxy: "127.0.0.1", kCFNetworkProxiesHTTPPort: settings.mixedPort,
        ] as [AnyHashable: Any]
        let s = URLSession(configuration: c)
        defer { s.invalidateAndCancel() }
        for u in [settings.checkURL, "https://cp.cloudflare.com/generate_204"] {
            if let url = URL(string: u), let (_, r) = try? syncData(s, URLRequest(url: url)),
               let code = (r as? HTTPURLResponse)?.statusCode, code < 500 { return true }
        }
        return false
    }

    /// The network card the system's own default route uses (not a utun).
    func primaryDevice() -> String {
        run("/usr/sbin/netstat", ["-rn", "-f", "inet"]).out.split(separator: "\n")
            .first { $0.hasPrefix("default") && !$0.contains("utun") && !$0.contains("link#") }?
            .split(separator: " ").last.map(String.init) ?? "en0"
    }

    func directInternet() -> Bool {
        let r = run("/usr/bin/curl", ["-s", "-o", "/dev/null", "-m", "6", "--interface", primaryDevice(), "-w", "%{http_code}", "https://ya.ru"], timeout: 9)
        return r.out != "000" && !r.out.isEmpty
    }

    /// An ordinary program (user nobody, so pf's `user root` rule does not apply): through the tunnel, or straight out
    /// of the network card.
    func userGetsOut(direct: Bool) -> Bool {
        var args = ["-u", "nobody", "/usr/bin/curl", "-s", "-o", "/dev/null", "-m", "6", "-w", "%{http_code}"]
        if direct { args += ["--interface", primaryDevice()] }
        let r = run("/usr/bin/sudo", args + ["https://1.1.1.1/cdn-cgi/trace"], timeout: 9)
        return r.out.hasPrefix("2")
    }

    func saveGoodConfig() {
        let good = Paths.home.appendingPathComponent("config.good.yaml")
        let fm = FileManager.default
        let cm = (try? fm.attributesOfItem(atPath: Paths.config.path)[.modificationDate] as? Date) ?? nil
        let gm = (try? fm.attributesOfItem(atPath: good.path)[.modificationDate] as? Date) ?? nil
        if let cm, gm == nil || cm > gm! {
            _ = try? fm.removeItem(at: good)
            try? fm.copyItem(at: Paths.config, to: good)
        }
    }

    func writeState() {
        let iso = ISO8601DateFormatter()
        let st: [String: Any] = [
            "killSwitch": killSwitchOn,
            "updated": iso.string(from: Date()),
            "lastProbeOK": lastProbeOK.map { iso.string(from: $0) } ?? "",
            "restarts": restarts,
            "note": note,
            "off": off,
        ]
        try? FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
        if let d = try? JSONSerialization.data(withJSONObject: st) {
            try? d.write(to: stateDir.appendingPathComponent("state.json"), options: .atomic)
        }
    }
}

struct GuardState {
    var killSwitch = false
    var note = ""
    var fresh = false
    var off = false
    static func read() -> GuardState {
        guard let d = try? Data(contentsOf: URL(fileURLWithPath: "/var/run/lightvpn/state.json")),
              let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return GuardState() }
        var g = GuardState()
        g.killSwitch = j["killSwitch"] as? Bool ?? false
        g.note = j["note"] as? String ?? ""
        g.off = j["off"] as? Bool ?? false
        if let u = j["updated"] as? String, let t = ISO8601DateFormatter().date(from: u) { g.fresh = Date().timeIntervalSince(t) < 30 }
        return g
    }
}
