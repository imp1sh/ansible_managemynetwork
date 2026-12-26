#!/bin/bash
# Runs the complete role against disposable rootless podman containers.
# Needs podman, ansible and the collection containers.podman.
# Usage: lifecycle.sh [trixie] [bookworm]
set -u
tmp=$(mktemp -d); name=mmn-sysctl-test; failed=0
trap 'podman rm -f -t 0 $name >/dev/null 2>&1; rm -rf "$tmp"' EXIT
[ $# = 0 ] && set -- trixie bookworm

cat >"$tmp/Containerfile" <<'E'
ARG BASE
FROM docker.io/library/debian:${BASE}-slim
RUN apt-get update -q && DEBIAN_FRONTEND=noninteractive apt-get install -qy systemd systemd-sysv python3 python3-apt iproute2 >/dev/null 2>&1
CMD ["/sbin/init"]
E
printf -- '- hosts: all\n  roles:\n    - imp1sh.ansible_managemynetwork.ansible_sysctl\n' >"$tmp/play.yml"
cat >"$tmp/inv.yml" <<E
all:
  hosts:
    $name:
      ansible_connection: containers.podman.podman
      ansible_user: root
      ansible_python_interpreter: /usr/bin/python3
E
check() { if [ "$1" = 0 ]; then echo "ok    $2"; else echo "FAIL  $2"; failed=1; fi; }
in_c() { podman exec $name "$@"; }
play() { timeout 600 ansible-playbook -i "$tmp/inv.yml" "$tmp/play.yml" "$@" >"$tmp/log" 2>&1; }
unchanged() { grep -q 'changed=0 .*unreachable=0 .*failed=0' "$tmp/log"; }
refused() { ! play -e "$1" && grep -qE "$2" "$tmp/log"; check $? "$3"; }

for distro in "$@"; do
    echo "== $distro"
    podman build -q -t "localhost/$name:$distro" --build-arg "BASE=$distro" "$tmp" >/dev/null 2>"$tmp/build" || { cat "$tmp/build"; failed=1; continue; }
    podman rm -f -t 0 $name >/dev/null 2>&1
    podman run -d --name $name --systemd=always --cap-add NET_ADMIN,NET_RAW,SYS_ADMIN --security-opt label=disable --security-opt unmask=ALL \
        --security-opt seccomp=unconfined --sysctl net.ipv6.conf.all.disable_ipv6=0 "localhost/$name:$distro" >/dev/null
    sleep 5
    base='"net.ipv4.ip_forward": 1, "net.ipv6.conf.all.forwarding": 1, "net.ipv4.ip_local_port_range": "20000 60000"'
    value() { in_c cat "/proc/sys/net/$1"; }
    play; [ $? = 0 ] && grep -q 'did not run on host' "$tmp/log"; check $? "nothing to do without parameters"
    play --check -e "{\"sysctl_paramshost\": {$base}}"; check $? "check mode on a new host"
    play -e "{\"sysctl_paramshost\": {$base}}"; r=$?; check $r "first run"; [ $r = 0 ] || { tail -30 "$tmp/log"; continue; }
    [ "$(value ipv4/ip_forward)$(value ipv6/conf/all/forwarding)" = 11 ]; check $? "values are live"
    play -e "{\"sysctl_paramshost\": {$base}}"; unchanged; check $? "second run is idempotent"
    in_c sh -c 'echo 0 >/proc/sys/net/ipv4/ip_forward'
    play --check -e "{\"sysctl_paramshost\": {$base}}"; [ "$(value ipv4/ip_forward)" = 0 ]; check $? "check mode changes nothing"
    play -e "{\"sysctl_paramshost\": {$base}}"; [ "$(value ipv4/ip_forward)" = 1 ]; check $? "a value changed by hand is corrected"
    refused "{\"sysctl_paramshost\": {$base, \"net.ipv4.ip_forwarding\": 1}}" 'cannot stat|No such file' "unknown parameter is refused"
    refused "{\"sysctl_paramshost\": {$base, \"net.ipv4.tcp_congestion_control\": \"nonsense\"}}" 'setting key|No such file|Invalid' "invalid value is refused"
    refused "{\"sysctl_paramshost\": {\"net.ipv4.ip_forward\": true}}" '1 instead of true' "true is refused"
    ! in_c grep -qE 'forwarding =.*true|ip_forwarding|nonsense' /etc/sysctl.d/99-mmn.conf; check $? "and not in the file"
    podman restart -t 5 $name >/dev/null 2>&1; sleep 6
    [ "$(value ipv4/ip_forward)$(value ipv6/conf/all/forwarding)" = 11 ]; check $? "values survive a reboot"
    podman rm -f -t 0 $name >/dev/null 2>&1; podman rmi "localhost/$name:$distro" >/dev/null 2>&1
done
[ $failed = 0 ] && echo "all tests passed"
exit $failed
