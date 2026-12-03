import AppKit
import Foundation

// lightvpn — one binary: the menu bar icon (no arguments, or `menubar`) and the CLI.

let usage = """
lightvpn — a tiny VPN on mihomo (the core runs as the LaunchDaemon com.lightvpn.core).

  lightvpn status            where traffic goes now: provider, rung, node, delay, exit country
  lightvpn list              providers and the order Auto tries
  lightvpn add NAME URL [--direct] [--at N]
                             add a subscription (--direct: fetch it without the VPN; --at: its place, 1 = first)
  lightvpn remove NAME       drop a provider
  lightvpn move NAME N       put a provider at place N
  lightvpn use auto|RUNG     pin a rung (e.g. "Backup · near") or go back to automatic order
  lightvpn off | on          switch LightVPN off (no tunnel, kill switch or DNS catching; stays off after a
                             restart, another VPN can run) or on again; the guard applies it within 5 s
  lightvpn pause | resume    traffic without the VPN (mode direct) / back through it
  lightvpn killswitch on|off without the VPN no Internet (the guard applies it within 5 s; no sudo needed)
  lightvpn split on|off      the home country's sites, addresses and apps go direct, the rest through the VPN
  lightvpn export android [FILE]
                             the same setup as a profile for Clash Meta for Android / FlClash (default FILE:
                             android.yaml next to settings.json; it holds the subscription links)
  lightvpn export android --qr [--cmfa]
                             serve it on the local network for 10 min and print a QR code that opens the LightVPN
                             Android app (--cmfa: a plain link for Clash Meta for Android / FlClash)
  lightvpn update            re-download every subscription now
  lightvpn check             health-check every node now
  lightvpn gen [--no-reload] write config.yaml from settings.json and reload the core
  lightvpn menubar           the menu bar icon (what the app runs)
  lightvpn guard             the kill switch and the core's watchdog (root; what com.lightvpn.guard runs)

Settings: ~/Library/Application Support/LightVPN/settings.json
"""

func die(_ msg: String) -> Never {
    FileHandle.standardError.write((msg + "\n").data(using: .utf8)!)
    exit(1)
}

func loadOrDie() -> Settings {
    do { return try Settings.load() } catch { die("cannot read \(Paths.settings.path): \(error)") }
}

func regen(_ s: Settings, reload: Bool = true) {
    do {
        try s.save()
        try writeConfig(s)
        if reload {
            do { try API(settings: s).reload(); print("config reloaded") } catch let e as URLError where e.code == .cannotConnectToHost {
                print("config written (the core is not running; it reads it when it starts)")
            } catch {
                print("config written; the core did not take it: \(error)")
            }
        }
    } catch { die("\(error)") }
}

func printStatus(_ s: Settings) {
    let st = readStatus(s)
    guard st.running else { print("core: not running (\(st.error ?? "no answer"))"); exit(2) }
    if st.mode == "direct" { print("⚠️  PAUSED: traffic goes without the VPN (lightvpn resume)") }
    let ms = st.delay.map { $0 > 0 ? "\($0) ms" : "dead" } ?? "untested"
    print("via:    \(st.rung ?? "?")  →  \(st.node ?? "?")  (\(ms))")
    print("pinned: \(s.pinned ?? "no, automatic order")")
    print("split:  \(s.splitEnabled ? "on: \(s.homeCountryCode) sites and addresses\(splitApps(s).isEmpty ? "" : ", " + splitApps(s).joined(separator: ", ")) go direct" : "off, everything through the VPN")")
    if let e = exitCountry() { print("exit:   \(flag(e.country)) \(e.country) \(e.ip)") } else { print("exit:   unknown (no answer)") }
    print("\nrungs (Auto tries them top down):")
    for r in st.rungs where !r.empty {
        let d = r.delay.map { $0 > 0 ? "\($0) ms" : "dead" } ?? "untested"
        print("  \(r.name == st.rung ? "▶" : " ") \(r.name.padding(toLength: 28, withPad: " ", startingAt: 0)) \(d.padding(toLength: 9, withPad: " ", startingAt: 0)) \(r.node ?? "")")
    }
}

