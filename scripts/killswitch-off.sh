#!/bin/zsh
# Emergency: drops the kill switch rules and pf's enable token (root). The guard puts them back within 5 s unless
# it is stopped first:  sudo launchctl bootout system/com.lightvpn.guard; sudo /usr/local/lightvpn/killswitch-off.sh
pfctl -a com.apple/lightvpn -F rules 2>/dev/null
tok=/var/run/lightvpn/pf.token
[[ -f $tok ]] && pfctl -X "$(cat $tok)" 2>/dev/null && rm -f $tok
echo "kill switch rules removed"
