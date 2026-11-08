# Shared helpers for CI scripts. Source, don't execute.
# shellcheck shell=bash

CI_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
REPO_ROOT="$(cd "$CI_ROOT/.." && pwd)"

IMAGE_BASE="${IMAGE_BASE:-quay.io/bensku/servuri-linux}"
# Scratch state for CI (VM overlays, SSH key, cached disk images)
CI_STATE="${CI_STATE:-$REPO_ROOT/build/ci}"

log() { printf '\033[1;34m==>\033[0m %s\n' "$*" >&2; }
warn() { printf '\033[1;33mWARN:\033[0m %s\n' "$*" >&2; }
die() { printf '\033[1;31mERROR:\033[0m %s\n' "$*" >&2; exit 1; }
need() { command -v "$1" >/dev/null 2>&1 || die "missing required command: $1"; }

# Run as root, using sudo only when we aren't root already (CI runners usually are)
if [[ $EUID -eq 0 ]]; then
    as_root() { "$@"; }
else
    as_root() { sudo "$@"; }
fi

# Locate OVMF firmware. Override with OVMF_CODE/OVMF_VARS for unusual hosts.
find_ovmf() {
    [[ -n "${OVMF_CODE:-}" && -n "${OVMF_VARS:-}" ]] && return 0
    local pair code vars
    for pair in \
        /usr/share/qemu/ovmf-x86_64-4m-code.bin:/usr/share/qemu/ovmf-x86_64-4m-vars.bin \
        /usr/share/OVMF/OVMF_CODE_4M.fd:/usr/share/OVMF/OVMF_VARS_4M.fd \
        /usr/share/edk2/ovmf/OVMF_CODE.fd:/usr/share/edk2/ovmf/OVMF_VARS.fd \
        /usr/share/OVMF/OVMF_CODE.fd:/usr/share/OVMF/OVMF_VARS.fd; do
        code="${pair%%:*}" vars="${pair##*:}"
        if [[ -f "$code" && -f "$vars" ]]; then
            OVMF_CODE="$code" OVMF_VARS="$vars"
            return 0
        fi
    done
    die "OVMF firmware not found (install qemu-ovmf-x86_64 / ovmf, or set OVMF_CODE and OVMF_VARS)"
}