let args = Array(CommandLine.arguments.dropFirst()).filter { !$0.hasPrefix("-psn") }
let cmd = args.first ?? "menubar"

switch cmd {
case "menubar":
    runMenuBar(handOff: args.isEmpty)     // no arguments: opened as an app from Finder or Launchpad
case "status":
    let g = GuardState.read()
    if !loadOrDie().isOn {
        print("LightVPN: OFF (no tunnel, no kill switch; lightvpn on)\(g.fresh ? "" : "\nguard: not running")")
        exit(0)
    }
    print(g.fresh ? (g.killSwitch ? "kill switch: on (no Internet without the VPN)" : "kill switch: OFF") : "guard: not running")
    if g.fresh, !g.note.isEmpty { print("guard: \(g.note)") }
    printStatus(loadOrDie())
case "guard":
    guard getuid() == 0 else { die("lightvpn guard runs as root (the LaunchDaemon com.lightvpn.guard)") }
    Guard().loop()
case "list":
    let s = loadOrDie()
    for (i, p) in s.providers.enumerated() {
        print("\(i + 1). \(p.name)\(p.isEnabled ? "" : " (off)")  fetch: \(p.fetchVia)")
    }
    print("\ncountry order inside each provider: " + s.tiers.map { "\($0.name) [\($0.countries.joined(separator: ", "))]" }.joined(separator: " → ") + " → any")
    print("never: " + s.exclude.joined(separator: ", "))
case "add":
    guard args.count >= 3 else { die(usage) }
    var s = (try? Settings.load()) ?? .default
    let name = args[1], url = args[2]
    guard URL(string: url)?.scheme?.hasPrefix("http") == true else { die("URL must be an http(s) subscription link") }
    s.providers.removeAll { $0.name == name }
    var p = Provider(name: name, url: url)
    if args.contains("--direct") { p.fetch = "direct" }
    var at = s.providers.count
    if let i = args.firstIndex(of: "--at"), i + 1 < args.count, let n = Int(args[i + 1]) { at = max(0, min(s.providers.count, n - 1)) }
    s.providers.insert(p, at: at)
    regen(s)
    print("added \(name) at place \(at + 1)")
case "remove":
    guard args.count >= 2 else { die(usage) }
    var s = loadOrDie()
    let before = s.providers.count
    s.providers.removeAll { $0.name == args[1] }
    if s.providers.count == before { die("no provider \(args[1])") }
    regen(s)
case "move":
    guard args.count >= 3, let n = Int(args[2]) else { die(usage) }
    var s = loadOrDie()
    guard let i = s.providers.firstIndex(where: { $0.name == args[1] }) else { die("no provider \(args[1])") }
    let p = s.providers.remove(at: i)
    s.providers.insert(p, at: max(0, min(s.providers.count, n - 1)))
    regen(s)
case "use":
    guard args.count >= 2 else { die(usage) }
    var s = loadOrDie()
    let auto = args[1].lowercased() == "auto"
    let target = auto ? "Auto" : args.dropFirst().joined(separator: " ")
    s.pinned = auto ? nil : target
    do {
        try s.save()
        try API(settings: s).select("VPN", target); API(settings: s).flushFakeIP()
        print(auto ? "VPN → automatic: the first rung while it holds, the backups only when it fails 3 checks in a row" : "VPN → \(target) (pinned)")
    } catch { die("\(error)") }
case "pause", "resume":
    let s = loadOrDie()
    do { try API(settings: s).setMode(cmd == "pause" ? "direct" : "rule"); print(cmd == "pause" ? "paused: no VPN" : "resumed: through the VPN") } catch { die("\(error)") }
case "update":
    let s = loadOrDie()
    for p in s.providers where p.isEnabled {
        do { try API(settings: s).updateProvider(p.name); print("\(p.name): updated") } catch {
            print("\(p.name): the core could not update it (\(error)), downloading directly")
            do { try fetchSubscription(p); print("\(p.name): downloaded") } catch { print("\(p.name): \(error)") }
        }
    }
    regen(s)
case "check":
    let s = loadOrDie()
    for p in s.providers where p.isEnabled { try? API(settings: s).checkProvider(p.name) }
    _ = try? API(settings: s).groupDelay("Auto", url: s.checkURL)
    printStatus(s)
case "killswitch":
    guard args.count >= 2, ["on", "off"].contains(args[1]) else { die("lightvpn killswitch on|off") }
    var s = loadOrDie()
    s.killSwitch = args[1] == "on"
    do { try s.save() } catch { die("\(error)") }
    print("kill switch \(args[1]) (the guard applies it within 5 s\(GuardState.read().fresh ? "" : "; the guard is not running now"))")
case "off", "on":
    var s = loadOrDie()
    s.enabled = cmd == "on"
    do { try s.save() } catch { die("\(error)") }
    let g = GuardState.read()
    print(cmd == "on" ? "LightVPN on" : "LightVPN off: no tunnel, no kill switch, the network's own DNS; stays off after a restart")
    if !g.fresh { print("the guard is not running, so nothing changes until: sudo scripts/\(cmd == "on" ? "activate" : "deactivate").sh") }
    else { print("(the guard applies it within 5 s)") }
case "split":
    guard args.count >= 2, ["on", "off"].contains(args[1]) else { die("lightvpn split on|off") }
    var s = loadOrDie()
    var sp = s.split ?? Split()
    sp.enabled = args[1] == "on"
    s.split = sp
    regen(s)
    print(args[1] == "on" ? "split on: \(s.homeCountryCode) sites and addresses go direct, the rest through the VPN" : "split off: everything through the VPN")
case "export":
    guard args.count >= 2, args[1] == "android" else { die("lightvpn export android [FILE | --qr]") }
    let s = loadOrDie()
    if s.providers.filter(\.isEnabled).isEmpty { die("no providers yet: lightvpn add NAME URL") }
    if args.contains("--qr") {
        guard let host = lanAddress() else { die("no local network address (Wi-Fi or Ethernet) to serve the profile on") }
        setvbuf(stdout, nil, _IOLBF, 0)   // it never exits normally: print line by line, also into a pipe
        do {
            let srv = try ProfileServer(body: androidProfile(s), host: host)
            srv.onDownload = { print("downloaded by \($0)") }
            let other = args.contains("--cmfa")
            print(qrTerminal(other ? srv.url : srv.appLink))
            print(srv.url)
            print("")
            print(other ? """
            Phone on the same network: scan the code, then in Clash Meta for Android: Profiles → + → URL (paste the link),
            or open it in the browser and import the downloaded lightvpn.yaml as a file. FlClash takes the same.
            """ : """
            Phone on the same network, with the LightVPN app: scan the code with the camera, LightVPN opens, tap Save.
            Another client (Clash Meta for Android, FlClash): run with --cmfa, or paste the link above as a URL profile.
            """)
            print("Serving for 10 min, Ctrl-C stops it. The link carries your subscription links: do not post it anywhere.")
            DispatchQueue.main.asyncAfter(deadline: .now() + 600) { exit(0) }
            dispatchMain()
        } catch { die("\(error)") }
    }
    let out = args.count >= 3 ? URL(fileURLWithPath: args[2]) : Paths.home.appendingPathComponent("android.yaml")
    do { try writeAndroidProfile(s, to: out) } catch { die("\(error)") }
    print("wrote \(out.path) (mode 0600: it holds the subscription links; move it to the phone by cable, not through a cloud)")
case "gen":
    regen(loadOrDie(), reload: !args.contains("--no-reload"))
case "init":
    // first install: settings.json with the defaults (providers are added with `add`)
    if FileManager.default.fileExists(atPath: Paths.settings.path) { print("settings.json exists, kept") } else { try? Settings.default.save() }
    regen(loadOrDie(), reload: false)
case "-h", "--help", "help":
    print(usage)
default:
    die(usage)
}
