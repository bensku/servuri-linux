#!/bin/bash
# Run the boot test suite against any disk image (no root needed).
#
#   ci/test-disk.sh DISK [bios|uefi|both] [TEST_FILE...]
#
# Logs and VM artifacts go to build/ci/artifacts/disk-<fw>/.
# Set KEEP_VM=1 to leave the VM running afterwards for poking around
# (ssh command is printed; stop it with: kill $(cat build/ci/vms/disk-<fw>/pid)).
set -euo pipefail
shopt -s inherit_errexit

source "$(dirname "$0")/lib/common.sh"
source "$CI_ROOT/lib/vm.sh"
source "$CI_ROOT/lib/suite.sh"

disk=${1:?usage: $0 DISK [bios|uefi|both] [TEST_FILE...]}
mode=${2:-both}
shift $(($# < 2 ? $# : 2))
[[ $mode == both ]] && fws=(bios uefi) || fws=("$mode")

run_one() {
    local fw=$1 name="disk-$1" rc=0; shift
    vm_start "$name" "$disk" "$fw"
    if vm_wait "$name"; then run_suite "$name" "$fw" "$@" || rc=1; else rc=1; fi
    vm_collect "$name" "$CI_STATE/artifacts/$name"
    if [[ "${KEEP_VM:-}" == 1 ]]; then
        log "[$name] left running: ssh $(vm_ssh_opts "$name" | tr '\n' ' ')root@127.0.0.1"
    else
        vm_stop "$name"
    fi
    return $rc
}

pids=()
for fw in "${fws[@]}"; do
    run_one "$fw" "$@" > >(sed -u "s/^/[$fw] /") 2>&1 &
    pids+=($!)
done
rc=0
for pid in "${pids[@]}"; do wait "$pid" || rc=1; done
exit $rc
