#!/bin/bash
# Runs ansible_podman like on a router: the plugins kea and radvd with host
# network, and a container in a bridge network with podman_firewall_driver none,
# where ansible_nftables does the masquerading and the DNAT. Everything runs in a
# disposable rootless podman container, which runs podman itself. Starts with the packages of the
# distribution and lets a real client ask for addresses before and after.
# Needs podman, ansible and the collection containers.podman.
set -u
tmp=$(mktemp -d); name=mmn-router-test; failed=0
trap 'podman rm -f -v -t 0 $name >/dev/null 2>&1; rm -rf "$tmp"' EXIT
kea=docker.cloudsmith.io/isc/docker; tag=3.0.5; radvd=ghcr.io/cplieger/docker-radvd:v3.1.9

cat >"$tmp/Containerfile" <<'E'
FROM docker.io/library/debian:trixie-slim
RUN apt-get update -q && DEBIAN_FRONTEND=noninteractive apt-get install -qy systemd systemd-sysv python3 python3-apt iproute2 isc-dhcp-client procps \
    podman podman-docker conmon aardvark-dns netavark fuse-overlayfs nftables curl >/dev/null 2>&1
CMD ["/sbin/init"]
E
cat >"$tmp/packages.yml" <<'E'
- hosts: all
  roles:
    - imp1sh.ansible_managemynetwork.ansible_kea
    - imp1sh.ansible_managemynetwork.ansible_radvd
E
printf -- '- hosts: all\n  become: true\n  roles:\n    - imp1sh.ansible_managemynetwork.ansible_podman\n' >"$tmp/podman.yml"
printf -- '- hosts: all\n  become: true\n  roles:\n    - imp1sh.ansible_managemynetwork.ansible_nftables\n' >"$tmp/nftables.yml"
cat >"$tmp/inv.yml" <<E
all:
  hosts:
    $name:
      ansible_connection: containers.podman.podman
      ansible_user: root
      ansible_become_method: su
      ansible_python_interpreter: /usr/bin/python3
      podman_use_quadlet: true
      podman_container_plugin_kea: ["kea-dhcp4", "kea-dhcp6"]
      podman_container_plugin_radvd: ["radvd0"]
      podman_firewall_driver: "none"
      podman_networks:
        - name: podmannet0
          driver: bridge
          ipv6: true
          interface_name: "podman1"
          net_config:
            - {subnet: "10.99.7.0/24", gateway: "10.99.7.1"}
            - {subnet: "fd00:7::/64", gateway: "fd00:7::1"}
      nftables_management_src: ["0.0.0.0/0", "::/0"]
      nftables_zoneshost:
        WAN: {devices: ["wan", "eth0"]}
        LAN: {devices: ["lan"]}
        CONTAINERS: {devices: ["podman*"], input: "REJECT", forward: "ACCEPT", output: "ACCEPT"}
      nftables_forwardingshost:
        - {src: "CONTAINERS", dest: "WAN"}
        - {src: "LAN", dest: "CONTAINERS"}
      nftables_ruleshost:
        "Container DNS": {src: "CONTAINERS", dest_port: 53, target: "ACCEPT"}
      nftables_redirectshost:
        "Webserver": {src: "WAN", src_dport: 8080, dest: "CONTAINERS", dest_ip: ["10.99.7.10", "fd00:7::10"], dest_port: 80, proto: "tcp"}
      podman_containers:
        - name: "web0"
          state: started
          network: podmannet0
          ip: "10.99.7.10"
          ip6: "fd00:7::10"
          image: "docker.io/library/busybox:stable"
          command: "httpd -f -p 80 -h /etc"
        - name: "kea-dhcp4"
          state: started
          network: host
          image: "$kea/kea-dhcp4:$tag"
          restart_sec: 5
          start_limit_interval_sec: 0
          cap_add: ["NET_RAW"]
          volume: ["/mnt/cntr/unsynced/kea/0/etc/:/etc/kea:ro", "/mnt/cntr/unsynced/kea/0/data/:/var/lib/kea"]
        - name: "kea-dhcp6"
          state: started
          network: host
          image: "$kea/kea-dhcp6:$tag"
          restart_sec: 5
          start_limit_interval_sec: 0
          volume: ["/mnt/cntr/unsynced/kea/0/etc/:/etc/kea:ro", "/mnt/cntr/unsynced/kea/0/data/:/var/lib/kea"]
        - name: "radvd0"
          state: started
          network: host
          image: "$radvd"
          cap_add: ["NET_RAW"]
          volume: ["/mnt/cntr/unsynced/radvd/0/etc/:/etc/radvd:ro"]
      kea_dhcp4_subnetshost:
        LAN: {id: 1, subnet: "192.168.1.0/24", interface: "lan", pools: [{pool: "192.168.1.100 - 192.168.1.199"}], option-data: [{name: "routers", data: "192.168.1.1"}]}
      kea_dhcp6_subnetshost:
        LAN: {id: 1, subnet: "fd00:1::/64", interface: "lan", pools: [{pool: "fd00:1::1000 - fd00:1::1fff"}]}
      radvd_interfaceshost:
        lan: {AdvManagedFlag: true, prefix: {"::/64": {}}, RDNSS: ["fd00:1::53"]}
