#!/bin/bash
# Runs the complete role against disposable rootless podman containers and lets
# a real client ask for leases over IPv4 and IPv6.
# Needs podman, ansible and the collection containers.podman.
# Usage: lifecycle.sh [trixie] [backports] [bookworm]
#   backports: Debian trixie with Kea 3 from trixie-backports
set -u
tmp=$(mktemp -d); name=mmn-kea-test; failed=0
trap 'podman rm -f -t 0 $name >/dev/null 2>&1; rm -rf "$tmp"' EXIT
[ $# = 0 ] && set -- trixie backports bookworm

cat >"$tmp/Containerfile" <<'X'
ARG BASE
FROM docker.io/library/debian:${BASE}-slim
RUN apt-get update -q && DEBIAN_FRONTEND=noninteractive apt-get install -qy systemd systemd-sysv python3 python3-apt iproute2 isc-dhcp-client >/dev/null 2>&1
ARG BACKPORTS=
RUN if [ -n "$BACKPORTS" ]; then \
      echo "deb http://deb.debian.org/debian $BACKPORTS-backports main" >/etc/apt/sources.list.d/backports.list; \
      printf 'Package: kea* python3-kea*\nPin: release n=%s-backports\nPin-Priority: 600\n' "$BACKPORTS" >/etc/apt/preferences.d/kea; \
    fi
CMD ["/sbin/init"]
X
cat >"$tmp/play.yml" <<'X'
- hosts: all
  roles:
    - imp1sh.ansible_managemynetwork.ansible_kea
X
cat >"$tmp/inv.yml" <<X
all:
  children:
    routers:
      hosts:
        $name:
          ansible_connection: containers.podman.podman
          ansible_user: root
          ansible_python_interpreter: /usr/bin/python3
          kea_dhcp4_subnetshost:
            LAN:
              pools: [{pool: "192.168.1.100 - 192.168.1.199"}]
          kea_dhcp6_subnetshost:
            LAN:
              id: 1
              subnet: "fd00:1::/64"
              interface: "lan"
              pools: [{pool: "fd00:1::1000 - fd00:1::1fff"}]
  vars:
    # the group brings the subnet, the host adds the pool
    kea_dhcp4_subnetsgroup:
      routers:
        LAN:
          id: 1
          subnet: "192.168.1.0/24"
          interface: "lan"
          option-data:
            - {name: "routers", data: "192.168.1.1"}
          reservations:
            - {hw-address: "02:00:00:00:00:99", ip-address: "192.168.1.50"}
      others:
        WRONG: {id: 9, subnet: "10.9.9.0/24", interface: "lan"}
X

check() { if [ "$1" = 0 ]; then echo "ok    $2"; else echo "FAIL  $2"; failed=1; fi; }
in_c() { podman exec $name "$@"; }
play() { timeout 600 ansible-playbook -i "$tmp/inv.yml" "$tmp/play.yml" "$@" >"$tmp/log" 2>&1; }
unchanged() { grep -q 'changed=0 .*unreachable=0 .*failed=0' "$tmp/log"; }
refused() { ! play -e "$1" && grep -qE "$2" "$tmp/log"; check $? "$3"; }
network() {
    in_c sh -ec 'ip netns add client; ip link add lan type veth peer name eth0 netns client
        ip addr add 192.168.1.1/24 dev lan; ip addr add fd00:1::1/64 dev lan nodad; ip link set lan up
        nsenter --net=/run/netns/client ip link set eth0 address '"${1:-02:00:00:00:00:10}"' up'
}
# lease <4|6> <pattern>: a new client asks for a lease
lease() {
    in_c sh -c "rm -f /tmp/leases; timeout 40 nsenter --net=/run/netns/client dhclient -$1 -1 -sf /bin/true -lf /tmp/leases -pf /tmp/pid eth0; pkill dhclient; grep -E '$2' /tmp/leases" >"$tmp/lease" 2>&1
}

for distro in "$@"; do
    echo "== $distro"
    base=$distro; backports=
    [ "$distro" = backports ] && { base=trixie; backports=trixie; }
    podman build -q -t "localhost/$name:$distro" --build-arg "BASE=$base" --build-arg "BACKPORTS=$backports" "$tmp" >/dev/null 2>"$tmp/build" \
        || { cat "$tmp/build"; failed=1; continue; }
    podman rm -f -t 0 $name >/dev/null 2>&1
    podman run -d --name $name --systemd=always --cap-add NET_ADMIN,NET_RAW,SYS_ADMIN --security-opt label=disable --security-opt unmask=ALL \
        --security-opt seccomp=unconfined --sysctl net.ipv6.conf.all.disable_ipv6=0 "localhost/$name:$distro" >/dev/null
    sleep 5; network

    play --check --diff; r=$?; check $r "check mode on a new host"; [ $r = 0 ] || tail -20 "$tmp/log"
    play; r=$?; check $r "first run"; [ $r = 0 ] || { tail -40 "$tmp/log"; continue; }
    echo "      Kea $(in_c kea-dhcp4 -v)"
    play; unchanged; r=$?; check $r "second run is idempotent"; [ $r = 0 ] || grep -B3 -A3 ^changed "$tmp/log"
    play --check --diff; unchanged; check $? "check mode"
    in_c grep -q 10.9.9.0 /etc/kea/kea-dhcp4.conf; [ $? = 1 ]; check $? "subnets of other groups are ignored"
    in_c sh -c '! dpkg -s kea-dhcp-ddns-server' >/dev/null 2>&1; check $? "a server that is not configured is not installed"

    lease 4 'fixed-address 192.168.1.1[0-9][0-9];'; r=$?; check $r "IPv4 lease"; [ $r = 0 ] || cat "$tmp/lease"
    in_c grep -q 'option routers 192.168.1.1;' /tmp/leases; check $? "IPv4 option"
    lease 6 'iaaddr fd00:1::1[0-9a-f]+ '; r=$?; check $r "IPv6 lease"; [ $r = 0 ] || cat "$tmp/lease"
    in_c nsenter --net=/run/netns/client ip link set eth0 address 02:00:00:00:00:99
    lease 4 'fixed-address 192.168.1.50;'; r=$?; check $r "IPv4 reservation"; [ $r = 0 ] || cat "$tmp/lease"

    before=$(in_c sha256sum /etc/kea/kea-dhcp4.conf)
    refused '{"kea_dhcp4_optionshost": {"valid-lifetim": 600}}' 'unexpected keyword' "typo is refused"
    refused '{"kea_dhcp4_subnetshost": {"LAN": {"interface": "nope0"}}}' "nope0.*(doesn't exist|not present)" "missing interface is refused"
    refused '{"kea_dhcp4_subnetshost": {"LAN": {"id": ""}}}' 'number greater than 0' "missing id is refused"
    refused '{"kea_dhcp4_subnetshost": {"DMZ": {"id": 1, "subnet": "192.168.2.0/24"}}}' 'id of its own' "duplicate id is refused"
    [ "$before" = "$(in_c sha256sum /etc/kea/kea-dhcp4.conf)" ] && in_c systemctl is-active -q kea-dhcp4-server; check $? "and the running configuration is untouched"

    play -e '{"kea_dhcp4_optionshost": {"valid-lifetime": 600}, "kea_ddns_optionshost": {"port": 53001}}'; r=$?; check $r "change of an option, DNS updates enabled"; [ $r = 0 ] || tail -30 "$tmp/log"
    lease 4 'dhcp-lease-time 600;'; check $? "change is live"
    in_c systemctl is-active -q kea-dhcp-ddns-server; check $? "DDNS server is running"
    play -e '{"kea_dhcp6_subnetshost": {}}'; ! in_c systemctl is-active -q kea-dhcp6-server && ! in_c systemctl is-enabled -q kea-dhcp6-server; check $? "DHCPv6 server is disabled without subnets"

    # The interface does not survive the restart of the container, so it is
    # missing during boot like a VLAN or bridge that takes too long.
    podman restart -t 5 $name >/dev/null 2>&1; sleep 10
    ! in_c systemctl is-active -q kea-dhcp4-server; check $? "interface is missing after a reboot, Kea can not run"
    network 02:00:00:00:00:11; sleep 15
    lease 4 'fixed-address 192.168.1.1[0-9][0-9];'; r=$?; check $r "Kea recovers once the interface exists"; [ $r = 0 ] || in_c journalctl -u kea-dhcp4-server -n 20 --no-pager
    podman rm -f -t 0 $name >/dev/null 2>&1; podman rmi "localhost/$name:$distro" >/dev/null 2>&1
done
[ $failed = 0 ] && echo "all tests passed"
exit $failed
