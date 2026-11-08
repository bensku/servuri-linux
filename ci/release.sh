#!/bin/bash
# Build, test and publish servuri-linux/server to the beta channel.
#
#   ci/release.sh [--no-publish] [STAGE...]
#
# Stages (default: all of them, in this order):
#   build    fresh build (no cache, pull latest Tumbleweed), tagged server:<version>;
#            bootc/bootupd are only rebuilt when their submodules (or images/_tools) change
#   disk     raw/zst/qcow2 disk images in build/release/<version>/
#   test     boot both BIOS and UEFI, run ci/tests/*
#   upgrade  boot the current $UPGRADE_FROM release on BIOS and UEFI, bootc switch to the
#            candidate, update the bootloader, roll back; test at every step
#   publish  push server:<version>, then point server:beta at it
#
# Running individual stages reuses the version from the last build (or $VERSION).
#
# Environment:
#   VERSION             override the version (default: YYYYMMDD.N, from published tags)
#   UPGRADE_FROM        channel the upgrade test starts from (default: stable)
#   DISK_CHANNEL        channel that disk image installs follow (default: stable)
#   PUBLISH_CHANNEL     channel to publish to (default: beta)
#   REGISTRY_AUTH_FILE  registry credentials for pushing (default: root's podman login)
#   ALLOW_DIRTY=1       allow building from a dirty git tree (never publishable)
#   KEEP_RELEASES       how many local build/release/* dirs (and image tags) to keep (default: 3)
#   MIN_FREE_GB         required free space for build/ and container storage (default: 30)
#   REBUILD_TOOLS=1     rebuild bootc/bootupd even if their submodules have not changed
set -euo pipefail
# Also abort on errors inside $(...)
shopt -s inherit_errexit

source "$(dirname "$0")/lib/common.sh"
source "$CI_ROOT/lib/vm.sh"
source "$CI_ROOT/lib/suite.sh"
source "$CI_ROOT/lib/upgrade.sh"

UPGRADE_FROM="${UPGRADE_FROM:-stable}"
DISK_CHANNEL="${DISK_CHANNEL:-stable}"
PUBLISH_CHANNEL="${PUBLISH_CHANNEL:-beta}"
KEEP_RELEASES="${KEEP_RELEASES:-3}"
MIN_FREE_GB="${MIN_FREE_GB:-30}"
REGISTRY_IMAGE="quay.io/libpod/registry:2.8.2"
# Must match the FROM lines in images/*/Containerfile
TUMBLEWEED="registry.opensuse.org/opensuse/tumbleweed:latest"
RELEASES="$REPO_ROOT/build/release"
SERVER="$IMAGE_BASE/server"

authfile_args=()
[[ -n "${REGISTRY_AUTH_FILE:-}" ]] && authfile_args=(--authfile "$REGISTRY_AUTH_FILE")

# --- helpers -----------------------------------------------------------------

git_dirty() {
    [[ -n "$(git -C "$REPO_ROOT" status --porcelain --ignore-submodules=none)" ]] ||
        git -C "$REPO_ROOT" submodule status --recursive | grep -q '^[-+U]'
}

next_version() {
    local today n
    today="$(date -u +%Y%m%d)"
    n="$(skopeo list-tags "docker://$SERVER" 2>/dev/null | jq -r '.Tags[]' | grep -c "^$today\.")" || true
    echo "$today.${n:-0}"
}

current_version() {
    if [[ -n "${VERSION:-}" ]]; then
        echo "$VERSION"
    elif [[ -f "$RELEASES/current" ]]; then
        cat "$RELEASES/current"
    else
        die "no build found; run the build stage first (or set VERSION)"
    fi
}

# tools_key - cache key for the bootc/bootupd build: their submodule commits plus the
# Containerfile that builds them. Empty when a submodule has local changes (never cached).
tools_key() {
    local sub state=""
    for sub in bootc bootupd; do
        [[ -z "$(git -C "$REPO_ROOT/$sub" status --porcelain)" ]] || return 0
        state+="$sub $(git -C "$REPO_ROOT/$sub" rev-parse HEAD)"$'\n'
    done
    state+="$(cat "$REPO_ROOT/images/_tools/Containerfile")"
    sha256sum <<<"$state" | cut -c1-16
}

