# Host networking, DNS and core services
# shellcheck shell=bash

gcheck "networkd has a routable link" 'networkctl status --no-pager | grep "State: routable" >/dev/null'
gcheck "default IPv4 route exists" 'ip -4 route show default | grep . >/dev/null'
gcheck "DNS resolves quay.io" 'getent hosts quay.io'

for unit in systemd-networkd sshd chronyd foomuuri nebula-netavarkd; do
    gcheck "$unit is active" "systemctl is-active --quiet $unit || { systemctl status --no-pager -n 20 $unit; exit 1; }"
done

gcheck "foomuuri nftables ruleset is loaded" 'nft list tables | grep foomuuri >/dev/null'

# Waits up to a minute; fails if chrony has no time sources configured
gcheck "clock is synchronized over NTP" 'chronyc waitsync 12 0 0 5 >/dev/null || { chronyc -n sources; exit 1; }'
