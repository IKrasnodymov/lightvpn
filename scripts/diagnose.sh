#!/bin/zsh
# What state LightVPN is in, for a bug report:   scripts/diagnose.sh   (no sudo; prints no subscription links)
# Paste the output; it shows the Mac, the services, the routes, DNS, other VPNs and proxies, and test connections.
H="$HOME/Library/Application Support/LightVPN"
sec() { print "\n== $1"; }

sec "Mac"
sw_vers -productVersion; uname -m
sec "app and core"
ls -ld /Applications/LightVPN.app /usr/local/lightvpn/* 2>&1 | awk '{print $1, $3, $NF}'
file /Applications/LightVPN.app/Contents/MacOS/lightvpn 2>&1 | sed 's/.*: //'
/usr/local/lightvpn/mihomo -v 2>&1 | head -1
sec "services"
for j in system/com.lightvpn.core system/com.lightvpn.guard gui/$(id -u)/com.lightvpn.menubar; do
  print -n "$j: "; launchctl print $j 2>/dev/null | awk '/^\tstate =|^\tpid =|last exit code/ {printf "%s  ", $0}' | tr -s '\t ' ' '; print
done
sec "lightvpn status"
/usr/local/bin/lightvpn status 2>&1 | head -20
sec "settings (no links)"
/usr/bin/python3 - "$H/settings.json" <<'EOF' 2>&1
import json, sys
d = json.load(open(sys.argv[1]))
print("providers:", [(p["name"], p.get("fetch", "vpn"), p.get("enabled", True)) for p in d.get("providers", [])])
print("tiers:", [t["name"] for t in d.get("tiers", [])], "killSwitch:", d.get("killSwitch"), "split:", (d.get("split") or {}).get("enabled"),
      "pinned:", d.get("pinned"), "home:", d.get("homeCountry"))
EOF
ls -la "$H/providers" 2>&1 | tail -n +2 | awk '{print $5, $NF}'
sec "guard.log (last 15)"
tail -15 /Library/Logs/LightVPN/guard.log 2>&1
sec "core.log errors (last 10)"
grep -E "level=(error|fatal)|panic" /Library/Logs/LightVPN/core.log 2>/dev/null | tail -10 | sed -E 's#[a-z0-9+]+://[^ "\\]*#<link>#g'
sec "routes"
netstat -rn -f inet | grep -E "^default|^0/1|^128.0/1|^198.18" | head
netstat -rn -f inet6 | grep -E "^default|^::/1|^8000::/1" | head
ifconfig | awk '/^[a-z]/ {i=$1} /inet6 [23]/ {print i, $2}' | head -5
sec "DNS"
scutil --dns | awk '/^resolver #1/,/^$/' | grep -E "nameserver|if_index" | head -6
for s in ${(f)"$(networksetup -listallnetworkservices | tail -n +2 | grep -v '^\*')"}; do print "$s: $(networksetup -getdnsservers "$s" | tr '\n' ' ')"; done
sec "other VPNs and proxies"
scutil --nc list | grep -E "Connected|Connecting" || print "no other VPN connected"
scutil --proxy | grep -E "Enable : 1|Proxy :|Port :" || print "no system proxy"
pgrep -lf -i "v2box|happ|hiddify|clash|sing-box|xray|v2ray|amnezia|outline|nekoray|streisand|foxray|shadowrocket" | grep -v lightvpn | head
sec "connections"
t() { print -n "$1: "; curl -s -o /dev/null -m 8 -w "%{http_code} %{time_total}s" "${@:2}" 2>&1; print; }
t "google (v4)" -4 https://www.google.com/generate_204
t "telegram web" https://web.telegram.org
t "telegram api" https://api.telegram.org
print "IPv6 to Telegram goes via: $(route -n get -inet6 2001:67c:4e8::1 2>&1 | awk '/interface:/ {print $2}' | grep . || print 'no route')  (utun = the tunnel, en* = past it)"
print "IPv4 to Telegram goes via: $(route -n get 149.154.167.50 2>&1 | awk '/interface:/ {print $2}')"
t "youtube" https://www.youtube.com
print -n "exit: "; curl -s -m 8 https://www.cloudflare.com/cdn-cgi/trace | grep -E "^(loc|warp)=" | tr '\n' ' '; print