E
check() { if [ "$1" = 0 ]; then echo "ok    $2"; else echo "FAIL  $2"; failed=1; fi; }
in_c() { podman exec $name "$@"; }
client() { in_c nsenter --net=/run/netns/client "$@"; }
play() { timeout 900 ansible-playbook -i "$tmp/inv.yml" "$tmp/$1.yml" "${@:2}" >"$tmp/log" 2>&1; }
unchanged() { grep -q 'changed=0 .*unreachable=0 .*failed=0' "$tmp/log"; }
refused() { ! play podman -e "$1" && grep -qE "$2" "$tmp/log"; local r=$?; check $r "$3"; [ $r = 0 ] || tail -15 "$tmp/log"; }
started() { in_c podman inspect --format '{{.State.StartedAt}}' "$1"; }
sums() { in_c sh -c 'sha256sum /mnt/cntr/unsynced/kea/0/etc/*.conf /mnt/cntr/unsynced/radvd/0/etc/*.conf'; }
network() {
    in_c sh -ec 'ip netns add client; ip link add lan type veth peer name eth0 netns client
        ip addr add 192.168.1.1/24 dev lan; ip addr add fd00:1::1/64 dev lan nodad; ip link set lan up
        nsenter --net=/run/netns/client ip link set eth0 up
        ip netns add internet; ip link add wan type veth peer name eth0 netns internet
        ip addr add 203.0.113.1/24 dev wan; ip addr add 2001:db8::1/64 dev wan nodad; ip link set wan up
        internet="nsenter --net=/run/netns/internet"
        $internet ip addr add 203.0.113.9/24 dev eth0; $internet ip addr add 2001:db8::9/64 dev eth0 nodad; $internet ip link set eth0 up; $internet ip link set lo up'
}
lease() {
    in_c sh -c "rm -f /tmp/leases; timeout 40 nsenter --net=/run/netns/client dhclient -$1 -1 -sf /bin/true -lf /tmp/leases -pf /tmp/pid eth0; pkill dhclient; grep -E '$2' /tmp/leases" >"$tmp/lease" 2>&1
}
leases() {
    lease 4 'fixed-address 192.168.1.1[0-9][0-9];'; r=$?; check $r "IPv4 lease $1"; [ $r = 0 ] || cat "$tmp/lease"
    lease 6 'iaaddr fd00:1::1[0-9a-f]+ '; r=$?; check $r "IPv6 lease $1"; [ $r = 0 ] || cat "$tmp/lease"
}

podman build -q -t "localhost/$name" "$tmp" >/dev/null 2>"$tmp/build" || { cat "$tmp/build"; exit 1; }
podman run -d --name $name --systemd=always --privileged --volume /var/lib/containers --sysctl net.ipv6.conf.all.disable_ipv6=0 "localhost/$name" >/dev/null
sleep 5; network; in_c sh -c 'echo 1 >/proc/sys/net/ipv6/conf/all/forwarding'

play packages; r=$?; check $r "packages of the distribution"; [ $r = 0 ] || { tail -30 "$tmp/log"; exit 1; }
leases "from the package"
# Not the job of the roles
in_c systemctl disable -q --now kea-dhcp4-server kea-dhcp6-server radvd
in_c sh -c 'mkdir -p /mnt/cntr/unsynced/kea/0/data && cp /var/lib/kea/kea-leases*.csv /mnt/cntr/unsynced/kea/0/data/'

play podman; r=$?; check $r "migration to containers"; [ $r = 0 ] || { tail -40 "$tmp/log"; exit 1; }
in_c podman ps --format '      {{.Names}} {{.Image}} {{.Status}}'
for s in kea-dhcp4 kea-dhcp6 radvd0; do in_c systemctl is-active -q $s; check $? "container $s is running"; done
! in_c sh -c "ls -d /etc/systemd/system/kea-dhcp[46].service.d" >/dev/null 2>&1; check $? "the kea role does not touch the units of the containers"
leases "from the container"
in_c sh -c 'grep -q 192.168.1.1 /mnt/cntr/unsynced/kea/0/data/kea-leases4.csv'; check $? "leases are on the host"
client ip addr flush dev eth0 scope global; client ip link set eth0 down; client ip link set eth0 up; sleep 12
client ip -6 addr show dev eth0 scope global | grep -q 'fd00:1:'; r=$?; check $r "client gets an address with SLAAC"; [ $r = 0 ] || in_c podman logs radvd0
client ip -6 route show default | grep -q 'via fe80::'; check $? "client has a default route"

