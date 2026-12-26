#!/bin/bash
# Runs the tests in disposable rootless podman containers, so that the host
# needs nothing but podman. The exit code is 0 only if everything has passed.
#
#   container.sh [trixie] [bookworm] [ubuntu]
#       All tests (readme.sh, packets.sh, flows.py) for all or the given
#       distributions in parallel. Every one has another version of nft.
#   container.sh flows [--ruleset] [scenario.yml ...]
#       Only flows.py on Debian trixie with live output, by default all
#       scenarios in flows/. --ruleset prints the rendered ruleset as well.
set -u
tests=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT; failed=0
# unmask: the network namespaces inside need a writable /proc/sys and an own
# /sys. The container itself has no network and no additional capabilities.
run=(podman run --rm --init --network none --security-opt unmask=ALL --security-opt label=disable -v "$(dirname "$tests"):/role:ro")

build() {
    local base
    case $1 in
        trixie|bookworm) base="docker.io/library/debian:$1-slim" ;;
        ubuntu) base="docker.io/library/ubuntu:24.04" ;;
        *) echo "FAIL  unknown distribution $1"; return 1 ;;
    esac
    # an empty build context, nothing of the role is copied into the image
    podman build -q -t "localhost/mmn-nftables-packets:$1" --build-arg "BASE=$base" - <"$tests/Containerfile" >"$tmp/$1.build" 2>&1 \
        || { cat "$tmp/$1.build"; echo "FAIL  build of the image"; return 1; }
}

run_distro() {
    local image="localhost/mmn-nftables-packets:$1" rc=0
    build "$1" || return 1
    "${run[@]}" "$image" nft --version
    for test in readme.sh packets.sh flows.py; do
        "${run[@]}" "$image" "$([[ $test = *.py ]] && echo python3 || echo bash)" "/role/tests/$test" || { echo "FAIL  $test"; rc=1; }
    done
    return $rc
}

if [ "${1:-}" = flows ]; then
    shift; args=()
    for arg in "$@"; do
        if [ "$arg" != --ruleset ]; then
            [ -f "$arg" ] || { echo "$arg does not exist" >&2; exit 2; }
            run+=(-v "$(realpath "$arg"):/scenarios/$(basename "$arg"):ro"); arg="/scenarios/$(basename "$arg")"
        fi
        args+=("$arg")
    done
    [ -t 1 ] && run+=(-t)
    build trixie || exit 1
    "${run[@]}" localhost/mmn-nftables-packets:trixie python3 /role/tests/flows.py "${args[@]}"
    exit
fi

[ $# = 0 ] && set -- trixie bookworm ubuntu
declare -A pids
for distro in "$@"; do
    run_distro "$distro" >"$tmp/$distro.log" 2>&1 & pids[$distro]=$!
done
for distro in "$@"; do
    wait "${pids[$distro]}" || failed=1
    echo "===== $distro"; cat "$tmp/$distro.log"
done
[ $failed = 0 ] && echo "all distributions passed"
exit $failed
