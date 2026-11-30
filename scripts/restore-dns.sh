#!/bin/zsh
# Gives the network services back the DNS they had before LightVPN (root).
state=/usr/local/lightvpn/dns-restore
[[ -f $state ]] || exit 0
while read -r svc; do networksetup -setdnsservers "$svc" Empty; done < $state
rm -f $state
