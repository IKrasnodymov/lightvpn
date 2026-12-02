#!/bin/zsh
# Removes LightVPN and gives the DNS back to the network:   sudo scripts/uninstall.sh [--purge]
# --purge also deletes settings.json (the subscription links).
set -u
[[ $EUID == 0 && -n "${SUDO_USER:-}" ]] || { echo "run as: sudo $0 [--purge]"; exit 1; }
uid=$(id -u $SUDO_USER); uhome=$(dscl . -read /Users/$SUDO_USER NFSHomeDirectory | awk '{print $2}')
launchctl bootout system/com.lightvpn.guard 2>/dev/null
/usr/local/lightvpn/killswitch-off.sh 2>/dev/null
launchctl bootout system/com.lightvpn.core 2>/dev/null
/usr/local/lightvpn/restore-dns.sh 2>/dev/null
rm -rf /usr/local/lightvpn /Library/LaunchDaemons/com.lightvpn.core.plist /Library/LaunchDaemons/com.lightvpn.guard.plist /var/run/lightvpn /etc/newsyslog.d/lightvpn.conf /usr/local/bin/lightvpn
rm -rf /Applications/LightVPN.app $uhome/Library/LaunchAgents/com.lightvpn.menubar.plist
[[ "${1:-}" == --purge ]] && rm -rf "$uhome/Library/Application Support/LightVPN"
echo "removed"
# last: the menu's Uninstall runs this script, and stopping the icon may stop it too
launchctl bootout gui/$uid/com.lightvpn.menubar 2>/dev/null
true
