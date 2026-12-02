#!/bin/zsh
# Turns LightVPN off:   sudo scripts/deactivate.sh [VPN-NAME...]
# Stops the guard (and the kill switch with it) and the core, restores the DNS, then reconnects the VPNs activate.sh
# disconnected (or the ones named, as `scutil --nc list` shows them). activate.sh turns LightVPN on again.
[[ $EUID == 0 && -n "${SUDO_USER:-}" ]] || { echo "run as: sudo $0 [VPN-NAME...]"; exit 1; }
user=$SUDO_USER; uid=$(id -u $user)
launchctl asuser $uid sudo -u $user /usr/local/bin/lightvpn off >/dev/null   # stays off at the next boot too
launchctl disable system/com.lightvpn.core
launchctl bootout system/com.lightvpn.guard 2>/dev/null
/usr/local/lightvpn/killswitch-off.sh
launchctl bootout system/com.lightvpn.core 2>/dev/null
/usr/local/lightvpn/restore-dns.sh
vpns=("$@")
(( ${#vpns} )) || vpns=("${(@f)$(cat /usr/local/lightvpn/stopped-vpns 2>/dev/null)}")
for vpn in $vpns; do
  [[ -n $vpn ]] && launchctl asuser $uid sudo -u $user scutil --nc start "$vpn" 2>/dev/null && echo "$vpn connecting"
done
echo "LightVPN off"
