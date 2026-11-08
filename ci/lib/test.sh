# Assertion helpers for test files in ci/tests. Source, don't execute.
# shellcheck shell=bash
#
# Test files run on the host with these variables set:
#   VM        VM name (see lib/vm.sh)
#   FIRMWARE  bios|uefi
#   EXPECT_VERSION  (optional) image version that must be booted
#   EXPECT_IMAGE    (optional) image reference the system must be tracking

TEST_FAILURES=0

_pass() { printf '  \033[32mok\033[0m   %s\n' "$1"; }
_fail() {
    printf '  \033[31mFAIL\033[0m %s\n' "$1"
    [[ -n "$2" ]] && sed 's/^/         | /' <<<"$2"
    TEST_FAILURES=$((TEST_FAILURES + 1))
}

# check DESC COMMAND... - run a host-side command
check() {
    local desc=$1 out; shift
    if out="$("$@" 2>&1)"; then _pass "$desc"; else _fail "$desc" "$out"; fi
}

# gcheck DESC SCRIPT - run a shell snippet inside the guest
gcheck() {
    local desc=$1 script=$2 out
    if out="$(vm_ssh "$VM" "set -euo pipefail; $script" 2>&1)"; then _pass "$desc"; else _fail "$desc" "$out"; fi
}

# gwarn DESC SCRIPT - like gcheck, but a failure is only reported (known issues)
gwarn() {
    local desc=$1 script=$2 out
    if out="$(vm_ssh "$VM" "set -euo pipefail; $script" 2>&1)"; then
        _pass "$desc"
    else
        printf '  \033[33mWARN\033[0m %s (known issue, not fatal)\n' "$desc"
        [[ -n "$out" ]] && sed 's/^/         | /' <<<"$out"
    fi
}

test_done() { ((TEST_FAILURES == 0)); }
