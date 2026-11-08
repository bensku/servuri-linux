# Test suite runner. Source, don't execute.
# shellcheck shell=bash

# Guest ports that tests expect to be forwarded (see tests/40-podman.sh)
VM_EXTRA_FWD="${VM_EXTRA_FWD:-80 8081}"

# run_suite VM FIRMWARE [TEST_FILE...] - run test files (default: all) against a running VM
run_suite() {
    local vm=$1 firmware=$2; shift 2
    local tests=("$@") failed=() t
    ((${#tests[@]})) || tests=("$CI_ROOT"/tests/*.sh)

    for t in "${tests[@]}"; do
        log "[$vm] $(basename "$t" .sh)"
        if ! (
            VM=$vm FIRMWARE=$firmware
            source "$CI_ROOT/lib/test.sh"
            source "$t"
            test_done
        ); then
            failed+=("$(basename "$t" .sh)")
        fi
    done

    if ((${#failed[@]})); then
        warn "[$vm] failed: ${failed[*]}"
        return 1
    fi
    log "[$vm] all tests passed"
}

# boot_test NAME DISK FIRMWARE ARTIFACT_DIR - fresh VM from DISK, full suite, collect logs
boot_test() {
    local name=$1 disk=$2 firmware=$3 art=$4 rc=0
    vm_start "$name" "$disk" "$firmware" || return 1
    if vm_wait "$name"; then
        run_suite "$name" "$firmware" || rc=1
    else
        rc=1
    fi
    vm_collect "$name" "$art"
    vm_stop "$name"
    return $rc
}
