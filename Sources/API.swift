import Foundation

// A tiny synchronous client for mihomo's REST controller (127.0.0.1, bearer secret). Call it off the main thread.

struct API {
    let base: String
    let secret: String

    init(settings: Settings) {
        base = "http://127.0.0.1:\(settings.controllerPort)"
        secret = apiSecret()
    }

    static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.connectionProxyDictionary = [:]   // never through a proxy: this is localhost
        c.timeoutIntervalForRequest = 8
        return URLSession(configuration: c)
    }()

    @discardableResult
    func call(_ method: String, _ path: String, body: [String: Any]? = nil, timeout: TimeInterval = 8) throws -> Any? {
        guard let url = URL(string: base + path) else { throw LVError("bad path \(path)") }
        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.httpMethod = method
        req.setValue("Bearer \(secret)", forHTTPHeaderField: "Authorization")
        if let body {
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, resp) = try syncData(API.session, req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        let json = data.isEmpty ? nil : try? JSONSerialization.jsonObject(with: data)
        guard (200..<300).contains(code) else {
            let msg = (json as? [String: Any])?["message"] as? String ?? String(data: data, encoding: .utf8) ?? ""
            throw LVError("mihomo \(method) \(path): HTTP \(code) \(msg)")
        }
        return json
    }

    /// Groups and every provider's nodes, by name.
    func proxies() throws -> [String: [String: Any]] {
        let j = try call("GET", "/proxies") as? [String: Any]
        var all = j?["proxies"] as? [String: [String: Any]] ?? [:]
        if let pv = (try? call("GET", "/providers/proxies") as? [String: Any])?["providers"] as? [String: [String: Any]] {
            for (_, prov) in pv {
                for node in prov["proxies"] as? [[String: Any]] ?? [] {
                    if let n = node["name"] as? String, all[n] == nil { all[n] = node }
                }
            }
        }
        return all
    }

    func mode() throws -> String {
        (try call("GET", "/configs") as? [String: Any])?["mode"] as? String ?? "?"
    }

    func setMode(_ m: String) throws { try call("PATCH", "/configs", body: ["mode": m]) }
    func select(_ group: String, _ name: String) throws { try call("PUT", "/proxies/\(esc(group))", body: ["name": name]) }
    func reload() throws { try call("PUT", "/configs?force=true", body: ["path": Paths.config.path], timeout: 30) }
    func updateProvider(_ name: String) throws { try call("PUT", "/providers/proxies/\(esc(name))", timeout: 40) }
    func checkProvider(_ name: String) throws { try call("GET", "/providers/proxies/\(esc(name))/healthcheck", timeout: 40) }
    func groupDelay(_ group: String, url: String) throws -> [String: Any] {
        let u = url.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? url
        return (try call("GET", "/group/\(esc(group))/delay?url=\(u)&timeout=4000", timeout: 30) as? [String: Any]) ?? [:]
    }
    func flushFakeIP() { _ = try? call("POST", "/cache/fakeip/flush") }

    private func esc(_ s: String) -> String { s.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? s }
}

struct LVError: Error, CustomStringConvertible {
    let description: String
    init(_ s: String) { description = s }
}

func syncData(_ session: URLSession, _ req: URLRequest) throws -> (Data, URLResponse) {
    let sem = DispatchSemaphore(value: 0)
    var out: (Data, URLResponse)?
    var err: Error?
    session.dataTask(with: req) { d, r, e in
        if let d, let r { out = (d, r) } else { err = e ?? LVError("no response") }
        sem.signal()
    }.resume()
    sem.wait()
    if let out { return out }
    throw err!
}

// MARK: - The state the menu and `lightvpn status` show

struct Hop { let name: String; let type: String; let delay: Int? }

struct Status {
    var running = false
    var mode = "?"
    var chain: [Hop] = []          // VPN -> Auto -> rung -> node
    var node: String? { chain.last?.name }
    var rung: String? { chain.count >= 2 ? chain[chain.count - 2].name : nil }
    var delay: Int? { chain.last?.delay }
    var rungs: [(name: String, node: String?, delay: Int?, empty: Bool)] = []
    var selected = "Auto"
    var loadedRungs: [String] = []   // the rungs in the running config (to notice that subscriptions changed)
    var error: String?
}

func lastDelay(_ p: [String: Any]) -> Int? {
    guard let h = p["history"] as? [[String: Any]], let d = h.last?["delay"] as? Int else { return nil }
    return d > 0 ? d : 0
}

func readStatus(_ settings: Settings) -> Status {
    var st = Status()
    let api = API(settings: settings)
    do {
        let ps = try api.proxies()
        st.running = true
        st.mode = (try? api.mode()) ?? "?"
        var cur = "VPN"
        var seen = Set<String>()
        while let p = ps[cur], !seen.contains(cur) {
            seen.insert(cur)
            st.chain.append(Hop(name: cur, type: p["type"] as? String ?? "", delay: lastDelay(p)))
            guard let now = p["now"] as? String, !now.isEmpty else { break }
            cur = now
            if ps[cur] == nil { st.chain.append(Hop(name: cur, type: "", delay: nil)); break }
        }
        st.selected = ps["VPN"]?["now"] as? String ?? "Auto"
        st.loadedRungs = (ps["Auto"]?["all"] as? [String]) ?? []
        for r in rungs(settings) {
            guard let g = ps[r] else { continue }
            let members = g["all"] as? [String] ?? []
            let empty = members.isEmpty || members == ["REJECT"]
            let now = g["now"] as? String
            st.rungs.append((r, now, now.flatMap { ps[$0] }.flatMap(lastDelay), empty))
        }
    } catch {
        st.error = "\(error)"
    }
    return st
}

/// Where the Internet sees us (Cloudflare's trace through the tunnel): the country code, "RU" means the VPN is not used.
let traceSession: URLSession = {
    let c = URLSessionConfiguration.ephemeral
    c.timeoutIntervalForRequest = 6
    return URLSession(configuration: c)
}()

func exitCountry() -> (country: String, ip: String)? {
    guard let url = URL(string: "https://1.1.1.1/cdn-cgi/trace"),
          let (d, _) = try? syncData(traceSession, URLRequest(url: url)),
          let text = String(data: d, encoding: .utf8) else { return nil }
    var kv: [String: String] = [:]
    for line in text.split(separator: "\n") {
        let p = line.split(separator: "=", maxSplits: 1).map(String.init)
        if p.count == 2 { kv[p[0]] = p[1] }
    }
    guard let loc = kv["loc"] else { return nil }
    return (loc, kv["ip"] ?? "")
}

func flag(_ cc: String) -> String {
    guard cc.count == 2 else { return "🌐" }
    return cc.uppercased().unicodeScalars.compactMap { UnicodeScalar(127397 + $0.value) }.map(String.init).joined()
}
