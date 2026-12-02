#!/bin/zsh
# Makes LightVPN the Mac's only VPN:   sudo scripts/activate.sh
# Disconnects other connected VPNs (Tailscale stays) and remembers them for deactivate.sh, then starts the core and
# the guard. Nothing reverts by itself: the guard keeps the tunnel up (and the kill switch closed, if it is on).
# Off again: sudo scripts/deactivate.sh
[[ $EUID == 0 && -n "${SUDO_USER:-}" ]] || { echo "run as: sudo $0"; exit 1; }
user=$SUDO_USER; uid=$(id -u $user)
as_user() { launchctl asuser $uid sudo -u $user "$@"; }
# two tunnels at once fight over the routes and the DNS
as_user scutil --nc list | grep -E '^\* \(Connected\).* VPN ' | grep -v 'io.tailscale' | sed -E 's/.*"([^"]+)".*/\1/' |
while read -r vpn; do
  as_user scutil --nc stop "$vpn" && echo "disconnected $vpn"
  grep -qxF "$vpn" /usr/local/lightvpn/stopped-vpns 2>/dev/null || echo "$vpn" >> /usr/local/lightvpn/stopped-vpns
done
as_user /usr/local/bin/lightvpn on >/dev/null      # the setting the guard follows (the menu's Turn on)
for d in core guard; do
  launchctl enable system/com.lightvpn.$d
  launchctl bootout system/com.lightvpn.$d 2>/dev/null
  for i in {1..40}; do launchctl print system/com.lightvpn.$d >/dev/null 2>&1 || break; sleep 0.25; done
  launchctl bootstrap system /Library/LaunchDaemons/com.lightvpn.$d.plist
done
launchctl enable gui/$uid/com.lightvpn.menubar
launchctl print gui/$uid/com.lightvpn.menubar >/dev/null 2>&1 || launchctl bootstrap gui/$uid /Users/$user/Library/LaunchAgents/com.lightvpn.menubar.plist 2>/dev/null
echo "LightVPN active"
