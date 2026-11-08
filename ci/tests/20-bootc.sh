# bootc/composefs deployment state and bootloader
# shellcheck shell=bash

gcheck "bootc reports a composefs deployment" '
    bootc status --json | jq -e ".status.booted.composefs != null" >/dev/null'

if [[ -n "${EXPECT_VERSION:-}" ]]; then
    # From os-release (written by images/_finalize), since bootc status doesn't
    # report the version label on composefs deployments
    gcheck "booted image version is $EXPECT_VERSION" "
        v=\"\$(. /usr/lib/os-release; echo \"\${IMAGE_VERSION:-}\")\"
        [[ \$v == '$EXPECT_VERSION' ]] || { echo \"booted version: \${v:-<none>}\"; exit 1; }"
fi

if [[ -n "${EXPECT_IMAGE:-}" ]]; then
    gcheck "tracking image $EXPECT_IMAGE" "
        i=\"\$(bootc status --json | jq -r .spec.image.image)\"
        [[ \$i == '$EXPECT_IMAGE' ]] || { echo \"tracking: \$i\"; exit 1; }"
fi

gcheck "root is composefs with fs-verity enforced" '
    findmnt -no FSTYPE,OPTIONS / | grep -E "^overlay .*verity=require"'

gcheck "/usr is read-only" '! touch /usr/.ci-write-test 2>/dev/null'
gcheck "/etc and /var are writable" 'touch /etc/.ci-write-test /var/.ci-write-test && rm /etc/.ci-write-test /var/.ci-write-test'

# TODO: make fatal once bootupd finds its state on composefs (/boot is not mounted,
# so bootupctl sees no components and `bootupctl update` silently does nothing)
case "$FIRMWARE" in
    uefi) component=EFI ;;
    bios) component=BIOS ;;
esac
gwarn "bootupd manages the $component bootloader" "bootupctl status 2>&1 | grep -q '^Component $component'"
