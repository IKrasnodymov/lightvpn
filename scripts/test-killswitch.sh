#!/bin/zsh
# Turns the guard (and so the kill switch) on with a dead-man timer that does not depend on this shell or ssh:
#   sudo scripts/test-killswitch.sh [seconds=120]
# A system LaunchDaemon removes the guard and the pf rules after the timeout unless `touch /tmp/lightvpn-pf-ok`.
[[ $EUID == 0 ]] || { echo "run as root"; exit 1; }
t=${1:-120}
rm -f /tmp/lightvpn-pf-ok
cat > /Library/LaunchDaemons/com.lightvpn.deadman.plist <<PL
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>com.lightvpn.deadman</string>
  <key>ProgramArguments</key><array><string>/bin/zsh</string><string>-c</string><string>sleep $t; if [[ ! -f /tmp/lightvpn-pf-ok ]]; then launchctl bootout system/com.lightvpn.guard; /usr/local/lightvpn/killswitch-off.sh; echo "\$(date '+%F %T') dead-man: kill switch removed" >> /Library/Logs/LightVPN/guard.log; fi; rm -f /Library/LaunchDaemons/com.lightvpn.deadman.plist; launchctl bootout system/com.lightvpn.deadman</string></array>
  <key>RunAtLoad</key><true/>
</dict></plist>
PL
launchctl bootout system/com.lightvpn.deadman 2>/dev/null
launchctl bootstrap system /Library/LaunchDaemons/com.lightvpn.deadman.plist || { echo "dead-man did not start, not touching the guard"; exit 1; }
launchctl bootout system/com.lightvpn.guard 2>/dev/null
for i in {1..40}; do launchctl print system/com.lightvpn.guard >/dev/null 2>&1 || break; sleep 0.25; done
launchctl bootstrap system /Library/LaunchDaemons/com.lightvpn.guard.plist
echo "guard on; rules go away in ${t}s unless: touch /tmp/lightvpn-pf-ok"
