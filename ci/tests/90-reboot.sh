# Reboot: comes back up, /etc and /var survive, boots cleanly again
# shellcheck shell=bash

gcheck "write persistence markers" 'echo ci > /etc/ci-persist && echo ci > /var/ci-persist'

if vm_reboot "$VM"; then
    _pass "VM came back after reboot"
    gcheck "/etc and /var changes persisted" 'grep -q ci /etc/ci-persist && grep -q ci /var/ci-persist'
    gcheck "system reached 'running' state after reboot" '
        state="$(timeout 180 systemctl is-system-running --wait || true)"
        [[ $state == running ]] || { echo "state: $state"; systemctl --failed --no-pager --plain --legend=no; exit 1; }'
    vm_ssh "$VM" 'rm -f /etc/ci-persist /var/ci-persist' || true
else
    _fail "VM came back after reboot" "see serial.log"
fi
