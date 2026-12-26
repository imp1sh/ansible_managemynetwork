#!/bin/bash
# Sends real packets through the rendered rulesets inside of unprivileged
# network namespaces. Needs nft, iproute2, python3 and ansible, but no root.
set -eu
cd "$(dirname "$0")"
if [ "${1:-}" != "inside" ]; then
    tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
    for s in router server policy_drop containers ownzones restrictions subnets logging_on logging_off; do
        ansible-playbook -i inventory.yml render.yml -e "scenario=scenarios/$s.yml" -e "output=$tmp/$s.nft" >"$tmp/log" 2>&1 || { cat "$tmp/log"; exit 1; }
    done
    unshare -rnm bash ./packets.sh inside "$tmp"
    exit
fi

tmp=$2; failed=0
mount -t tmpfs none /run; mkdir /run/netns
for n in wan fw lan dmz; do ip netns add $n; ip -n $n link set lo up; done
link() { # namespace fwdev v4net v6net host
    ip link add "x$2" address "02:00:00:00:00:$(printf %02d "$5")" netns "$1" type veth peer name "$2" netns fw
    ip -n "$1" addr add "$3.$5/24" dev "x$2"; ip -n fw addr add "$3.1/24" dev "$2"
    ip -n "$1" addr add "$4::$5/64" dev "x$2" nodad; ip -n fw addr add "$4::1/64" dev "$2" nodad
    ip -n "$1" link set "x$2" up; ip -n fw link set "$2" up
    ip -n "$1" route add default via "$3.1"; ip -n "$1" -6 route add default via "$4::1"
}
link wan eth0 203.0.113 2001:db8:a 2
link lan eth1 172.16.33 2001:db8:b 99
link dmz eth2 10.5.0 2001:db8:c 5
ip -n fw addr add 203.0.113.3/24 dev eth0
ip -n lan addr add 172.16.33.16/24 dev xeth1
ip -n wan addr add 203.0.113.66/24 dev xeth0
ip netns exec fw sh -c 'echo 1 >/proc/sys/net/ipv4/ip_forward; echo 1 >/proc/sys/net/ipv6/conf/all/forwarding'
for n in wan fw lan dmz; do ip netns exec $n python3 peer.py serve 22 80 443 801 5432 5665 6005 6011 8443 9999 & done
sleep 3

load() { ip netns exec fw nft -f "$tmp/$1.nft"; echo "== $1"; }
t() { # expected namespace host port description [source]
    r=$(ip netns exec "$2" python3 peer.py connect "$3" "$4" "${6:-}")
    if [[ $r == $1* ]]; then echo "ok    $5"; else echo "FAIL  $5: expected $1, got $r"; failed=1; fi
}

load router
t open   wan 203.0.113.1 22 "management_src has access to SSH" 203.0.113.2
t closed wan 203.0.113.1 22 "SSH is closed for everybody else" 203.0.113.66
t closed wan 2001:db8:a::1 22 "SSH is closed for everybody else (v6)"
t closed wan 203.0.113.1 5432 "src_ip restriction is effective (v4)"
t closed wan 2001:db8:a::1 5432 "src_ip v4 does not open v6"
t closed wan 203.0.113.1 5665 "rule of zone DMZ does not apply to WAN"
t open   dmz 10.5.0.1 5665 "rule of zone DMZ applies to DMZ"
t open   dmz 10.5.0.1 6005 "port range in a port list"
t closed dmz 10.5.0.1 6011 "port outside of the range"
t open   lan 172.16.33.1 9999 "LAN input policy ACCEPT"
t open   lan 203.0.113.2 9999 "forwarding LAN to WAN"
t "open 203.0.113.3" lan 203.0.113.2 9999 "SNAT with fixed source" 172.16.33.99
t "open 203.0.113.1" lan 203.0.113.2 9999 "masquerading" 172.16.33.16
t closed wan 2001:db8:b::99 9999 "WAN to LAN is closed by default"
t closed dmz 172.16.33.99 9999 "DMZ to LAN is closed by default"
t open   wan 2001:db8:b::99 443 "forward rule with src_ip and dest_ip"
t open   wan 2001:db8:b::99 8443 "family ipv6 rule accepts v6"
t closed wan 172.16.33.99 8443 "family ipv6 rule does not accept v4"
t open   wan 203.0.113.1 801 "DNAT with port change"
t "open 203.0.113.2" wan 203.0.113.1 801 "DNAT keeps the client address"
t closed wan 172.16.33.99 80 "DNAT does not open other hosts (v4)"
t closed wan 172.16.33.16 80 "DNAT target is not reachable directly"
t closed wan 2001:db8:b::99 80 "DNAT does not open other hosts (v6)"
t open   wan 2001:db8:a::1 803 "DNAT v6"
t open   lan 203.0.113.1 802 "NAT reflection" 172.16.33.99
t "open 203.0.113.2" wan 203.0.113.1 802 "reflection does not hide WAN clients"
t open   lan 172.16.33.1 2222 "local port redirect"
t closed wan 203.0.113.1 2222 "local port redirect is limited to its zone"
ip netns exec fw python3 peer.py listen-udp 546 >"$tmp/udp" & sleep 1
ll=$(ip -n fw -6 -o addr show dev eth0 scope link | sed 's/.*inet6 \([^/]*\).*/\1/')
ip netns exec wan python3 peer.py send-udp "$ll%xeth0" 546; sleep 1
if grep -q received "$tmp/udp"; then echo "ok    DHCPv6 replies are accepted"; else echo "FAIL  DHCPv6 replies are dropped"; failed=1; fi