# build_tools - make $IMAGE_BASE/prep/tools (used by images/base) point at a bootc/bootupd
# build of the current submodules. Building needs the whole Rust toolchain, so reuse the
# previous build unless the submodules changed.
build_tools() {
    local tools="$IMAGE_BASE/prep/tools" key tag ref
    key="$(tools_key)"
    tag="$tools:${key:-dirty}"
    if [[ -n "$key" && "${REBUILD_TOOLS:-}" != 1 ]] && as_root podman image exists "$tag"; then
        log "reusing bootc/bootupd build $tag"
    else
        log "building bootc/bootupd ($tag)"
        as_root podman build --no-cache -t "$tag" -f images/_tools/Containerfile .
    fi
    as_root podman tag "$tag" "$tools:latest"
    # Drop builds of older submodule revisions
    as_root podman images --format '{{.Repository}}:{{.Tag}}' --filter "reference=$tools" |
        while read -r ref; do
            [[ "$ref" == "$tag" || "$ref" == "$tools:latest" ]] || as_root podman rmi "$ref" >/dev/null || warn "could not remove $ref"
        done
}

# disk_image IMAGE OUT_RAW TARGET_IMGREF - bootc install to-disk into a sparse raw file
# (Checks every step itself: callers use it with `||`, where set -e does nothing.)
disk_image() {
    local image=$1 out=$2 target=$3
    rm -f "$out"
    truncate -s 10G "$out" || return 1
    as_root podman run --privileged --pid=host --rm \
        -v "$out:/data/linux.img" \
        "$image" \
        bootc install to-disk --composefs-backend --generic-image --via-loopback /data/linux.img \
        --filesystem btrfs --bootloader grub --wipe \
        --target-imgref "$target" \
        --karg console=tty0 --karg console=ttyS0,115200 ||
        { rm -f "$out"; return 1; }
    as_root chown "$(id -u):$(id -g)" "$out"
}

# check_space PATH... - die unless each PATH's filesystem has MIN_FREE_GB available
check_space() {
    local path avail
    for path in "$@"; do
        avail="$(as_root df -BG --output=avail "$path" | tail -1 | tr -dc 0-9)"
        ((avail >= MIN_FREE_GB)) ||
            die "only ${avail}G free on $path, need ${MIN_FREE_GB}G (try: sudo podman image prune; sudo podman system df)"
    done
}

