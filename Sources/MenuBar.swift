import AppKit
import Foundation

// The menu bar icon. It only reads and steers the core through its local API; the core itself runs as a
// LaunchDaemon and keeps working when this icon is closed.

final class MenuBar: NSObject, NSMenuDelegate {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    let menu = NSMenu()
    let queue = DispatchQueue(label: "lightvpn.poll")
    var settings: Settings = (try? Settings.load()) ?? .default
    var status = Status()
    var guardState = GuardState()
    var exit: (country: String, ip: String)?
    var exitNode: String?          // the node `exit` was measured through
    var exitAt = Date.distantPast
    var busy = false
    /// LIGHTVPN_SCREENSHOT=1 (for the README's pictures): providers show as Primary/Backup, the exit IP is masked and
    /// the menu opens by itself once the exit country is known.
    let screenshotMode = ProcessInfo.processInfo.environment["LIGHTVPN_SCREENSHOT"] != nil
    var screenshotOpened = false

    override init() {
        super.init()
        menu.delegate = self
        item.menu = menu
        draw()
        refresh()
        Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in self?.refresh() }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.exitAt = .distantPast
            self?.refresh()
        }
    }

    func refresh() {
        guard !busy else { return }
        busy = true
        queue.async { [self] in
            let s = (try? Settings.load()) ?? settings
            let gs = GuardState.read()
            var st = readStatus(s)
            // subscriptions changed which countries exist: rebuild the ladder
            if st.running, !st.loadedRungs.isEmpty, st.loadedRungs != rungs(s) {
                if (try? writeConfig(s)) != nil, (try? API(settings: s).reload()) != nil { st = readStatus(s) }
            }
            var ex = exit, exNode = exitNode, exAt = exitAt
            let healthy = st.running && (st.delay ?? 1) > 0
            let stale = Date().timeIntervalSince(exAt) > (healthy ? 300 : 30)
            if st.running && (stale || st.node != exNode) {
                ex = exitCountry()
                exNode = st.node
                exAt = Date()
            }
            DispatchQueue.main.async { [self] in
                settings = s
                status = st
                guardState = gs
                exit = ex
                exitNode = exNode
                exitAt = exAt
                busy = false
                draw()
                if screenshotMode, !screenshotOpened, exit != nil {
                    screenshotOpened = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [self] in item.button?.performClick(nil) }
                }
            }
        }
    }

    enum Look { case ok, paused, trouble, leak, off }

    var look: Look {
        if !settings.isOn || guardState.off { return .off }
        if !status.running { return guardState.fresh ? .trouble : .off }   // core and guard both stopped: switched off
        if status.mode == "direct" { return .paused }
        if let e = exit, e.country == settings.homeCountryCode { return .leak }
        if let d = status.delay, d == 0 { return .trouble }
        return .ok
    }

    func draw() {
        guard let b = item.button else { return }
        let (symbol, title, tint): (String, String, NSColor?) = {
            switch look {
            case .ok: return ("lock.shield.fill", exit.map { flag($0.country) } ?? "", nil)
            case .paused: return ("pause.circle", L("no VPN", "без VPN"), .systemOrange)
            case .leak: return ("exclamationmark.shield.fill", settings.homeCountryCode, .systemRed)
            case .trouble: return ("exclamationmark.triangle.fill", status.running ? L("no connection", "нет связи") : L("core down", "ядро не отвечает"), .systemRed)
            case .off: return ("shield.slash", "", nil)
            }
        }()
        let img = NSImage(systemSymbolName: symbol, accessibilityDescription: "LightVPN")
        img?.isTemplate = true
        b.image = img
        b.imagePosition = .imageLeading
        b.contentTintColor = tint
        b.title = title.isEmpty ? "" : " " + title
        b.toolTip = headline
    }

    var headline: String {
        if look == .off { return L("LightVPN is off: the Mac goes out directly, another VPN can be used", "LightVPN выключен: Mac ходит напрямую, можно включить другой VPN") }
        if !status.running { return L("The VPN core does not answer", "Ядро VPN не отвечает") }
        let ms = status.delay.map { $0 > 0 ? "\($0) \(L("ms", "мс"))" : L("no answer", "не отвечает") } ?? L("checking", "проверяется")
        let country = exit.map { "\(flag($0.country)) \(countryName($0.country))" } ?? L("exit country ?", "страна выхода ?")
        return "\(country) · \(ms)"
    }

    /// Provider names as the screenshots show them.
    func anon(_ s: String) -> String {
        guard screenshotMode else { return s }
        var out = s
        for (i, p) in settings.providers.enumerated() {
            out = out.replacingOccurrences(of: p.name, with: i == 0 ? "Primary" : i == 1 ? "Backup" : "Backup \(i)")
        }
        return out
    }

    // MARK: menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        func info(_ t: String) { let i = NSMenuItem(title: t, action: nil, keyEquivalent: ""); i.isEnabled = false; menu.addItem(i) }
        func act(_ t: String, _ sel: Selector, _ obj: Any? = nil, on: Bool = false) -> NSMenuItem {
            let i = NSMenuItem(title: t, action: sel, keyEquivalent: "")
            i.target = self
            i.representedObject = obj
            i.state = on ? .on : .off
            return i
        }

        if look == .off {
            info(headline)
            menu.addItem(.separator())
            menu.addItem(act(L("Turn LightVPN on", "Включить LightVPN"), #selector(turnOn)))
            menu.addItem(.separator())
            menu.addItem(act(L("Add provider…", "Добавить провайдера…"), #selector(addProvider)))
            menu.addItem(act(L("Set up Android (QR code)…", "Настроить Android (QR-код)…"), #selector(exportAndroid)))
            menu.addItem(act(L("Open settings", "Открыть настройки"), #selector(openSettings)))
            menu.addItem(.separator())
            menu.addItem(act(L("Quit LightVPN", "Выйти из LightVPN"), #selector(quitAll)))
            menu.addItem(act(L("Uninstall LightVPN…", "Удалить LightVPN…"), #selector(uninstall)))
            return
        }
        if look == .paused { info(L("⚠️ Paused: traffic goes without the VPN", "⚠️ Пауза: трафик идёт без VPN")) }
        if look == .leak { info(L("⚠️ The Internet sees \(countryName(settings.homeCountryCode)): the VPN is not used", "⚠️ Интернет видит \(countryName(settings.homeCountryCode)): VPN не используется")) }
        info(headline)
        if guardState.fresh {
            info(guardState.killSwitch ? L("🔒 No Internet without the VPN (kill switch)", "🔒 Без VPN интернет закрыт (kill switch)") : L("🔓 Kill switch off", "🔓 Kill switch выключен"))
            if !guardState.note.isEmpty { info(L("Guard: ", "Сторож: ") + localizedNote(guardState.note)) }
        } else {
            info(L("⚠️ The guard is not running: without the VPN traffic may go out directly", "⚠️ Сторож не запущен: без VPN трафик может уйти напрямую"))
        }
        if status.running {
            let node = screenshotMode ? exit.map { countryName($0.country) } ?? "?" : (status.node ?? "?").components(separatedBy: " · ").last ?? ""
            info("\(anon(status.rung ?? "?")) → \(node)")
            if let e = exit { info(L("Exit IP: ", "IP выхода: ") + (screenshotMode ? "•••.•••.•••.•••" : e.ip)) }
        } else if let e = status.error {
            info(String(e.prefix(80)))
        }
        menu.addItem(.separator())

        if status.running {
            menu.addItem(act(L("Auto (by priority)", "Авто (по приоритету)"), #selector(pick(_:)), "Auto", on: settings.pinned == nil))
            let pin = NSMenuItem(title: L("Pin", "Закрепить"), action: nil, keyEquivalent: "")
            let sub = NSMenu()
            for r in status.rungs where !r.empty {
                let d = r.delay.map { $0 > 0 ? "\($0) \(L("ms", "мс"))" : "✕" } ?? "…"
                sub.addItem(act("\(anon(r.name))   \(d)", #selector(pick(_:)), r.name, on: settings.pinned == r.name))
            }
            pin.submenu = sub
            menu.addItem(pin)
            menu.addItem(.separator())
            menu.addItem(act(L("Check now", "Проверить сейчас"), #selector(checkNow)))
            menu.addItem(act(L("Update subscriptions", "Обновить подписки"), #selector(updateSubs)))
            menu.addItem(status.mode == "direct" ? act(L("Resume VPN", "Включить VPN"), #selector(resume)) : act(L("Pause (no VPN)", "Пауза (без VPN)"), #selector(pause)))
            menu.addItem(.separator())
        }
        menu.addItem(act(L("Kill switch: no Internet without the VPN", "Kill switch: без VPN интернет закрыт"), #selector(toggleKillSwitch), on: settings.killSwitchEnabled))
        menu.addItem(act("\(flag(settings.homeCountryCode)) \(countryName(settings.homeCountryCode)): " + L("its sites and apps go direct", "сайты и приложения напрямую"), #selector(toggleSplit), on: settings.splitEnabled))
        menu.addItem(act(L("Add provider…", "Добавить провайдера…"), #selector(addProvider)))
        menu.addItem(act(L("Set up Android (QR code)…", "Настроить Android (QR-код)…"), #selector(exportAndroid)))
        menu.addItem(act(L("Open settings", "Открыть настройки"), #selector(openSettings)))
        menu.addItem(act(L("Apply settings", "Применить настройки"), #selector(applySettings)))
        menu.addItem(.separator())
        menu.addItem(act(L("Turn LightVPN off", "Выключить LightVPN"), #selector(turnOff)))
        menu.addItem(act(L("Quit LightVPN (turn off and close)", "Выйти из LightVPN (выключить и закрыть)"), #selector(quitAll)))
        menu.addItem(act(L("Uninstall LightVPN…", "Удалить LightVPN…"), #selector(uninstall)))
    }

    func background(_ work: @escaping () throws -> Void) {
        queue.async { [self] in
            var err: Error?
            do { try work() } catch { err = error }
            DispatchQueue.main.async { [self] in
                if let err { alert(L("Failed", "Не получилось"), "\(err)") }
                exitAt = .distantPast
                refresh()
            }
        }
    }

    var api: API { API(settings: settings) }

    @objc func pick(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? String else { return }
        var s = settings
        s.pinned = name == "Auto" ? nil : name
        background { [self] in try s.save(); try api.select("VPN", name); api.flushFakeIP() }
    }
    @objc func checkNow() {
        background { [self] in
            for p in settings.providers where p.isEnabled { try? api.checkProvider(p.name) }
            _ = try? api.groupDelay("Auto", url: settings.checkURL)
        }
    }
    @objc func updateSubs() {
        background { [self] in
            for p in settings.providers where p.isEnabled {
                do { try api.updateProvider(p.name) } catch { try fetchSubscription(p) }
            }
            try writeConfig(settings)
            try api.reload()
        }
    }
    @objc func pause() {
        guard confirm(L("Let traffic go without the VPN?", "Пустить трафик без VPN?"), L("Everything goes out directly, from your real address. Back: “Resume VPN”.", "Всё пойдёт напрямую, с вашего настоящего адреса. Вернуть: «Включить VPN».")) else { return }
        background { [self] in try api.setMode("direct") }
    }
    @objc func resume() { background { [self] in try api.setMode("rule") } }

    @objc func toggleKillSwitch() {
        var s = settings
        s.killSwitch = !s.killSwitchEnabled
        if s.killSwitchEnabled == false,
           !confirm(L("Turn the kill switch off?", "Выключить kill switch?"), L("If the VPN fails, traffic will go out directly, from your real address.", "Если VPN упадёт, трафик пойдёт в интернет напрямую, с вашего настоящего адреса.")) { return }
        background { try s.save() }
    }

    @objc func toggleSplit() {
        var s = settings
        var sp = s.split ?? Split()
        sp.enabled = !s.splitEnabled
        s.split = sp
        background { try s.save(); try writeConfig(s); try API(settings: s).reload() }
    }

    /// The Android profile over the local network: a QR code with a one-off link, alive while the window is open.
    @objc func exportAndroid() {
        let s = settings
        queue.async { [self] in
            let made = Result(catching: { () throws -> ProfileServer in
                guard !s.providers.filter(\.isEnabled).isEmpty else { throw LVError(L("No providers yet", "Провайдеров пока нет")) }
                guard let host = lanAddress() else { throw LVError(L("No local network (Wi-Fi or Ethernet)", "Нет локальной сети (Wi-Fi или Ethernet)")) }
                return try ProfileServer(body: androidProfile(s), host: host)
            })
            DispatchQueue.main.async { [self] in
                guard case .success(let srv) = made else {
                    if case .failure(let e) = made { alert(L("Failed", "Не получилось"), "\(e)") }
                    return
                }
                NSApp.activate(ignoringOtherApps: true)
                let a = NSAlert()
                a.messageText = L("Set up Android", "Настройка Android")
                a.informativeText = L("""
                    With the phone on the same network and the LightVPN app installed, scan the code with the camera: \
                    LightVPN opens, tap Save. Another client (Clash Meta for Android, FlClash): add the link below as a URL \
                    profile. Then turn on Always-on VPN and Block connections without VPN in Android's VPN settings.

                    The link works while this window is open. It carries your subscription links: do not post it anywhere.
                    """, """
                    Телефон в той же сети, на нём стоит LightVPN: отсканируйте код камерой, откроется LightVPN, нажмите \
                    «Сохранить». Другой клиент (Clash Meta for Android, FlClash): добавьте ссылку ниже как профиль по URL. \
                    Потом в настройках VPN Android включите «Постоянный VPN» и «Блокировать соединения без VPN».

                    Ссылка работает, пока открыто это окно. В ней ваши подписки: никуда её не публикуйте.
                    """)
                let image = NSImageView(image: qrNSImage(srv.appLink) ?? NSImage())
                image.frame = NSRect(x: 20, y: 44, width: 260, height: 260)
                let link = NSTextField(wrappingLabelWithString: srv.url)
                link.isSelectable = true
                link.font = .monospacedSystemFont(ofSize: 10, weight: .regular)
                link.frame = NSRect(x: 0, y: 0, width: 300, height: 40)
                let box = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 304))
                box.addSubview(image); box.addSubview(link)
                a.accessoryView = box
                a.addButton(withTitle: L("Done", "Готово"))
                a.runModal()
                srv.stop()
            }
        }
    }

    /// Always a text editor: the default app for .json may be anything (VPN clients register themselves for it).
    @objc func openSettings() {
        let textEdit = URL(fileURLWithPath: "/System/Applications/TextEdit.app")
        NSWorkspace.shared.open([Paths.settings], withApplicationAt: textEdit, configuration: NSWorkspace.OpenConfiguration())
    }

    @objc func applySettings() {
        background {
            let s = try Settings.load()
            try writeConfig(s)
            try API(settings: s).reload()
        }
    }

    @objc func addProvider() {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = L("New provider", "Новый провайдер")
        a.informativeText = L("Subscription link (https://…). It goes last in the backup order.", "Ссылка на подписку (https://…). Он встанет последним в очереди резервов.")
        let name = NSTextField(frame: NSRect(x: 0, y: 56, width: 320, height: 24)); name.placeholderString = L("Name, e.g. Backup", "Название, например Резерв")
        let url = NSTextField(frame: NSRect(x: 0, y: 28, width: 320, height: 24)); url.placeholderString = "https://…/sub/…"
        let direct = NSButton(checkboxWithTitle: L("Download the subscription without the VPN", "Скачивать подписку без VPN"), target: nil, action: nil); direct.frame = NSRect(x: 0, y: 0, width: 320, height: 22)
        let box = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 82))
        [name, url, direct].forEach(box.addSubview)
        a.accessoryView = box
        a.addButton(withTitle: L("Add", "Добавить"))
        a.addButton(withTitle: L("Cancel", "Отмена"))
        a.window.initialFirstResponder = name
        guard a.runModal() == .alertFirstButtonReturn else { return }
        let n = name.stringValue.trimmingCharacters(in: .whitespaces), u = url.stringValue.trimmingCharacters(in: .whitespaces)
        guard !n.isEmpty, u.hasPrefix("http") else { alert(L("Not added", "Не добавлено"), L("A name and an https://… link are needed", "Нужны название и ссылка https://…")); return }
        let viaDirect = direct.state == .on
        background {
            var s = (try? Settings.load()) ?? .default
            s.providers.removeAll { $0.name == n }
            var p = Provider(name: n, url: u)
            if viaDirect { p.fetch = "direct" }
            s.providers.append(p)
            try s.save()
            try writeConfig(s)
            try API(settings: s).reload()
        }
    }


    /// Runs one of the scripts install.sh put in /usr/local/lightvpn as root; macOS asks for the administrator password.
    /// Returns false when the user cancelled the password dialog.
    @discardableResult
    func asAdmin(_ script: String, _ args: String = "") -> Bool {
        let path = "/usr/local/lightvpn/" + script
        guard FileManager.default.isExecutableFile(atPath: path) else {
            alert(L("Failed", "Не получилось"), L("\(path) is missing: update LightVPN with sudo scripts/install.sh", "Нет \(path): обновите LightVPN командой sudo scripts/install.sh"))
            return false
        }
        var err: NSDictionary?
        NSAppleScript(source: "do shell script \"SUDO_USER=\(NSUserName()) \(path) \(args)\" with administrator privileges")?.executeAndReturnError(&err)
        if let err {
            if (err[NSAppleScript.errorNumber] as? Int) == -128 { return false }   // cancelled
            alert(L("Failed", "Не получилось"), "\(err[NSAppleScript.errorMessage] ?? err)")
            return false
        }
        exitAt = .distantPast
        refresh()
        return true
    }

    /// On/off is a setting the guard (root) applies within 5 s, so no password. Without a running guard (stopped by
    /// scripts/deactivate.sh) only root can start or stop the services: then macOS asks for the administrator password.
    @discardableResult
    func setOn(_ on: Bool) -> Bool {
        var s = (try? Settings.load()) ?? settings
        s.enabled = on
        do { try s.save() } catch { alert(L("Failed", "Не получилось"), "\(error)"); return false }
        settings = s
        if !guardState.fresh, !asAdmin(on ? "activate.sh" : "deactivate.sh") {
            s.enabled = !on; try? s.save(); settings = s     // password dialog cancelled
            return false
        }
        exitAt = .distantPast
        draw()
        refresh()
        return true
    }

    @objc func turnOff() {
        guard confirm(L("Turn LightVPN off?", "Выключить LightVPN?"),
                      L("The tunnel, the kill switch and the DNS catching stop: traffic goes out directly, from your real address, and another VPN can be used. LightVPN stays off after a restart; on again from this menu.",
                        "Туннель, kill switch и перехват DNS остановятся: трафик пойдёт напрямую, с вашего настоящего адреса, и можно включить другой VPN. После перезагрузки LightVPN останется выключенным; включить снова — из этого меню.")) else { return }
        setOn(false)
    }

    @objc func turnOn() { setOn(true) }

    /// Off, and the icon closes and stops starting at login. Opening LightVPN from Applications brings the icon back.
    @objc func quitAll() {
        if settings.isOn {
            guard confirm(L("Quit LightVPN?", "Выйти из LightVPN?"),
                          L("LightVPN turns off and the icon closes; it will not start at login. To bring it back, open LightVPN from Applications or Launchpad.",
                            "LightVPN выключится, значок закроется и не будет запускаться при входе. Вернуть — откройте LightVPN из Программ или Launchpad.")) else { return }
            guard setOn(false) else { return }
        }
        run("/bin/launchctl", ["disable", "gui/\(getuid())/com.lightvpn.menubar"])
        NSApp.terminate(nil)     // exit 0: KeepAlive does not bring it back
    }

    @objc func uninstall() {
        guard confirm(L("Uninstall LightVPN?", "Удалить LightVPN?"),
                      L("The services, the app and the kill switch are removed and the DNS goes back to the network. Your settings (the subscriptions) stay in ~/Library/Application Support/LightVPN.",
                        "Службы, приложение и kill switch удалятся, DNS вернётся к настройкам сети. Настройки (подписки) останутся в ~/Library/Application Support/LightVPN.")) else { return }
        asAdmin("uninstall.sh")
    }

    func alert(_ title: String, _ text: String) {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert(); a.messageText = title; a.informativeText = text; a.runModal()
    }

    func confirm(_ title: String, _ text: String) -> Bool {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert(); a.messageText = title; a.informativeText = text
        a.addButton(withTitle: L("Yes", "Да")); a.addButton(withTitle: L("Cancel", "Отмена"))
        return a.runModal() == .alertFirstButtonReturn
    }
}

var menuBar: MenuBar?

/// Opened from Finder or Launchpad rather than by launchd: hand the icon to the LaunchAgent (so it starts at login
/// again after "Quit") and let this copy go. False when there is no agent to hand it to.
func handOffToLaunchd() -> Bool {
    guard ProcessInfo.processInfo.environment["XPC_SERVICE_NAME"] != "com.lightvpn.menubar" else { return false }
    let plist = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents/com.lightvpn.menubar.plist").path
    guard FileManager.default.fileExists(atPath: plist) else { return false }
    let job = "gui/\(getuid())/com.lightvpn.menubar"
    run("/bin/launchctl", ["enable", job])
    if run("/bin/launchctl", ["print", job]).code != 0 { run("/bin/launchctl", ["bootstrap", "gui/\(getuid())", plist]) }
    else { run("/bin/launchctl", ["kickstart", job]) }
    return run("/bin/launchctl", ["print", job]).code == 0
}

func runMenuBar(handOff: Bool = false) -> Never {
    if handOff, handOffToLaunchd() { exit(0) }
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    menuBar = MenuBar()
    app.run()
    exit(0)
}
