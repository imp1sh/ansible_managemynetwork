#!/bin/bash
# Runs the complete role against disposable rootless podman containers.
# Needs podman, ansible and the collection containers.podman.
# Usage: lifecycle.sh [trixie] [bookworm]
set -u
tmp=$(mktemp -d); name=mmn-radvd-test; failed=0
trap 'podman rm -f -t 0 $name >/dev/null 2>&1; rm -rf "$tmp"' EXIT
[ $# = 0 ] && set -- trixie bookworm

cat >"$tmp/Containerfile" <<'E'
ARG BASE
FROM docker.io/library/debian:${BASE}-slim
RUN apt-get update -q && DEBIAN_FRONTEND=noninteractive apt-get install -qy systemd systemd-sysv python3 python3-apt iproute2 >/dev/null 2>&1
CMD ["/sbin/init"]
E
printf -- '- hosts: all\n  roles:\n    - imp1sh.ansible_managemynetwork.ansible_radvd\n' >"$tmp/play.yml"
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
    addr() { in_c nsenter --net=/run/netns/client ip -6 addr show dev eth0 scope global; }
    conf='"AdvManagedFlag": true, "prefix": {"::/64": {}}, "RDNSS": ["fd00:1::53", "fd00:1::54"], "DNSSL": ["example.org"]'
    in_c sh -c 'echo 1 >/proc/sys/net/ipv6/conf/all/forwarding; ip netns add client; ip link add lan type veth peer name eth0 netns client
        ip addr add fd00:1::1/64 dev lan nodad; ip addr add 2001:db8:a::1/64 dev lan nodad; ip link set lan up'
    play; [ $? = 0 ] && grep -q 'did not run on host' "$tmp/log"; check $? "nothing to do without interfaces"
    play --check -e "{\"radvd_interfaceshost\": {\"lan\": {$conf}}}"; check $? "check mode on a new host"
    play -e "{\"radvd_interfaceshost\": {\"lan\": {$conf}}}"; r=$?; check $r "first run without a link"; [ $r = 0 ] || { tail -30 "$tmp/log"; continue; }
    in_c systemctl is-active -q radvd; check $? "radvd is running"
    play -e "{\"radvd_interfaceshost\": {\"lan\": {$conf}}}"; unchanged; check $? "second run is idempotent"
    in_c nsenter --net=/run/netns/client ip link set eth0 up; sleep 12
    addr | grep -q 'fd00:1:' && addr | grep -q '2001:db8:a:'; r=$?; check $r "client gets addresses of all prefixes after the cable is plugged in"; [ $r = 0 ] || { addr; in_c journalctl -u radvd --no-pager -n 15; }
    [ "$(addr | sed -nE 's/.*preferred_lft ([0-9]+)sec/\1/p' | sort -n | tail -1)" -le 2700 ]; check $? "short lifetimes"
    in_c nsenter --net=/run/netns/client ip -6 route show default | grep -q 'via fe80::'; check $? "client has a default route"

    in_c sh -c 'ip addr del 2001:db8:a::1/64 dev lan; ip addr add 2001:db8:b::1/64 dev lan nodad'; sleep 12
    addr | grep -q '2001:db8:b:'; check $? "a new prefix is announced without any change of the configuration"
    refused "{\"radvd_interfaceshost\": {\"lan\": {$conf, \"AdvManagedFlagg\": true}}}" 'failed to validate' "typo is refused"
    refused "{\"radvd_interfaceshost\": {\"lan\": {\"prefix\": [\"::/64\"]}}}" 'have to be dictionaries' "wrong structure is refused"
    in_c systemctl is-active -q radvd; check $? "radvd is still running"

    pid=$(in_c cat /run/radvd.pid)
    play -e '{"radvd_interfaceshost": {"lan": {"AdvLinkMTU": 1400, "AdvCaptivePortalAPI": "https://example.org/api", "prefix": {"fd00:1::/64": {"AdvAutonomous": false}}, "route": {"fd00:2::/48": {"AdvRoutePreference": "high"}},
        "RDNSS": {"entries": ["fd00:1::53"], "AdvRDNSSLifetime": 600}, "DNSSL": ["a.example.org", "b.example.org"], "clients": ["!fe80::99"], "AdvRASrcAddress": ["fe80::1"], "autoignoreprefixes": ["fd00:9::/64"]}}}'
    r=$?; if [ "$distro" = bookworm ]; then echo "      all kinds of options: $([ $r = 0 ] && echo accepted || echo "not known to this version")"; else check $r "all kinds of options"; [ $r = 0 ] || grep -A3 -m3 -iE 'syntax|msg' "$tmp/log"; fi
    play -e "{\"radvd_interfaceshost\": {\"lan\": {$conf, \"AdvLinkMTU\": 1400}}}"; sleep 12
    in_c nsenter --net=/run/netns/client cat /proc/sys/net/ipv6/conf/eth0/mtu | grep -q 1400; check $? "change is live"
    [ "$pid" = "$(in_c cat /run/radvd.pid)" ]; check $? "without a restart"
    podman rm -f -t 0 $name >/dev/null 2>&1; podman rmi "localhost/$name:$distro" >/dev/null 2>&1
done
[ $failed = 0 ] && echo "all tests passed"
exit $failed
