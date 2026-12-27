#!/bin/bash
# Runs the role in a virtual machine with Debian 13 against a simulated provider:
# PPPoE in a VLAN, router advertisements and a delegated prefix that changes.
# A container is not enough, because /dev/ppp needs root. The machine runs in a
# rootless podman container. Needs podman, /dev/kvm and ansible. The image of
# Debian is kept in the podman volume mmn-vm.
set -u
tmp=$(mktemp -d); name=mmn-pppoe-test; failed=0
trap 'podman rm -f -t 0 $name >/dev/null 2>&1; rm -rf "$tmp"' EXIT
ssh-keygen -q -t ed25519 -N '' -f "$tmp/key"

cat >"$tmp/Containerfile" <<'E'
FROM docker.io/library/debian:trixie-slim
RUN apt-get update -q && DEBIAN_FRONTEND=noninteractive apt-get install -qy --no-install-recommends \
    qemu-system-x86 qemu-utils cloud-image-utils curl ca-certificates socat >/dev/null 2>&1
E
cat >"$tmp/user-data" <<E
#cloud-config
hostname: router
disable_root: false
users: [{name: root, ssh_authorized_keys: ["$(cat "$tmp/key.pub")"]}]
E
echo "instance-id: mmn" >"$tmp/meta-data"
cat >"$tmp/start" <<'E'
cd /vm
[ -f base.qcow2 ] || { curl -sfLo base.tmp https://cloud.debian.org/images/cloud/trixie/latest/debian-13-generic-amd64.qcow2 && mv base.tmp base.qcow2; }
qemu-img create -q -f qcow2 -b /vm/base.qcow2 -F qcow2 /disk.qcow2 12G; cloud-localds /seed.img /s/user-data /s/meta-data
exec qemu-system-x86_64 -enable-kvm -cpu host -m 1536 -smp 2 -display none -drive file=/disk.qcow2,if=virtio \
    -drive file=/seed.img,if=virtio,format=raw -nic user,model=virtio,hostfwd=tcp:127.0.0.1:22-:22
E

# ---------------------------------------------------------------- provider
mkdir "$tmp/isp"
cat >"$tmp/isp/net" <<'E'
#!/bin/sh
ip netns add isp; ip link add eno1 type veth peer name dsl netns isp
ip netns exec isp sh -ec 'sysctl -qw net.ipv6.conf.all.forwarding=1; ip link set lo up; ip link set dsl up
    ip link add link dsl name dsl.7 type vlan id 7; ip link set dsl.7 up
    ip addr add 203.0.113.53/32 dev lo; ip -6 addr add 2001:db8:ffff::53/128 dev lo'
E
cat >"$tmp/isp/options" <<'E'
require-chap
+ipv6
mtu 1492
mru 1492
lcp-echo-interval 5
lcp-echo-failure 3
ip-up-script /bin/true
ip-down-script /bin/true
ipv6-up-script /root/isp/up
ipv6-down-script /root/isp/down
E
cat >"$tmp/isp/up" <<'E'
#!/bin/bash
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
exec </dev/null >>/root/isp/log 2>&1
P=$(cat /root/isp/prefix); /root/isp/down; sleep 0.5
echo "interface $1 { AdvSendAdvert on; MinRtrAdvInterval 3; MaxRtrAdvInterval 10; AdvOtherConfigFlag on; prefix ${P/aa/bb}/64 {}; };" >/root/isp/radvd.conf
radvd -C /root/isp/radvd.conf -p /run/isp-radvd.pid -m stderr
setsid python3 /root/isp/pd.py "$1" "$P/56" &
ip -6 route replace "$P/56" dev "$1"
E
printf '#!/bin/sh\npkill -f isp/pd.py; pkill -f isp/radvd.conf; exit 0\n' >"$tmp/isp/down"
cat >"$tmp/isp/pd.py" <<'E'
# Answers every DHCPv6 client with the same delegated prefix. Kea can not do
# this, it does not bind to its own address on point-to-point interfaces.
import ipaddress, socket, struct, sys
ifn, pfx = sys.argv[1], ipaddress.ip_network(sys.argv[2])
s = socket.socket(socket.AF_INET6, socket.SOCK_DGRAM)
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("::", 547))
s.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_JOIN_GROUP, socket.inet_pton(socket.AF_INET6, "ff02::1:2") + struct.pack("@I", socket.if_nametoindex(ifn)))
opt = lambda code, data: struct.pack("!HH", code, len(data)) + data
while True:
    m, client = s.recvfrom(4096); kind, rest, o = m[0], m[4:], {}
    while len(rest) >= 4:
        code, length = struct.unpack("!HH", rest[:4]); o[code] = rest[4:4 + length]; rest = rest[4 + length:]
    if kind not in (1, 3, 5, 6, 8, 11): continue
    out = bytes([2 if kind == 1 and 14 not in o else 7]) + m[1:4] + opt(2, b"\0\3\0\1\2\0\0\0\0\1") + opt(1, o.get(1, b""))
    if kind == 1 and 14 in o: out += opt(14, b"")
    if 25 in o:
        out += opt(25, o[25][:4] + struct.pack("!II", 20, 40) + opt(26, struct.pack("!IIB", 300, 600, pfx.prefixlen) + pfx.network_address.packed))
    s.sendto(out, client)