# parallel_fw LABEL FUNC ARGS... - run FUNC NAME FIRMWARE ARGS... for bios and uefi at once
# FUNC gets "<label>-<fw>" as name and a log/artifact dir under $OUT.
parallel_fw() {
    local label=$1 fn=$2; shift 2
    local fw pids=() failed=()
    mkdir -p "$OUT/logs"
    for fw in bios uefi; do
        "$fn" "$label-$fw" "$fw" "$OUT/artifacts/$label-$fw" "$@" >"$OUT/logs/$label-$fw.log" 2>&1 &
        pids+=($!)
    done
    for i in 0 1; do
        fw=$([[ $i == 0 ]] && echo bios || echo uefi)
        if ! wait "${pids[$i]}"; then failed+=("$fw"); fi
        echo "----- $label ($fw) -----"
        cat "$OUT/logs/$label-$fw.log"
    done
    if ((${#failed[@]})); then
        warn "$label failed on: ${failed[*]} (logs and VM artifacts in $OUT/artifacts)"
        return 1
    fi
}

# --- stages ------------------------------------------------------------------

stage_build() {
    local revision
    if git_dirty; then
        [[ "${ALLOW_DIRTY:-}" == 1 ]] || die "git tree or submodules are dirty (set ALLOW_DIRTY=1 for a test build)"
        revision="$(git -C "$REPO_ROOT" rev-parse HEAD)-dirty"
    else
        revision="$(git -C "$REPO_ROOT" rev-parse HEAD)"
    fi
    VERSION="${VERSION:-$(next_version)}"
    OUT="$RELEASES/$VERSION"
    rm -rf "$OUT"
    mkdir -p "$OUT"
    echo "$VERSION" >"$RELEASES/current"
    echo "$revision" >"$OUT/revision"
    log "building $SERVER:$VERSION from $revision"

    local prep="$IMAGE_BASE/prep" common=(--no-cache --build-arg "IMAGE_BASE=$IMAGE_BASE/prep")
    cd "$REPO_ROOT"
    # Pull explicitly rather than with --pull=always: the builds must use the local prep images
    as_root podman pull -q "$TUMBLEWEED" >/dev/null
    build_tools
    as_root podman build "${common[@]}" -t "$prep/base" -f images/base/Containerfile .
    as_root podman build "${common[@]}" -t "$prep/server-base" -f images/server-base/Containerfile .
    as_root podman build "${common[@]}" -t "$prep/server" -f images/server/Containerfile .
    as_root podman build --no-cache --build-arg "PREP_IMAGE=$prep/server" \
        --build-arg "IMAGE_VERSION=$VERSION" \
        --label "org.opencontainers.image.version=$VERSION" \
        --label "org.opencontainers.image.revision=$revision" \
        --label "org.opencontainers.image.source=https://github.com/bensku/servuri-linux" \
        -t "$SERVER:$VERSION" -f images/_finalize/Containerfile .

    as_root podman image inspect --format '{{.Id}}' "$SERVER:$VERSION" >"$OUT/image-id"
    # The final image has no rpm database, so grab the package list from the prep image
    as_root podman run --rm "$prep/server" rpm -qa --queryformat '%{NAME} %{VERSION}-%{RELEASE}\n' | sort >"$OUT/packages.txt"
    git -C "$REPO_ROOT" submodule status >"$OUT/submodules.txt"
    # --no-cache builds leave the previous prep images and build stages dangling (many GB)
    as_root podman image prune -f >/dev/null
    log "built $SERVER:$VERSION (image id $(cut -c1-12 "$OUT/image-id"))"
}

stage_disk() {
    log "creating disk image (follows $SERVER:$DISK_CHANNEL)"
    disk_image "$SERVER:$VERSION" "$OUT/server.img" "$SERVER:$DISK_CHANNEL" || die "creating disk image failed"
    zstd -q -T0 --force "$OUT/server.img" -o "$OUT/server.img.zst"
    qemu-img convert -f raw -O qcow2 "$OUT/server.img" "$OUT/server.qcow2"
    log "disk images in $OUT"
}

_boot_test() { boot_test "$1" "$OUT/server.img" "$2" "$3"; }

stage_test() {
    [[ -f "$OUT/server.img" ]] || die "no disk image for $VERSION; run the disk stage first"
    rm -f "$OUT/passed-test"
    log "boot tests (BIOS + UEFI)"
    EXPECT_VERSION="$VERSION" EXPECT_IMAGE="$SERVER:$DISK_CHANNEL" parallel_fw test _boot_test
    touch "$OUT/passed-test"
}

# Disk image of the release we upgrade from, cached by digest
upgrade_base_disk() {
    local digest cache
    digest="$(skopeo inspect --format '{{.Digest}}' "docker://$SERVER:$UPGRADE_FROM")" ||
        die "cannot resolve $SERVER:$UPGRADE_FROM"
    cache="$CI_STATE/cache/server-$UPGRADE_FROM-${digest#sha256:}.img"
    if [[ ! -f "$cache" ]]; then
        log "creating upgrade base disk from $SERVER:$UPGRADE_FROM ($digest)" >&2
        mkdir -p "$(dirname "$cache")"
        find "$(dirname "$cache")" -name "server-$UPGRADE_FROM-*.img" -delete
        as_root podman pull -q "$SERVER@$digest" >&2
        disk_image "$SERVER@$digest" "$cache.tmp" "$SERVER:$UPGRADE_FROM" >&2 ||
            die "creating upgrade base disk failed"
        mv "$cache.tmp" "$cache"
    fi
    echo "$cache"
}

REGISTRY_CONTAINER=
stop_registry() {
    [[ -n "$REGISTRY_CONTAINER" ]] && as_root podman rm -f "$REGISTRY_CONTAINER" >/dev/null 2>&1 || true
    REGISTRY_CONTAINER=
}

on_exit() {
    stop_registry
    # When run via sudo, don't leave root-owned files in the user's checkout
    if [[ $EUID -eq 0 && -n "${SUDO_UID:-}" ]]; then
        chown -R "$SUDO_UID:${SUDO_GID:-$SUDO_UID}" "$CI_STATE" "$RELEASES" 2>/dev/null || true
    fi
}
trap on_exit EXIT

stage_upgrade() {
    rm -f "$OUT/passed-upgrade"
    local base port
    base="$(upgrade_base_disk)"

    # Serve the candidate from a throwaway local registry; QEMU user networking
    # exposes the host's loopback to the guest as 10.0.2.2
    port="$(free_port)"
    REGISTRY_CONTAINER="servuri-ci-registry-$port"
    as_root podman run -d --rm --name "$REGISTRY_CONTAINER" -p "127.0.0.1:$port:5000" "$REGISTRY_IMAGE" >/dev/null
    for _ in $(seq 30); do curl -fs "http://127.0.0.1:$port/v2/" >/dev/null && break; sleep 1; done
    as_root podman push -q --tls-verify=false "$SERVER:$VERSION" "docker://127.0.0.1:$port/servuri-linux/server:$VERSION"

    log "upgrade tests: $UPGRADE_FROM -> $VERSION (BIOS + UEFI)"
    EXPECT_VERSION="$VERSION" parallel_fw upgrade upgrade_test_fw "$base" "10.0.2.2:$port"
    stop_registry
    touch "$OUT/passed-upgrade"
}

# Adapter for parallel_fw's argument order
upgrade_test_fw() {
    local name=$1 fw=$2 art=$3 base=$4 registry=$5
    upgrade_test "$name" "$base" "$fw" "$registry/servuri-linux/server:$VERSION" "$art" "$registry"
}

stage_publish() {
    [[ -f "$OUT/passed-test" && -f "$OUT/passed-upgrade" ]] ||
        die "$VERSION has not passed both test and upgrade stages; refusing to publish"
    [[ "$(cat "$OUT/revision")" != *-dirty ]] || die "$VERSION was built from a dirty tree; refusing to publish"

    local image_id digest config
    image_id="$(as_root podman image inspect --format '{{.Id}}' "$SERVER:$VERSION")"
    [[ "$image_id" == "$(cat "$OUT/image-id")" ]] || die "local $SERVER:$VERSION is not the image that was tested"

    log "pushing $SERVER:$VERSION"
    as_root podman push "${authfile_args[@]}" --digestfile "$OUT/digest" "$SERVER:$VERSION" "docker://$SERVER:$VERSION"
    digest="$(cat "$OUT/digest")"
    config="$(as_root skopeo inspect "${authfile_args[@]}" --raw "docker://$SERVER@$digest" | jq -r .config.digest)"
    [[ "$config" == "sha256:$image_id" ]] || die "pushed image config $config does not match tested image $image_id"

    # Move the channel tag last, by digest, so it only ever points at a fully pushed, tested image
    log "pointing $SERVER:$PUBLISH_CHANNEL at $digest"
    as_root skopeo copy "${authfile_args[@]}" --preserve-digests \
        "docker://$SERVER@$digest" "docker://$SERVER:$PUBLISH_CHANNEL"

    jq -n --arg version "$VERSION" --arg image "$SERVER:$VERSION" --arg digest "$digest" \
        --arg revision "$(cat "$OUT/revision")" --arg channel "$PUBLISH_CHANNEL" \
        --arg published "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
        '{version: $version, image: $image, digest: $digest, revision: $revision, channel: $channel, published: $published}' \
        >"$OUT/release.json"
    log "published $SERVER:$VERSION ($digest) to $PUBLISH_CHANNEL"
}

prune_releases() {
    local old
    # shellcheck disable=SC2012
    ls -1dt "$RELEASES"/*/ 2>/dev/null | tail -n +$((KEEP_RELEASES + 1)) | while read -r old; do
        log "pruning old release $(basename "$old")"
        as_root podman rmi "$SERVER:$(basename "$old")" >/dev/null 2>&1 || true
        rm -rf "$old"
    done
}

# --- main --------------------------------------------------------------------

publish=1
stages=()
for arg in "$@"; do
    case "$arg" in
        --no-publish) publish=0 ;;
        build | disk | test | upgrade | publish) stages+=("$arg") ;;
        -h | --help) sed -n '2,/^set -euo/p' "$0" | sed '$d; s/^# \{0,1\}//'; exit 0 ;;
        *) die "unknown argument: $arg" ;;
    esac
done
if ((${#stages[@]} == 0)); then
    stages=(build disk test upgrade)
    ((publish)) && stages+=(publish)
fi

for cmd in podman qemu-system-x86_64 qemu-img skopeo jq zstd curl ssh ssh-keygen ss fallocate; do need "$cmd"; done
[[ -w /dev/kvm ]] || die "/dev/kvm is not accessible"
as_root true # get sudo prompt (if any) out of the way
mkdir -p "$RELEASES" "$CI_STATE"
check_space "$RELEASES" "$CI_STATE" "$(as_root podman info --format '{{.Store.GraphRoot}}')"

for stage in "${stages[@]}"; do
    if [[ $stage != build ]]; then
        VERSION="$(current_version)"
        OUT="$RELEASES/$VERSION"
        [[ -d "$OUT" ]] || die "no release dir for $VERSION"
    fi
    log "===== stage: $stage ====="
    "stage_$stage"
done
[[ " ${stages[*]} " == *" build "* ]] && prune_releases
log "done: $VERSION (${stages[*]})"
