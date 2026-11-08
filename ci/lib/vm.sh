# Headless QEMU VM helpers for boot tests. Source, don't execute.
# shellcheck shell=bash
#
# Every VM gets a qcow2 overlay on top of the (read-only) disk image, so the
# image under test is never modified and guest reboots keep their changes.
# Root SSH access comes from a systemd credential passed via SMBIOS
# (ssh.authorized_keys.root, consumed by systemd's provision.conf tmpfiles),
# so the disk image does not need any test-specific changes.

VM_STATE="$CI_STATE/vms"
VM_MEMORY="${VM_MEMORY:-2G}"
VM_CPUS="${VM_CPUS:-2}"
VM_BOOT_TIMEOUT="${VM_BOOT_TIMEOUT:-300}"

ci_ssh_key() {
    local key="$CI_STATE/ssh/id_ed25519"
    if [[ ! -f "$key" ]]; then
        mkdir -p "$(dirname "$key")"
        ssh-keygen -q -t ed25519 -N '' -C servuri-ci -f "$key"
    fi
    echo "$key"
}

free_port() {
    local port
    for _ in $(seq 100); do
        port=$((20000 + RANDOM % 20000))
        if [[ -z "$(ss -Htln "sport = :$port")" ]]; then
            echo "$port"
            return 0
        fi
    done
    die "no free TCP port found"
}

vm_dir() { echo "$VM_STATE/$1"; }

# vm_start NAME DISK FIRMWARE(bios|uefi)
# Extra guest ports to forward can be given in VM_EXTRA_FWD="guestport ..." ;
# the host side is stored in $(vm_dir NAME)/fwd-<guestport>.
vm_start() {
    local name=$1 disk=$2 firmware=$3
    local dir key port
    dir="$(vm_dir "$name")"
    key="$(ci_ssh_key)"

    vm_stop "$name" 2>/dev/null || true
    rm -rf "$dir"
    mkdir -p "$dir"
    echo "$firmware" >"$dir/firmware"

    local fmt
    fmt="$(qemu-img info --output=json "$disk" | jq -r .format)"
    qemu-img create -q -f qcow2 -F "$fmt" -b "$(realpath "$disk")" "$dir/disk.qcow2"

    port="$(free_port)"
    echo "$port" >"$dir/ssh-port"
    local fwd="hostfwd=tcp:127.0.0.1:$port-:22" gport hport
    for gport in ${VM_EXTRA_FWD:-}; do
        hport="$(free_port)"
        echo "$hport" >"$dir/fwd-$gport"
        fwd+=",hostfwd=tcp:127.0.0.1:$hport-:$gport"
    done

    local qemu_args=(
        -name "servuri-ci-$name"
        -machine q35,accel=kvm
        -cpu host
        -smp "$VM_CPUS"
        -m "$VM_MEMORY"
        -display none
        -serial "file:$dir/serial.log"
        -pidfile "$dir/pid"
        -daemonize
        -drive "file=$dir/disk.qcow2,format=qcow2,if=virtio"
        -netdev "user,id=net0,$fwd"
        -device virtio-net-pci,netdev=net0
        -smbios "type=11,value=io.systemd.credential.binary:ssh.authorized_keys.root=$(base64 -w0 "$key.pub")"
    )
    case "$firmware" in
        bios) ;;
        uefi)
            find_ovmf
            cp "$OVMF_VARS" "$dir/ovmf-vars.bin"
            qemu_args+=(
                -drive "if=pflash,format=raw,unit=0,readonly=on,file=$OVMF_CODE"
                -drive "if=pflash,format=raw,unit=1,file=$dir/ovmf-vars.bin"
            )
            ;;
        *) die "unknown firmware: $firmware" ;;
    esac

    log "[$name] starting VM ($firmware, ssh on 127.0.0.1:$port)"
    qemu-system-x86_64 "${qemu_args[@]}"
}

vm_alive() {
    local pidfile
    pidfile="$(vm_dir "$1")/pid"
    [[ -f "$pidfile" ]] && kill -0 "$(cat "$pidfile")" 2>/dev/null
}

