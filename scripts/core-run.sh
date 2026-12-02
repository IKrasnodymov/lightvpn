#!/bin/zsh
# Started by the LaunchDaemon com.lightvpn.core (as root): points the Mac's DNS at 1.1.1.1 (the tunnel catches it,
# so DNS goes through the VPN), then runs mihomo on the user's LightVPN folder. If config.yaml does not parse (a bad
# edit), it runs config.good.yaml, the last config that carried traffic (the guard keeps it).
# Usage: core-run.sh <LightVPN home>
home="$1"
state=/usr/local/lightvpn/dns-restore
for svc in ${(f)"$(networksetup -listallnetworkservices | tail -n +2 | grep -v '^\*')"}; do
  cur=$(networksetup -getdnsservers "$svc" 2>/dev/null)
  if [[ "$cur" == *"aren't any"* ]]; then
    networksetup -setdnsservers "$svc" 1.1.1.1 1.0.0.1 2>/dev/null && echo "$svc" >> $state
  fi
done
[[ -f $state ]] && sort -u -o $state $state
cfg="$home/config.yaml"
if ! /usr/local/lightvpn/mihomo -t -d "$home" -f "$cfg" >/dev/null 2>&1 && [[ -f "$home/config.good.yaml" ]]; then
  echo "$(date '+%F %T') config.yaml does not parse, running config.good.yaml" >&2
  cfg="$home/config.good.yaml"
fi
# IPv6 in the tunnel even when the Mac has no IPv6 address yet (mihomo checks only at start; Wi-Fi may bring one later)
export SKIP_SYSTEM_IPV6_CHECK=1
exec /usr/local/lightvpn/mihomo -d "$home" -f "$cfg"
