#!/bin/zsh
# Installs or updates LightVPN on this Mac:   sudo scripts/install.sh [--start]
# --start also loads the core and the guard (first time: scripts/activate.sh, which also turns other VPNs off).
# Build first (scripts/build.sh, scripts/fetch-mihomo.sh). Providers: lightvpn add NAME URL.
set -euo pipefail
umask 022
[[ $EUID == 0 && -n "${SUDO_USER:-}" ]] || { echo "run as: sudo $0 [--start]"; exit 1; }
src="${0:A:h}/.."
user=$SUDO_USER; uid=$(id -u $user); uhome=$(dscl . -read /Users/$user NFSHomeDirectory | awk '{print $2}')
home="$uhome/Library/Application Support/LightVPN"
as_user() { launchctl asuser $uid sudo -u $user "$@"; }
[[ -x $src/build/LightVPN.app/Contents/MacOS/lightvpn ]] || { echo "build first: scripts/build.sh"; exit 1; }
[[ -x $src/vendor/mihomo ]] || { echo "vendor/mihomo missing"; exit 1; }

rm -rf /Applications/LightVPN.app && cp -R $src/build/LightVPN.app /Applications/ && chown -R ${user}:admin /Applications/LightVPN.app
as_user mkdir -p "$home/providers"; chmod 700 "$home"

mkdir -p /usr/local/lightvpn /usr/local/bin /Library/Logs/LightVPN
install -o root -g wheel -m 755 $src/vendor/mihomo /usr/local/lightvpn/mihomo
install -o root -g wheel -m 755 $src/scripts/core-run.sh $src/scripts/restore-dns.sh $src/scripts/killswitch-off.sh /usr/local/lightvpn/
# the menu's Turn off / Turn on / Uninstall run these with the administrator password
install -o root -g wheel -m 755 $src/scripts/activate.sh $src/scripts/deactivate.sh $src/scripts/uninstall.sh /usr/local/lightvpn/
install -o root -g wheel -m 755 $src/build/LightVPN.app/Contents/MacOS/lightvpn /usr/local/lightvpn/lightvpn
ln -sf /Applications/LightVPN.app/Contents/MacOS/lightvpn /usr/local/bin/lightvpn
for d in core guard; do
  sed "s#__HOME__#$home#g" $src/launchd/com.lightvpn.$d.plist > /Library/LaunchDaemons/com.lightvpn.$d.plist
  chown root:wheel /Library/LaunchDaemons/com.lightvpn.$d.plist; chmod 644 /Library/LaunchDaemons/com.lightvpn.$d.plist
done
printf '%s\n' "/Library/Logs/LightVPN/core.log  644  2  1024  *  NJ" "/Library/Logs/LightVPN/guard.log  644  2  1024  *  NJ" > /etc/newsyslog.d/lightvpn.conf

as_user /Applications/LightVPN.app/Contents/MacOS/lightvpn init
/usr/local/lightvpn/mihomo -t -d "$home" -f "$home/config.yaml" >/dev/null

as_user mkdir -p $uhome/Library/LaunchAgents
as_user cp $src/launchd/com.lightvpn.menubar.plist $uhome/Library/LaunchAgents/
launchctl bootout gui/$uid/com.lightvpn.menubar 2>/dev/null && sleep 1 || true
launchctl enable gui/$uid/com.lightvpn.menubar      # "Quit LightVPN" disables it
launchctl bootstrap gui/$uid $uhome/Library/LaunchAgents/com.lightvpn.menubar.plist || true

# (re)start what runs so it runs the new binaries (with LightVPN switched off only the guard runs); --start: both
started=""
for d in guard core; do
  if [[ "${1:-}" == --start ]] || launchctl print system/com.lightvpn.$d >/dev/null 2>&1; then
    [[ "${1:-}" == --start ]] && launchctl enable system/com.lightvpn.$d
    launchctl bootout system/com.lightvpn.$d 2>/dev/null || true
    # bootout returns before the job is gone; bootstrapping too early fails with "5: Input/output error"
    for i in {1..40}; do launchctl print system/com.lightvpn.$d >/dev/null 2>&1 || break; sleep 0.25; done
    for i in 1 2 3 4 5; do launchctl bootstrap system /Library/LaunchDaemons/com.lightvpn.$d.plist 2>/dev/null && break; sleep 1; done
    launchctl print system/com.lightvpn.$d >/dev/null 2>&1 || echo "!! com.lightvpn.$d did not start: sudo launchctl bootstrap system /Library/LaunchDaemons/com.lightvpn.$d.plist"
    started+=" $d"
  fi
done
[[ -n $started ]] && echo "(re)started:$started"
echo "installed for $user; settings: $home/settings.json"