E
cat >"$tmp/isp/isp.service" <<'E'
[Unit]
After=systemd-networkd.service
[Service]
ExecStartPre=/bin/sh -c 'if [ -e /root/isp/late ]; then sleep 20; fi; /root/isp/net'
ExecStart=/usr/sbin/ip netns exec isp pppoe-server -k -F -I dsl.7 -L 198.51.100.1 -R 198.51.100.10 -N 50 -O /root/isp/options
[Install]
WantedBy=multi-user.target
E
cat >"$tmp/isp/setup" <<'E'
set -e
cloud-init status --wait >/dev/null || true
export DEBIAN_FRONTEND=noninteractive
apt-get update -q >/dev/null; apt-get install -qy pppoe radvd nftables python3 python3-apt >/dev/null 2>&1
systemctl disable -q --now radvd
mkdir -p /etc/ppp/plugins; ln -sf /usr/lib/pppd/*/rp-pppoe.so /etc/ppp/plugins/
echo 'testuser * "se#c \"r\\et" *' >/etc/ppp/chap-secrets; chmod 600 /etc/ppp/chap-secrets
echo 2001:db8:aa00:: >/root/isp/prefix; chmod +x /root/isp/*; cp /root/isp/isp.service /etc/systemd/system/
printf 'net.ipv4.ip_forward=1\nnet.ipv6.conf.all.forwarding=1\n' >/etc/sysctl.d/90-router.conf; sysctl -q --system
cd /etc/systemd/network
printf '[Match]\nName=ens3\n[Network]\nAddress=10.0.2.15/24\nDNS=10.0.2.3\nIPv6AcceptRA=no\n' >05-ens3.network
printf '[NetDev]\nName=eno1.7\nKind=vlan\n[VLAN]\nId=7\n' >eno1.7.netdev
printf '[Match]\nName=eno1\n[Link]\nRequiredForOnline=no\n[Network]\nVLAN=eno1.7\nLinkLocalAddressing=no\nIPv6AcceptRA=no\n' >20-eno1.network
printf '[Match]\nName=eno1.7\n[Link]\nRequiredForOnline=no\n[Network]\nLinkLocalAddressing=no\nIPv6AcceptRA=no\n' >20-eno1.7.network
printf '[NetDev]\nName=lan\nKind=dummy\n' >lan.netdev
printf '[Match]\nName=lan\n[Network]\nAddress=192.168.1.1/24\nIPv6AcceptRA=no\nDHCPPrefixDelegation=yes\n[DHCPPrefixDelegation]\nUplinkInterface=pppoe-wan\nSubnetId=1\nToken=::1\n' >20-lan.network
# the one of the README
printf '[Match]\nName=pppoe-wan\n[Link]\nRequiredForOnline=no\n[Network]\nDHCP=ipv6\nIPv6AcceptRA=yes\nKeepConfiguration=yes\n[DHCPv6]\nPrefixDelegationHint=::/56\nWithoutRA=solicit\n' >20-pppoe-wan.network
systemctl daemon-reload; systemctl enable -q --now isp; systemctl restart systemd-networkd; sleep 3
ip route replace default via 10.0.2.2
E

# ---------------------------------------------------------------- ansible
cat >"$tmp/play.yml" <<'E'
- hosts: all
  roles:
    - imp1sh.ansible_managemynetwork.ansible_pppoe
E
sed 's/pppoe/nftables/' "$tmp/play.yml" >"$tmp/nftables.yml"
cat >"$tmp/inv.yml" <<E
all:
  children:
    routers:
      hosts:
        router:
          ansible_host: 127.0.0.1
          ansible_user: root
          ansible_ssh_private_key_file: "$tmp/key"
          ansible_ssh_common_args: "-F /dev/null -o IdentityAgent=none -o UserKnownHostsFile=/dev/null -o StrictHostKeyChecking=no -o ProxyCommand='podman exec -i $name socat - TCP:127.0.0.1:22'"
          ansible_python_interpreter: /usr/bin/python3
          pppoe_connectionshost:
            wan:
              username: "testuser"
              password: 'se#c "r\\et'
  vars:
    # the group brings the device, the host the credentials
    pppoe_connectionsgroup:
      routers: {wan: {device: "eno1.7", lcp_echo_interval: 5, holdoff: 3}}
      others: {wrong: {device: "nope"}}
    nftables_management_src: ["10.0.2.0/24"]
    nftables_zoneshost:
      WAN: {devices: ["pppoe-wan"]}
      LAN: {devices: ["lan"]}
E
check() { if [ "$1" = 0 ]; then echo "ok    $2"; else echo "FAIL  $2"; failed=1; fi; }
vm() { ssh -q -F /dev/null -i "$tmp/key" -o IdentityAgent=none -o UserKnownHostsFile=/dev/null -o StrictHostKeyChecking=no -o ConnectTimeout=5 \
    -o ProxyCommand="podman exec -i $name socat - TCP:127.0.0.1:22" root@router "$@"; }
play() { timeout 600 ansible-playbook -i "$tmp/inv.yml" "$tmp/${1}.yml" "${@:2}" >"$tmp/log" 2>&1; }
unchanged() { grep -q 'changed=0 .*unreachable=0 .*failed=0' "$tmp/log"; }
refused() { ! play play -e "$1" && grep -qE "$2" "$tmp/log"; r=$?; check $r "$3"; [ $r = 0 ] || tail -20 "$tmp/log"; }
session() { vm 'ip -4 -o addr show dev pppoe-wan 2>/dev/null; systemctl show pppoe@wan -p MainPID'; }
# online <prefix> <text>: waits until IPv4 and IPv6 with an address of the LAN work
online() {
    vm "for i in \$(seq 45); do a=\$(ip -6 -o addr show dev lan scope global | grep -oE '$1[0-9a-f:]*' | head -1)
        [ -n \"\$a\" ] && ping -c1 -W1 -q 203.0.113.53 >/dev/null 2>&1 && ping -6 -c1 -W1 -q -I \$a 2001:db8:ffff::53 >/dev/null 2>&1 && exit 0; sleep 1; done; exit 1"
    r=$?; check $r "$2"; [ $r = 0 ] || vm 'ip addr; ip route; ip -6 route; journalctl -u pppoe@wan -n 20 --no-pager; tail /root/isp/log'
}

podman build -q -t "localhost/$name" "$tmp" >/dev/null || exit 1
podman run -d --name $name --device /dev/kvm --security-opt label=disable -v mmn-vm:/vm -v "$tmp:/s:ro" "localhost/$name" sh -e /s/start >/dev/null
for _ in $(seq 120); do vm true 2>/dev/null && break; sleep 3; done
vm 'mkdir -p /root/isp && tar -C /root/isp -x' < <(tar -C "$tmp/isp" -c .) && vm 'bash /root/isp/setup' || { echo "FAIL  setup of the machine"; exit 1; }

# Needs the internet for the package cache, which is gone afterwards
play nftables; r=$?; check $r "ansible_nftables before the connection exists"; [ $r = 0 ] || tail -20 "$tmp/log"
vm 'ip route flush default; ip -6 route flush default'
play play --check --diff; r=$?; check $r "check mode on a new host"; [ $r = 0 ] || tail -20 "$tmp/log"
play play --diff; r=$?; check $r "first run"; [ $r = 0 ] || { tail -40 "$tmp/log"; exit 1; }
! grep -q 'r.*et' <(grep -F 'se#c' "$tmp/log"); check $? "password is not in the output"
online 2001:db8:aa00:1: "IPv4, IPv6 and delegated prefix"
[ "$(vm 'stat -c %a /etc/ppp/peers/pppoe-wan.secret')" = 600 ]; check $? "only root can read the credentials"
before=$(session)
play play; unchanged; r=$?; check $r "second run is idempotent"; [ $r = 0 ] || grep -B3 -A3 ^changed "$tmp/log"
play play --check --diff; unchanged; check $? "check mode"
vm 'systemctl restart systemd-networkd; sleep 5'; online 2001:db8:aa00:1: "restart of systemd-networkd"

vm 'ping -c1 -W2 -q -I 192.168.1.1 203.0.113.53 >/dev/null'; check $? "LAN is masqueraded"

login='"username": "testuser", "password": "se#c \"r\\et"'
refused "{\"pppoe_connectionshost\": {\"wan\": {$login, \"options\": [\"nonsense\"]}}}" "unrecognized option 'nonsense'" "unknown option is refused"
refused '{"pppoe_connectionshost": {"wan": {"username": "x", "password": "y", "device": "nope0"}}}' 'does not exist. Create it first' "missing device is refused"
refused '{"pppoe_connectionshost": {"wan": {"username": "x"}}}' 'needs device, username and password' "missing password is refused"
[ "$before" = "$(session)" ]; check $? "and the session was not interrupted"

vm 'echo 2001:db8:aa01:: >/root/isp/prefix; pkill -f "pppd.*isp/options"'
online 2001:db8:aa01:1: "provider hangs up and assigns another prefix"
vm 'ip -6 -o addr show dev lan scope global | grep -q aa00'; [ $? = 1 ]; check $? "the former prefix is gone"
vm 'ip -n isp link set dsl.7 down; sleep 35; ip link show pppoe-wan >/dev/null 2>&1'; [ $? = 1 ]; check $? "silent line is noticed"
vm 'ip -n isp link set dsl.7 up'; online 2001:db8:aa01:1: "line is back"
vm 'ping -c1 -W2 -q -I 192.168.1.1 203.0.113.53 >/dev/null'; check $? "firewall applies to the new interface"

before=$(session)
play play -e '{"pppoe_connectiondefault": {"state": "present", "mtu": 1480, "ipv6": true, "defaultroute": true, "lcp_echo_interval": 5, "lcp_echo_failure": 3, "holdoff": 3, "options": []}}'
r=$?; check $r "change of the MTU"; [ $r = 0 ] || tail -20 "$tmp/log"
online 2001:db8:aa01:1: "redialed"
[ "$before" != "$(session)" ] && vm 'ip link show pppoe-wan | grep -q "mtu 1480"'; check $? "change is live"
play play

vm 'touch /root/isp/late; systemctl reboot'; sleep 10
for _ in $(seq 40); do vm true 2>/dev/null && break; sleep 2; done
vm '[ ! -e /sys/class/net/pppoe-wan ] && timeout 10 /usr/lib/systemd/systemd-networkd-wait-online'; check $? "boot does not wait for the internet"
online 2001:db8:aa01:1: "reboot, the device shows up 20 seconds late"
play play -e '{"pppoe_connectionshost": {"wan": {"state": "absent"}}}'; r=$?; check $r "connection is removed"; [ $r = 0 ] || tail -20 "$tmp/log"
vm '! ls /etc/ppp/peers/pppoe-wan* 2>/dev/null && ! systemctl is-active -q pppoe@wan && ! systemctl is-enabled -q pppoe@wan'; check $? "nothing is left"
play play -e '{"pppoe_connectionshost": {"wan": {"state": "absent"}}}'; unchanged; check $? "removal is idempotent"
[ $failed = 0 ] && echo "all tests passed"
exit $failed
