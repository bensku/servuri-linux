# Host networking, DNS and core services
# shellcheck shell=bash

gcheck "networkd has a routable link" 'networkctl status --no-pager | grep -q "State: routable"'
gcheck "default IPv4 route exists" 'ip -4 route show default | grep -q .'
gcheck "DNS resolves quay.io" 'getent hosts quay.io'

for unit in systemd-networkd sshd chronyd foomuuri nebula-netavarkd; do
    gcheck "$unit is active" "systemctl is-active --quiet $unit || { systemctl status --no-pager -n 20 $unit; exit 1; }"
done

gcheck "foomuuri nftables ruleset is loaded" 'nft list tables | grep -q foomuuri'