vm_stop() {
    local name=$1 pidfile pid
    pidfile="$(vm_dir "$name")/pid"
    [[ -f "$pidfile" ]] || return 0
    pid="$(cat "$pidfile")"
    if kill -0 "$pid" 2>/dev/null; then
        kill "$pid"
        for _ in $(seq 50); do kill -0 "$pid" 2>/dev/null || break; sleep 0.2; done
        kill -9 "$pid" 2>/dev/null || true
    fi
    rm -f "$pidfile"
}

vm_ssh_opts() {
    local name=$1
    printf '%s\n' -i "$(ci_ssh_key)" -p "$(cat "$(vm_dir "$name")/ssh-port")" \
        -o IdentitiesOnly=yes -o IdentityAgent=none -o BatchMode=yes \
        -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
        -o LogLevel=ERROR -o ConnectTimeout=5 -o ServerAliveInterval=5
}

# vm_ssh NAME COMMAND... (command is run by the remote shell)
vm_ssh() {
    local name=$1; shift
    local opts
    mapfile -t opts < <(vm_ssh_opts "$name")
    ssh "${opts[@]}" root@127.0.0.1 "$@"
}

# vm_scp NAME SRC DEST, use ":" prefix for the remote side (e.g. :/tmp/x)
vm_scp() {
    local name=$1 src=$2 dest=$3 opts
    mapfile -t opts < <(vm_ssh_opts "$name")
    # scp uses -P for the port
    opts=("${opts[@]/#-p/-P}")
    [[ $src == :* ]] && src="root@127.0.0.1$src"
    [[ $dest == :* ]] && dest="root@127.0.0.1$dest"
    scp -q "${opts[@]}" "$src" "$dest"
}

vm_boot_id() { vm_ssh "$1" cat /proc/sys/kernel/random/boot_id 2>/dev/null; }

# vm_wait NAME [PREVIOUS_BOOT_ID] - wait until SSH works (and, if given, the boot id changed)
vm_wait() {
    local name=$1 old_boot=${2:-} start=$SECONDS deadline id
    deadline=$((SECONDS + VM_BOOT_TIMEOUT))
    while ((SECONDS < deadline)); do
        vm_alive "$name" || { warn "[$name] QEMU exited"; return 1; }
        if id="$(vm_boot_id "$name")" && [[ -n "$id" && "$id" != "$old_boot" ]]; then
            log "[$name] SSH up after $((SECONDS - start))s (boot $id)"
            return 0
        fi
        sleep 3
    done
    warn "[$name] timed out waiting for SSH after ${VM_BOOT_TIMEOUT}s"
    return 1
}

vm_reboot() {
    local name=$1 old
    old="$(vm_boot_id "$name")" || return 1
    log "[$name] rebooting"
    vm_ssh "$name" 'systemctl reboot' || true
    vm_wait "$name" "$old"
}

# vm_collect NAME OUTDIR - grab logs for debugging (best effort)
vm_collect() {
    local name=$1 out=$2 dir
    dir="$(vm_dir "$name")"
    mkdir -p "$out"
    cp "$dir/serial.log" "$out/serial.log" 2>/dev/null || true
    vm_alive "$name" || return 0
    vm_ssh "$name" 'journalctl -b --no-pager' >"$out/journal.txt" 2>&1 || true
    vm_ssh "$name" 'journalctl --list-boots --no-pager' >"$out/boots.txt" 2>&1 || true
    vm_ssh "$name" 'systemctl --failed --no-pager; systemctl list-jobs --no-pager' >"$out/units.txt" 2>&1 || true
    vm_ssh "$name" 'bootc status --json' >"$out/bootc-status.json" 2>&1 || true
    vm_ssh "$name" 'bootupctl status' >"$out/bootupctl-status.txt" 2>&1 || true
    vm_ssh "$name" 'nft list ruleset' >"$out/nft.txt" 2>&1 || true
}
