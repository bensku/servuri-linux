# Podman: pull, run, bridge networking, published ports through the firewall
# shellcheck shell=bash
#
# Requires the VM to be started with VM_EXTRA_FWD="80 8081" (see lib/suite.sh).

TEST_IMAGE="${TEST_IMAGE:-quay.io/libpod/testimage:20241011}"

gcheck "podman pulls $TEST_IMAGE" "podman pull -q $TEST_IMAGE"
gcheck "podman runs a container" "[[ \$(podman run --rm $TEST_IMAGE echo hello) == hello ]]"

gcheck "container on default bridge reaches the internet" "
    podman run --rm $TEST_IMAGE nslookup quay.io >/dev/null"

# public-podman allows http, so port 80 must be reachable from outside...
# (foomuuri filters forwarded traffic after DNAT, i.e. on the *container* port,
# so each container listens on the same port it publishes)
gcheck "start published web containers" "
    podman rm -f ci-web-80 ci-web-8081 >/dev/null 2>&1 || true
    for p in 80 8081; do
        podman run -d --name ci-web-\$p -p \$p:\$p $TEST_IMAGE \
            sh -c \"echo servuri-ci > /tmp/index.html && exec httpd -f -p \$p -h /tmp\" >/dev/null
    done"

http_get() { curl -fsS --max-time 5 "http://127.0.0.1:$(cat "$(vm_dir "$VM")/fwd-$1")/index.html"; }
http_reachable() {
    for _ in 1 2 3 4 5; do
        http_get "$1" | grep -q servuri-ci && return 0
        sleep 1
    done
    http_get "$1"
}
http_blocked() { ! http_get "$1"; }

check "published port 80 is reachable from outside" http_reachable 80
# ...but anything not explicitly allowed is dropped by foomuuri
check "published port 8081 is blocked by the firewall" http_blocked 8081
gcheck "port 8081 container is up (so the block is the firewall's doing)" "
    podman exec ci-web-8081 wget -q -O- http://127.0.0.1:8081/index.html | grep servuri-ci >/dev/null"

vm_ssh "$VM" 'podman rm -f ci-web-80 ci-web-8081' >/dev/null 2>&1 || true