# RFC 4890. The packets do not belong to any connection, so conntrack is no help.
icmp6() { # sender receiver target hoplimit description expected types...
    local s=$1 r=$2 target=$3 hops=$4 text=$5 want=$6; shift 6
    ip netns exec "$r" python3 peer.py listen-icmp6 >"$tmp/icmp6" & local pid=$!
    sleep 0.4; ip netns exec "$s" python3 peer.py send-icmp6 "$target" "$hops" "$@"; wait $pid
    [ "$want" = all ] && want="$*"; [ "$want" = none ] && want=""
    if [ "$(cat "$tmp/icmp6")" = "$want" ]; then echo "ok    RFC 4890 $text"; else echo "FAIL  RFC 4890 $text: expected '$want', got '$(cat "$tmp/icmp6")'"; failed=1; fi
}
ll="$ll%xeth0"; gua=2001:db8:a::1
icmp6 wan fw $gua 64 "4.4.1 errors and echo to this host" all 1 2 3 4 128 129
icmp6 wan fw "$ll" 255 "4.4.1 address configuration and SEND" all 133 134 135 136 141 142 148 149
icmp6 wan fw "$ll" 64 "4.4.1 the same with a wrong hop limit" none 133 134 135 136 141 142 148 149
icmp6 wan fw "$ll" 1 "4.4.1 MLD and multicast router discovery" all 130 131 132 143 151 152 153
icmp6 wan fw $gua 1 "4.4.1 the same without a link-local source" none 130 131 132 143 151 152 153
icmp6 wan fw "$ll" 255 "4.4.3 to 4.4.5 from WAN" none 100 101 127 137 138 139 140 144 150 154 200 201 254 255
lanll="$(ip -n fw -6 -o addr show dev eth1 scope link | sed 's/.*inet6 \([^/]*\).*/\1/')%xeth1"
icmp6 lan fw "$lanll" 255 "4.4.4 and 4.4.5 even from a zone with input ACCEPT" none 100 101 127 137 139 140 154 200 201 254 255
icmp6 wan lan 2001:db8:b::99 64 "4.3.1 and 4.3.2 forwarded, WAN to LAN" all 1 2 3 4 128 129 144 145 146 147
icmp6 lan wan 2001:db8:a::2 64 "4.3.1 and 4.3.2 forwarded, LAN to WAN" all 1 2 3 4 128 129 144 145 146 147
icmp6 wan lan 2001:db8:b::99 64 "4.3.5 not forwarded, WAN to LAN" none 100 101 127 138 139 140 200 201 255
icmp6 lan wan 2001:db8:a::2 64 "4.3.5 not forwarded, LAN to WAN" none 100 101 127 138 139 140 200 201 255
icmp6 dmz lan 2001:db8:b::99 64 "forwarding rules do not depend on the zone" "1 2 3 4 128 129 144" 1 2 3 4 128 129 138 144 255

# different senders, so that every packet counts for the limit
for i in $(seq 10 59); do ip -n wan addr add 2001:db8:a::$i/64 dev xeth0 nodad; done
ip netns exec lan python3 peer.py count-icmp6 >"$tmp/burst" & pid=$!; sleep 0.4
ip netns exec wan python3 peer.py burst-icmp6 2001:db8:b::99 $(printf '2001:db8:a::%s ' $(seq 10 59)); wait $pid
if [ "$(cat "$tmp/burst")" = 50 ]; then echo "ok    a burst of 50 pings is within 1000/second"; else echo "FAIL  only $(cat "$tmp/burst") of 50 pings in a burst arrived"; failed=1; fi

ip netns exec fw nft add table inet f2b-table
load server
if ip netns exec fw nft list tables | grep -q f2b-table; then echo "ok    foreign tables survive"; else echo "FAIL  foreign table is gone"; failed=1; fi
t open   wan 203.0.113.1 443 "server rule without any zone"
t open   wan 2001:db8:a::1 443 "server rule without any zone (v6)"
t closed wan 203.0.113.1 9999 "default REJECT"
t closed wan 203.0.113.1 22 "management_src restricts SSH"
t open   lan 172.16.33.1 22 "management_src allows SSH"
t closed wan 172.16.33.99 9999 "server does not forward"

