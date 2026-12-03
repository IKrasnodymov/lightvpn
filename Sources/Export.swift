import AppKit
import CoreImage
import Network

// The Android profile: the same providers, country ladder, exclusions and split routing as this Mac, as a mihomo
// config for LightVPN for Android (a Clash Meta for Android fork), CMFA or FlClash. The phone's client brings its own
// VPN and kill switch (Android's "Always-on VPN" + "Block connections without VPN"). LightVPN for Android keeps the
// primary rung sticky itself; the other clients do not.
// The profile holds the subscription links: it goes to the phone over the local network, never through a cloud.

func androidProfile(_ s: Settings) -> Data {
    fetchSplitLists(s)
    return Data(generate(s, secret: "", for: .android).utf8)
}

func writeAndroidProfile(_ s: Settings, to url: URL) throws {
    try androidProfile(s).write(to: url, options: .atomic)
    chmod(url.path, 0o600)
}

/// The Mac's address on the local network (Wi-Fi or Ethernet), where the phone downloads from.
func lanAddress() -> String? {
    func isPrivate(_ ip: String) -> Bool {
        let o = ip.split(separator: ".").compactMap { Int($0) }
        guard o.count == 4 else { return false }
        return o[0] == 10 || (o[0] == 172 && (16...31).contains(o[1])) || (o[0] == 192 && o[1] == 168)
    }
    let found = interfaces().filter { $0.name.hasPrefix("en") && isPrivate($0.ip) }
    return (found.first { $0.name == "en0" } ?? found.first)?.ip
}

/// Serves one file on the local network at a random path (128-bit token) until stopped or the timeout.
/// Not one-shot: a QR scanner may open the link once to preview it before the browser or the client does.
final class ProfileServer {
    private(set) var url = ""
    /// The same link for the LightVPN Android app: the phone's camera opens the app, and it imports the profile.
    var appLink: String {
        "lightvpn://install-config?name=LightVPN&url=" + (url.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? url)
    }
    private let listener: NWListener
    private let body: Data
    private let path: String
    private let queue = DispatchQueue(label: "lightvpn.export")
    var onDownload: ((String) -> Void)?

    /// Starts listening; returns once the port is known.
    init(body: Data, host: String, timeout: TimeInterval = 600) throws {
        var bytes = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        path = "/" + bytes.map { String(format: "%02x", $0) }.joined() + "/lightvpn.yaml"
        self.body = body
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(host), port: .any)
        listener = try NWListener(using: params)
        let ready = DispatchSemaphore(value: 0)
        var failed: NWError?
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready: ready.signal()
            case .failed(let e): failed = e; ready.signal()
            default: break
            }
        }
        listener.newConnectionHandler = { [weak self] c in self?.serve(c) }
        listener.start(queue: queue)
        guard ready.wait(timeout: .now() + 5) == .success, failed == nil, let port = listener.port else {
            listener.cancel()
            throw LVError("cannot listen on \(host): \(failed.map { "\($0)" } ?? "timeout")")
        }
        url = "http://\(host):\(port.rawValue)\(path)"
        queue.asyncAfter(deadline: .now() + timeout) { [weak self] in self?.stop() }
    }

    func stop() { listener.cancel() }

    private func serve(_ c: NWConnection) {
        c.start(queue: queue)
        c.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] data, _, _, _ in
            guard let self else { c.cancel(); return }
            let request = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            let parts = request.split(separator: "\r\n").first?.split(separator: " ") ?? []
            let ok = parts.count >= 2 && (parts[0] == "GET" || parts[0] == "HEAD") && parts[1] == self.path
            var head = ok
                ? "HTTP/1.1 200 OK\r\nContent-Type: application/x-yaml\r\nContent-Disposition: attachment; filename=\"lightvpn.yaml\"\r\nContent-Length: \(self.body.count)\r\n"
                : "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\n"
            head += "Cache-Control: no-store\r\nConnection: close\r\n\r\n"
            var out = Data(head.utf8)
            if ok, parts[0] == "GET" { out.append(self.body) }
            c.send(content: out, completion: .contentProcessed { _ in c.cancel() })
            if ok, parts[0] == "GET", case .hostPort(let h, _) = c.endpoint { self.onDownload?("\(h)") }
        }
    }
}

// MARK: QR code

func qrImage(_ text: String) -> CIImage? {
    guard let f = CIFilter(name: "CIQRCodeGenerator") else { return nil }
    f.setValue(Data(text.utf8), forKey: "inputMessage")
    f.setValue("M", forKey: "inputCorrectionLevel")
    return f.outputImage
}

/// The code's modules, true = dark, with a quiet zone of two modules.
func qrModules(_ text: String) -> [[Bool]] {
    guard let img = qrImage(text), let cg = CIContext().createCGImage(img, from: img.extent) else { return [] }
    let w = cg.width, h = cg.height
    var px = [UInt8](repeating: 255, count: w * h)
    guard let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                              space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return [] }
    ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
    let pad = 2
    var rows = [[Bool]](repeating: [Bool](repeating: false, count: w + 2 * pad), count: h + 2 * pad)
    for y in 0..<h { for x in 0..<w { rows[y + pad][x + pad] = px[y * w + x] < 128 } }
    return rows
}

/// The code in a terminal: two modules per character cell, black on white whatever the terminal's colours are.
func qrTerminal(_ text: String) -> String {
    let m = qrModules(text)
    var out = ""
    for y in stride(from: 0, to: m.count, by: 2) {
        out += "\u{1B}[30;47m"
        for x in 0..<(m.first?.count ?? 0) {
            let top = m[y][x], bottom = y + 1 < m.count ? m[y + 1][x] : false
            out += top && bottom ? "█" : top ? "▀" : bottom ? "▄" : " "
        }
        out += "\u{1B}[0m\n"
    }
    return out
}

func qrNSImage(_ text: String, size: CGFloat = 260) -> NSImage? {
    guard let img = qrImage(text) else { return nil }
    let scaled = img.samplingNearest().transformed(by: CGAffineTransform(scaleX: size / img.extent.width, y: size / img.extent.height))
    guard let cg = CIContext().createCGImage(scaled, from: scaled.extent) else { return nil }
    return NSImage(cgImage: cg, size: NSSize(width: size, height: size))
}
