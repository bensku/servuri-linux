# Upgrade test: old release -> candidate -> bootloader update -> rollback. Source, don't execute.
# shellcheck shell=bash

# upgrade_test NAME BASE_DISK FIRMWARE TARGET_REF ARTIFACT_DIR [INSECURE_REGISTRY]
#   BASE_DISK         disk image of the release we upgrade from
#   TARGET_REF        image reference the guest switches to (as seen from the guest)
#   INSECURE_REGISTRY host:port the guest may pull from over plain HTTP
# Honors EXPECT_VERSION (version label the candidate must report).
upgrade_test() {
    local name=$1 disk=$2 firmware=$3 target=$4 art=$5 registry=${6:-}
    local rc=0
    vm_start "$name" "$disk" "$firmware" || return 1
    _upgrade_steps "$name" "$firmware" "$target" "$registry" || rc=1
    vm_collect "$name" "$art"
    vm_stop "$name"
    return $rc
}

_bootc_json() { vm_ssh "$1" 'bootc status --json' | jq -r "$2"; }
_version_id() { vm_ssh "$1" '. /usr/lib/os-release; echo "${VERSION_ID:-}"'; }

_upgrade_steps() {
    local name=$1 firmware=$2 target=$3 registry=$4
    local old_digest new_digest got old_vid new_vid

    vm_wait "$name" || return 1
    # The base is an already-published release; its health is informational only
    run_suite "$name" "$firmware" "$CI_ROOT/tests/10-boot.sh" || warn "[$name] base image is unhealthy (not fatal)"
    old_digest="$(_bootc_json "$name" .status.booted.image.imageDigest)"
    old_vid="$(_version_id "$name")"
    log "[$name] base: $(_bootc_json "$name" .spec.image.image) ($old_digest)"

    if [[ -n "$registry" ]]; then
        vm_ssh "$name" "mkdir -p /etc/containers/registries.conf.d && printf '[[registry]]\nlocation = \"%s\"\ninsecure = true\n' '$registry' > /etc/containers/registries.conf.d/50-servuri-ci.conf"
    fi

    # 1. Switch to the candidate and boot it (new OS, old bootloader)
    log "[$name] bootc switch $target"
    vm_ssh "$name" "bootc switch '$target'" || { warn "[$name] bootc switch failed"; return 1; }
    new_digest="$(_bootc_json "$name" .status.staged.image.imageDigest)"
    [[ -n "$new_digest" && "$new_digest" != null ]] || { warn "[$name] nothing staged after switch"; return 1; }
    vm_reboot "$name" || return 1
    got="$(_bootc_json "$name" .status.booted.image.imageDigest)"
    [[ "$got" == "$new_digest" ]] || { warn "[$name] booted $got, expected candidate $new_digest"; return 1; }
    log "[$name] running candidate with the old bootloader"
    new_vid="$(_version_id "$name")"
    EXPECT_IMAGE="$target" run_suite "$name" "$firmware" || return 1

    # 2. Update the bootloader from the candidate and boot again
    log "[$name] bootupctl update"
    vm_ssh "$name" 'bootupctl update && bootupctl status' || { warn "[$name] bootupctl update failed"; return 1; }
    vm_reboot "$name" || return 1
    log "[$name] running candidate with its own bootloader"
    run_suite "$name" "$firmware" "$CI_ROOT/tests/10-boot.sh" "$CI_ROOT/tests/20-bootc.sh" || return 1

    # 3. The new bootloader must still boot the previous deployment
    log "[$name] bootc rollback"
    vm_ssh "$name" 'bootc rollback' || { warn "[$name] bootc rollback failed"; return 1; }
    vm_reboot "$name" || return 1
    got="$(_bootc_json "$name" .status.booted.image.imageDigest)"
    if [[ "$got" != "$old_digest" ]]; then
        # Grub boots the BLS entry with the highest VERSION_ID and only uses bootc's
        # priority as a tie-breaker (see images/_finalize), so rolling back can only work
        # when both images have the same VERSION_ID. Bases from before VERSION_ID was
        # pinned still have Tumbleweed snapshot dates there.
        if [[ "$old_vid" != "$new_vid" ]]; then
            warn "[$name] KNOWN ISSUE (not fatal): rollback booted $got, expected $old_digest" \
                "(base VERSION_ID $old_vid != candidate $new_vid)"
            return 0
        fi
        warn "[$name] rollback booted $got, expected $old_digest"
        return 1
    fi
    log "[$name] rolled back to the base image"
    EXPECT_VERSION='' run_suite "$name" "$firmware" "$CI_ROOT/tests/10-boot.sh" || warn "[$name] base image is unhealthy after rollback (not fatal)"
}
