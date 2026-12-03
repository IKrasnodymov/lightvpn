# LightVPN

[Русская версия](README.ru.md)

A light, always-on VPN for macOS. The core is [mihomo](https://github.com/MetaCubeX/mihomo) (one binary, ~60 MB RAM).
It runs as a system service and routes all of the Mac's traffic, Docker/Colima VMs included, through a TUN.
A root guard keeps the core alive and can hold a kill switch. A menu bar icon (~14 MB) shows that the VPN works and
which country you exit through. There is no window and no app to keep open.

It was built to replace a GUI client that kept dropping. The goals: never run without the VPN, fail over between
providers by itself, and survive a full disk or a memory squeeze.

<p align="center"><img src="docs/menu-en.png" width="363" alt="The LightVPN menu"></p>

## Server selection

`settings.json` (in `~/Library/Application Support/LightVPN/`, mode 0600) keeps the provider subscriptions in order
and a ladder of countries (`tiers`). Each provider gets one rung per tier, plus a final `any` rung. For example:

```
Primary · Romania  →  Primary · near  →  Primary · any  →  Backup · Romania  →  Backup · near  →  Backup · any
```

- Put the primary provider's exit country first, so your accounts keep seeing one country.
- `near` holds the countries close to it.
- Inside a rung the fastest live node wins, because pings change all the time.
- Rungs where a provider has no nodes are not created.

The subscriptions are standard links (base64 or plain `vless://…` lists, or Clash YAML), refreshed hourly.

**The primary rung is sticky.** Unless a rung is pinned, the guard points the traffic straight at the first rung and
checks it every 10 s.
- After 3 failed checks in a row (~30 s), the traffic goes to the **Auto** group. Auto walks the backup rungs top
  down and takes the first live one.
- After 3 good checks in a row, the traffic comes back to the first rung.
- A single refused connection on the primary's entry server does not throw the traffic to another provider and
  country.

To pin a rung, use the menu's **Pin** or `lightvpn use "Backup · near"`. The pin is stored in `settings.json`
(`pinned`), so it survives core restarts. To go back to automatic order, use **Auto** or `lightvpn use auto`.

Exit countries in `exclude` are never used. The defaults are Russia, Hong Kong, China, Belarus and Iran, which many
services (OpenAI, Anthropic, …) refuse, plus special-purpose nodes. On every REALITY node the client offers the
post-quantum X25519MLKEM768 key share, as Chrome does; newer Xray servers expect it. The protocols are whatever mihomo
speaks, including VLESS + REALITY with Vision or XHTTP.

## Split routing

Off by default: everything goes through the VPN. With **split routing** on (the menu item with your country's flag, or
`lightvpn split on`), your home country's traffic goes out directly, from your real address, and the rest through the
VPN. That helps with local banks, government sites, delivery and taxi services that refuse foreign addresses, and they
load faster. "Home" is `homeCountry` in settings.json (default `RU`). What goes direct:

- its top-level domains: `.ru`, `.su` and `.рф` for Russia, the country code elsewhere;
- its sites on other domains (`vk.com`, `yandex.net`, `ozon.com`, …), from the
  [meta-rules-dat](https://github.com/MetaCubeX/meta-rules-dat) list `geosite:category-<cc>` (not every country has one);
- connections to its IP addresses (`geoip:<cc>`; only connections made to an address, so names are not looked up);
- the apps you list. `split.apps` holds app bundle names: `"Yandex"` matches every process inside `Yandex.app`,
  helpers included.

```json
"split": { "enabled": true, "apps": ["Yandex"], "domains": ["example.com"], "vpn": ["example.ru"] }
```

`domains` adds more direct domains. `vpn` lists domains that always go through the VPN, even when the lists above
say direct. Direct names resolve through Yandex DNS (for Russia), so sites get their local servers. Direct traffic
leaves from the core, so the kill switch lets it out. The lists are downloaded by `lightvpn gen`, then refreshed by
the core daily.

A site that goes direct sees your real address, and your ISP sees which site it is. An app excluded this way can
still see that a VPN is on.

## Android

The phone runs [LightVPN for Android](https://github.com/IKrasnodymov/lightvpn-android), a fork of
[Clash Meta for Android](https://github.com/MetaCubeX/ClashMetaForAndroid) on the same mihomo core. The Mac exports a
profile with the same providers, country ladder, exclusions and split routing.

1. Install the APK from the [releases](https://github.com/IKrasnodymov/lightvpn-android/releases) (arm64).
2. On the Mac: menu → **Set up Android (QR code)…**, or `lightvpn export android --qr` in a terminal. It serves the
   profile on the local network at a one-off link and shows a QR code with a `lightvpn://` link.
3. With the phone on the same Wi-Fi, scan the code with the camera. LightVPN opens with the profile: tap Save, then
   start the VPN.
4. In Android's settings → Network → VPN → LightVPN, turn on **Always-on VPN** and **Block connections without VPN**.
   That is Android's own kill switch.

The link lives while the window is open, or 10 minutes in the terminal. It is plain HTTP on the local network with a
random 128-bit path, and the profile inside holds your subscription links, so do not post it anywhere. To get a file
instead, run `lightvpn export android [FILE]` (mode 0600) and copy it by cable.

On the phone:
- **The primary rung is sticky**, as on the Mac: the app moves the traffic to Auto after 3 failed checks in a row
  (~45 s) and brings it back after 3 good ones. It checks every 15 s while the screen is on.
- **Apps outside the VPN**: a card on the main screen lists the installed apps; a ticked one goes around the VPN
  entirely (Android routes it). **Add Russian apps** in its menu ticks the installed banks, government services,
  marketplaces, taxis and carriers. An excluded app can still see that a VPN is on.
- Split routing's `split.androidApps` (package names) also works: those apps go through the client but leave directly.
- Node checks are sparser and lazy (every 5 min, Auto every 2 min), to save the battery.

Other clients take the same profile: `lightvpn export android --qr --cmfa` shows a plain link for Clash Meta for
Android (Profiles → + → URL) or FlClash. They have no sticky primary.

## Resilience: the guard and the kill switch

The `com.lightvpn.guard` service (root, `lightvpn guard`) runs every 5 s. It:

- **Holds the kill switch.** These are pf rules in the anchor `com.apple/lightvpn`. On physical interfaces, only
  root processes (the core, Tailscale), the local network, DHCP and link-local traffic may go out. Everything else
  goes only through the tunnel. If the core dies or the routes vanish, apps and VMs get no Internet instead of your
  real address. Inbound connections and their replies are untouched (ssh, Tailscale Serve/Funnel).
- **Keeps the traffic on the primary provider**, as described above.
- **Restarts the core** if:
  - it does not answer for 20 s;
  - the route bypasses its tunnel (with no network at all it leaves the core alone);
  - no node carries traffic for several minutes. Before restarting, it checks the nodes and refreshes the
    subscriptions, then backs off up to 10 min.
- **Keeps `config.good.yaml`**, the last config that carried traffic. If `config.yaml` is broken, the core starts
  from it.

launchd restarts both services (KeepAlive).

To turn the kill switch on or off, use the menu item or `lightvpn killswitch on|off`. The guard applies it within 5 s.
In testing, with the core killed there was no Internet at all for 11 s (no leak), then launchd brought the core back.

**The guard tests itself.** When the rules first go on, it checks three things:
- the core and Tailscale still get out;
- an ordinary program (user `nobody`) gets out through the tunnel;
- that program does not get out directly.

If the rules cut off the core or the tunnel, the guard removes them for 10 min and writes `SELF-TEST FAILED` to
`guard.log`.

To remove the rules in an emergency:

```
sudo launchctl bootout system/com.lightvpn.guard; sudo /usr/local/lightvpn/killswitch-off.sh
```

To experiment with the rules, use `sudo scripts/test-killswitch.sh`. A launchd timer removes them unless you confirm
with `touch /tmp/lightvpn-pf-ok`.

## The icon

- 🛡 and the exit country's flag: all good. Cloudflare measures the country through the tunnel.
- ⚠️ red "no connection" or "core down": no node answers, or the core is not running.
- 🛡! red with a country code: the Internet sees your home country (`homeCountry`, default `RU`), so the VPN is not
  used.
- ⏸ orange "no VPN": paused.

The menu has Auto, Pin a rung, Check now, Update subscriptions, Pause, the kill switch, split routing, Add provider, Set up Android,
Open/Apply settings, Turn off/on, Quit and Uninstall. The menu follows the system language (English or Russian). For the pictures above, run the icon with
`LIGHTVPN_SCREENSHOT=1`: providers show as Primary/Backup and the exit IP is masked.

## CLI

```
lightvpn status                    where the traffic goes, rung delays, exit country, kill switch
lightvpn add NAME URL [--direct] [--at N]   new provider (--direct: fetch its subscription without the VPN)
lightvpn remove NAME | move NAME N
lightvpn use auto | "Backup · near"         automatic (sticky primary) or pin a rung
lightvpn off | on                           switch LightVPN off (another VPN can run) / on; stays across restarts
lightvpn pause | resume | update | check | gen
lightvpn killswitch on | off
lightvpn split on | off                     home country direct, the rest through the VPN
lightvpn export android [FILE] | --qr [--cmfa]   the profile for LightVPN for Android (or CMFA / FlClash)
```

To change the country order, edit `tiers` in settings.json, then run `lightvpn gen` (or use **Apply settings** in
the menu).

## Install

The build needs only the Command Line Tools (macOS 13+, Apple silicon).

```
scripts/fetch-mihomo.sh          # the core into vendor/ (pinned version, sha256 checked)
scripts/build.sh                 # build/LightVPN.app
sudo scripts/install.sh          # services, icon, /usr/local/bin/lightvpn (updates the same way)
lightvpn add Primary https://… --direct; lightvpn add Backup https://…
sudo scripts/activate.sh         # on: other VPNs disconnect (Tailscale stays), the core and the guard start
sudo scripts/deactivate.sh       # off: core and guard stop, DNS restored, the disconnected VPNs reconnect
```

### Off, quit, uninstall

The menu has three ways out:

- **Turn LightVPN off** (or `lightvpn off`): the tunnel, the kill switch and the DNS catching stop, and the network
  gets its own DNS back. The Mac goes out directly, and another VPN app can run. LightVPN stays off after a restart.
  **Turn LightVPN on** (or `lightvpn on`) brings it back. The guard applies either within 5 s, so no password is
  needed; it stays running, idle.
- **Quit LightVPN**: off, and the icon closes and no longer starts at login. Open LightVPN from Applications or
  Launchpad to get the icon back.
- **Uninstall LightVPN…** (administrator password): removes the services, the app and the kill switch, and restores
  the DNS. Dragging the app to the Trash does not do it: the core and the guard are system services. The settings
  (subscriptions) stay; `sudo scripts/uninstall.sh --purge` deletes them too.

From a terminal, `sudo scripts/deactivate.sh` also stops the guard; `sudo scripts/activate.sh` starts everything again.

### Where things are

- `/usr/local/lightvpn/`: mihomo, the guard binary and the helper scripts. `core-run.sh` sets the system DNS to
  1.1.1.1 where none is set, and the tunnel catches it.
- `/Library/LaunchDaemons/com.lightvpn.{core,guard}.plist`: root, KeepAlive.
- `~/Library/LaunchAgents/com.lightvpn.menubar.plist`: the icon.
- Logs: `/Library/Logs/LightVPN/core.log` and `guard.log`, rotated by newsyslog (1 MB × 2, so they never fill the
  disk).

Tailscale (100.64/10), the local network and `*.ts.net` bypass the tunnel. IPv6 goes into the tunnel too (except local
and Tailscale addresses), so apps that dial IPv6 themselves, like Telegram, cannot slip past the VPN; the DNS answers
with IPv4 addresses only.

### Something does not work

Run `scripts/diagnose.sh` (no sudo). It prints the services, routes, DNS, other VPNs and system proxies, and test
connections, without the subscription links.

## License

MIT, see [LICENSE](LICENSE). mihomo is GPL-3.0. It is downloaded by `fetch-mihomo.sh` and is not part of this
repository.
