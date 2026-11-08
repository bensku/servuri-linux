# System booted cleanly with the expected firmware
# shellcheck shell=bash

gcheck "system reached 'running' state (no failed units)" '
    state="$(timeout 180 systemctl is-system-running --wait || true)"
    if [[ $state != running ]]; then
        echo "state: $state"
        systemctl --failed --no-pager --plain --legend=no
        exit 1
    fi'

case "$FIRMWARE" in
    uefi) gcheck "booted via UEFI" 'test -d /sys/firmware/efi' ;;
    bios) gcheck "booted via legacy BIOS" '! test -d /sys/firmware/efi' ;;
esac

# Catches services that crashed and were restarted, which is-system-running won't see.
# Strict for the services we care about; other units can have harmless boot races
# (e.g. a unit restarted mid-run by a udev-triggered restart), so those only warn.
CORE_UNITS="sshd systemd-networkd chronyd foomuuri nebula-netavarkd"
gcheck "core services did not fail/restart during this boot" "
    ! journalctl -b --no-pager -q -o cat -g 'Failed with result' \
        $(printf -- '-u %s.service ' $CORE_UNITS) | grep ."
gwarn "no other service failures logged during this boot" '
    ! journalctl -b --no-pager -q -o cat _PID=1 -g "Failed with result" | grep .'