load policy_drop
t "closed timeout" wan 203.0.113.1 9999 "policy DROP is silent"
t open   wan 203.0.113.1 443 "policy DROP with an accept rule"

load containers
t closed wan 10.5.0.5 9999 "container is not reachable directly"
t closed wan 203.0.113.1 804 "port is not published yet"
ip netns exec fw nft -f - <<X
table ip netavark-like { chain pre { type nat hook prerouting priority dstnat; tcp dport 804 dnat to 10.5.0.5:9999; }; }
X
t open   wan 203.0.113.1 804 "accept_dnat: published port of a container"
t open   dmz 203.0.113.2 9999 "container to WAN"
t closed dmz 10.5.0.1 9999 "container to host is closed"
t open   dmz 10.5.0.1 5432 "rule of the ansible group all"
t closed wan 203.0.113.1 8443 "include in chain-pre wins over a rule"
if ip netns exec wan ping -c1 -W1 203.0.113.1 >/dev/null 2>&1; then echo "FAIL  default rule is not disabled"; failed=1; else echo "ok    default rule disabled by a single attribute"; fi

load ownzones
t open   wan 203.0.113.1 443 "own zones only: rule of a zone"
t closed wan 203.0.113.1 9999 "own zones only: input policy"
t open   lan 203.0.113.2 9999 "own zones only: forwarding"
t closed dmz 203.0.113.2 9999 "own zones only: no forwarding without an entry"

load restrictions
t open   wan 203.0.113.1 5432 "negated src_ip: other addresses"
t closed wan 203.0.113.1 5432 "negated src_ip: the excluded address" 203.0.113.66
t open   wan 203.0.113.1 6005 "negated ipset: other addresses"
t closed wan 203.0.113.1 6005 "negated ipset: the excluded address" 203.0.113.66
t open   lan 172.16.33.1 8443 "negated dest_port: other ports" 172.16.33.16
t closed lan 172.16.33.1 9999 "negated dest_port: the excluded port" 172.16.33.16
t open   lan 172.16.33.1 6011 "src_mac: the right one" 172.16.33.99
t closed dmz 10.5.0.1 6011 "src_mac: another one"
t open   wan 203.0.113.1 80 "limit: first connection"
t closed wan 203.0.113.1 80 "limit: second connection"
t open   fw 203.0.113.2 443 "output REJECT with an accept rule"
t closed fw 203.0.113.2 9999 "output REJECT"
t open   fw 172.16.33.99 9999 "output ACCEPT"
t closed lan 10.5.0.5 9999 "forward REJECT between devices of a zone"
t closed lan 2001:db8:c::5 9999 "forward REJECT between devices of a zone (v6)"
t "open 203.0.113.1" lan 203.0.113.2 9999 "masq_src: the right address" 172.16.33.99
t "open 172.16.33.16" lan 203.0.113.2 9999 "masq_src: another address" 172.16.33.16
t closed lan 2001:db8:a::2 9999 "family ipv4 forwarding does not accept v6"

load subnets
t open   wan 203.0.113.1 443 "zones by subnets: rule of the first zone" 203.0.113.2
t closed wan 203.0.113.1 5432 "zones by subnets: rule of the other zone" 203.0.113.2
t open   wan 203.0.113.1 5432 "zones by subnets: rule of the second zone" 203.0.113.66
t closed wan 203.0.113.1 443 "zones by subnets: rule of the first zone does not apply" 203.0.113.66
t open   wan 2001:db8:a::1 443 "zones by subnets: IPv6"

# Log messages of a network namespace are not visible, so count them instead.
logged() { # scenario expected prefixes, sorted
    sed 's/log prefix/counter log prefix/' "$tmp/$1.nft" >"$tmp/$1_count.nft"; load "$1_count"
    for c in "wan 203.0.113.1" "wan 172.16.33.99" "lan 172.16.33.1" "lan 10.5.0.5" "dmz 10.5.0.1" "dmz 172.16.33.99"; do
        ip netns exec ${c% *} python3 peer.py connect ${c#* } 9999 >/dev/null
    done
    r=$(ip netns exec fw nft list table inet mmn | sed -n 's/.*counter packets [1-9].* log prefix "\(.*\): ".*/\1/p' | LC_ALL=C sort | paste -sd,)
    if [ "$r" = "$2" ]; then echo "ok    $1: $r"; else echo "FAIL  $1: expected '$2', got '$r'"; failed=1; fi
}
logged logging_on "reject WAN forward,reject WAN in,reject forward,reject input"
if ip netns exec fw nft list table inet mmn | grep -q 'counter packets 1 .*log prefix "reject forward: "'; then
    echo "ok    logging_on: packets of a zone are not logged again by the global rule"
else echo "FAIL  logging_on: packets of a zone are logged twice"; failed=1; fi
logged logging_off "drop WAN forward,reject WAN in"

kill $(jobs -p) 2>/dev/null || true
[ $failed = 0 ] && echo "all tests passed"
exit $failed