play nftables; r=$?; check $r "ansible_nftables"; [ $r = 0 ] || tail -30 "$tmp/log"
! in_c nft list ruleset | grep -qi netavark; check $? "podman has not created firewall rules"
internet() { in_c nsenter --net=/run/netns/internet "$@"; }
internet curl -sfm 5 http://203.0.113.1:8080/hostname >/dev/null; check $? "DNAT to the container with IPv4"
internet curl -sfm 5 'http://[2001:db8::1]:8080/hostname' >/dev/null; check $? "DNAT to the container with IPv6"
! internet curl -sfm 5 http://203.0.113.1:80/ >/dev/null; check $? "nothing else is open"
in_c sh -c 'nsenter --net=/run/netns/internet python3 -c "
import http.server, socket
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(s): s.send_response(200); s.end_headers(); s.wfile.write(s.client_address[0].encode())
class S(http.server.ThreadingHTTPServer): address_family = socket.AF_INET6
S((\"::\", 80), H).serve_forever()" >/dev/null 2>&1 &'; sleep 2
in_c podman exec web0 wget -qO- -T 5 http://203.0.113.9/ | grep -q '203.0.113.1$'; check $? "container is masqueraded with IPv4"
in_c podman exec web0 wget -qO- -T 5 'http://[2001:db8::9]/' | grep -q '^2001:db8::1$'; check $? "container is masqueraded with IPv6"
in_c podman exec web0 nslookup web0 10.99.7.1 | grep -q 10.99.7.10; check $? "DNS of the container network"

leases "with the firewall"
play podman; grep -E '^changed' -B3 "$tmp/log" | grep TASK | sed 's/^/      /'; ! grep -E '^changed' -B3 "$tmp/log" | grep -qiE 'kea|radvd'; check $? "second run does not change kea and radvd"
play podman --check; r=$?; check $r "check mode"; [ $r = 0 ] || tail -15 "$tmp/log"

before=$(sums)
refused '{"kea_dhcp4_optionshost": {"valid-lifetim": 600}}' 'unexpected keyword|spurious' "typo in the Kea options is refused"
refused '{"radvd_interfaceshost": {"lan": {"AdvManagedFlagg": true}}}' 'failed to validate' "typo in the radvd options is refused"
refused '{"kea_ddns_optionshost": {"port": 53001}}' 'configuration for ddns' "server without a container is refused"
refused '{"kea_dhcp6_subnetshost": {}}' 'container for dhcp6' "container without a configuration is refused"
[ "$before" = "$(sums)" ]; check $? "and the running configuration is untouched"

four=$(started kea-dhcp4); six=$(started kea-dhcp6); ra=$(started radvd0)
play podman -e '{"kea_dhcp4_optionshost": {"valid-lifetime": 600}, "radvd_interfaceshost": {"lan": {"AdvManagedFlag": true, "prefix": {"::/64": {}}, "RDNSS": ["fd00:1::53"], "AdvDefaultLifetime": 1234}}}'
r=$?; check $r "change of options"; [ $r = 0 ] || tail -30 "$tmp/log"
lease 4 'dhcp-lease-time 600;'; check $? "change of Kea is live"
[ "$four" != "$(started kea-dhcp4)" ] && [ "$six" = "$(started kea-dhcp6)" ]; check $? "only the changed server was restarted"
sleep 12; [ "$(client ip -6 route show default | sed -nE 's/.*expires ([0-9]+)sec.*/\1/p' | sort -n | tail -1)" -le 1234 ]; check $? "change of radvd is live"
[ "$ra" = "$(started radvd0)" ]; check $? "without a restart"

six=$(started kea-dhcp6)
play podman -e '{"podman_limited_containers": ["kea-dhcp4"], "kea_dhcp4_optionshost": {"valid-lifetime": 700}, "kea_dhcp6_optionshost": {"valid-lifetime": 700}}'
r=$?; check $r "limited to one container"; [ $r = 0 ] || tail -30 "$tmp/log"
[ "$six" = "$(started kea-dhcp6)" ] && ! in_c grep -q 700 /mnt/cntr/unsynced/kea/0/etc/kea-dhcp6.conf; check $? "the other server is untouched"

# The interface does not survive the restart, like a VLAN that takes too long during boot
podman restart -t 10 $name >/dev/null 2>&1; sleep 40
network; sleep 20
leases "after a boot without the interface"; [ $failed = 0 ] || in_c journalctl -u kea-dhcp4 -n 20 --no-pager
in_c systemctl is-active -q radvd0; check $? "radvd is running after the boot"
[ $failed = 0 ] && echo "all tests passed"
exit $failed
