# imp1sh.ansible_managemynetwork.ansible_nftables

> **BREAKING CHANGE in 0.11.0:** this role was rewritten from scratch. None of the former variables (`nftablesmode`, `nftablespolicy`, `nftableslogging`, `nftablesopenhost`, `nftablesopengroup`, `nftables_masks`, `nftables_dnat`, `nftables_forward`, `nftables_allow_inbound`, `ansibleip`, `ansibleip6`) works anymore. Translate your configuration before you update, see [Migration](#migration).

Zone based nftables firewall for servers and routers, without ufw or firewalld. The ruleset is structured like the one of OpenWrt's fw4 and the options are named like in OpenWrt's `/etc/config/firewall`, so if you know [ansible_openwrtfirewall](../ansible_openwrtfirewall/README.md) you already know most of this role.

- The role owns one table, `inet mmn`. There is no `flush ruleset`: tables of fail2ban, podman, docker or libvirt are never touched.
- A new ruleset is validated, loaded atomically and **rolled back automatically** if Ansible can not open a new connection through it.
- Input is checked strictly. A typo like `dst_port` stops the play instead of creating a rule that is open for every port.

Supported: Debian and Ubuntu, Fedora and EL, Alpine, Arch Linux, openSUSE. Others can be added, see [Distributions](#distributions).

OpenWrt already has fw4, use `ansible_openwrtfirewall` there. For the same reason there is no imagebuilder support.

## Contents

- [Quick start](#quick-start)
- [Host, group and default variables](#host-group-and-default-variables)
- [IPv4 and IPv6](#ipv4-and-ipv6)
- [Zones](#zones): [predefined zones](#predefined-zones), [own zones](#own-zones), [attributes](#zone-attributes), [input, forward and output](#input-forward-and-output), examples, [masquerading IPv6](#examples-ipv6-masquerading), [with exceptions](#examples-masquerading-with-exceptions)
- [Forwardings](#forwardings)
- [Rules](#rules): [attributes](#rule-attributes), [predefined rules](#predefined-rules), examples, [order](#order-matters)
- [ICMPv6 and RFC 4890](#icmpv6-and-rfc-4890)
- [Redirects](#redirects) (DNAT, SNAT)
- [ipsets](#ipsets)
- [Lockout protection](#lockout-protection)
- [Containers](#containers)
- [Logging](#logging)
- [Global settings](#global-settings)
- [Raw nftables code](#raw-nftables-code)
- [Distributions](#distributions)
- [Files on the host](#files-on-the-host)
- [Migration](#migration)
- [Tests](#tests)

## Quick start

First define who may use SSH. This is mandatory, the role does not open SSH for everybody on its own:

```yaml
nftables_management_src: ["192.168.1.0/24", "2001:db8:1::/48"]
```

A server does not need any zone, `src: "*"` is enough:

```yaml
nftables_ruleshost:
  "HTTP and HTTPS":
    src: "*"
    proto: "tcp"
    dest_port: [80, 443]
    target: "ACCEPT"
```

A router only needs to attach devices to the predefined zones. `LAN` to `WAN` forwarding and masquerading are defaults:

```yaml
nftables_zoneshost:
  WAN:
    devices: ["eth0"]
  LAN:
    devices: ["eth1"]
```

The role does not enable IP forwarding (`net.ipv4.ip_forward`, `net.ipv6.conf.all.forwarding`), use [ansible_sysctl](../ansible_sysctl/README.md) for that.

It does nothing unless at least one of `nftables_zoneshost`, `nftables_zonesgroup`, `nftables_ruleshost` or `nftables_rulesgroup` is defined.

## Host, group and default variables

| Default | Group | Host | Type |
| --- | --- | --- | --- |
| `nftables_zonesdefault` | `nftables_zonesgroup` | `nftables_zoneshost` | dict |
| `nftables_forwardingsdefault` | `nftables_forwardingsgroup` | `nftables_forwardingshost` | list |
| `nftables_rulesdefault` | `nftables_rulesgroup` | `nftables_ruleshost` | dict |
| - | `nftables_redirectsgroup` | `nftables_redirectshost` | dict |
| - | `nftables_ipsetsgroup` | `nftables_ipsetshost` | dict |

Group variables have the name of an Ansible group as first level, `all` works too. Dicts are merged recursively, host wins over group, group wins over default. So a single attribute is enough to change a default:

```yaml
nftables_rulesgroup:
  all:
    "Allow ping":
      enabled: false
  webservers:
    "HTTPS":
      src: "*"
      proto: "tcp"
      dest_port: 443
      target: "ACCEPT"
```

Rules are evaluated in the order default, group, host. Within the same chain the first match wins.

## IPv4 and IPv6

Everything applies to both families unless you restrict it. One rule, redirect or ipset is enough, addresses of both families can be mixed in every list. The same two principles apply everywhere:

- **An address list only applies to the families it contains.** A rule with nothing but IPv4 addresses in `src_ip` never matches IPv6. If there are several lists, e.g. `src_ip` and `dest_ip`, the family has to be present in all of them.
- **`family`** restricts rules, forwardings, redirects and ipsets explicitly: `ipv4`, `ipv6` or `any` (default).

This includes negated entries: `"!192.168.1.25"` is every other IPv4 address, but no IPv6 address. To add all of IPv6 write `["!192.168.1.25", "::/0"]`, to add all of IPv4 use `0.0.0.0/0`.

If no family is left the play stops, because the rule would never match.

The only difference: `WAN` masquerades all of IPv4, but only [ULA](#examples-ipv6-masquerading) of IPv6.

## Zones

A zone is a group of network devices that are treated alike, e.g. everything that belongs to your LAN. Rules, forwardings and redirects refer to zones instead of devices. There are two kinds: zones that come with this role and zones you define yourself.

A device can only be in one zone, unless the zones are told apart by `subnets`.

### Predefined zones

The role ships six zones, the same ones as [ansible_openwrtfirewall](../ansible_openwrtfirewall/README.md). They are defined in `nftables_zonesdefault`:

| Zone | Meant for | `input` | `forward` | `output` | `masq` | `masq6` | `mtu_fix` |
| --- | --- | --- | --- | --- | --- | --- | --- |
| `WAN` | Internet uplink | `REJECT` | `REJECT` | `ACCEPT` | yes | [ULA only](#examples-ipv6-masquerading) | yes |
| `LAN` | Your own clients | `ACCEPT` | `ACCEPT` | `ACCEPT` | no | no | no |
| `DMZ` | Servers and services | `REJECT` | `REJECT` | `ACCEPT` | no | no | no |
| `MGMT` | Management, e.g. IPMI, switches, access points | `REJECT` | `REJECT` | `ACCEPT` | no | no | no |
| `GUESTS` | Guests, e.g. guest wifi | `REJECT` | `ACCEPT` | `ACCEPT` | no | no | no |
| `NEIGHBOURS` | Links to neighbours | `REJECT` | `ACCEPT` | `ACCEPT` | no | no | no |

**They are inactive until you attach a device.** Only the name and the devices are needed, everything else comes from the table:

```yaml
nftables_zoneshost:
  WAN:
    devices: ["eth0"]
  DMZ:
    devices: ["eth2"]
```

Here `LAN`, `MGMT`, `GUESTS` and `NEIGHBOURS` do not exist on the host. Everything that refers to an inactive zone is skipped. The skipped rules and redirects are listed at the top of the generated ruleset.

What comes with them:

- One forwarding: `LAN` may access `WAN`. All other zones have no access to each other or to `WAN` until you add a [forwarding](#forwardings).
- DHCP server rules for `DMZ`, `MGMT`, `GUESTS` and `NEIGHBOURS`, see [predefined rules](#predefined-rules). `LAN` does not need any because of `input: "ACCEPT"`.

To change a predefined zone write the attributes you want to change, all others keep their value. The name has to match exactly: `GUESTS200` or `guests` is an own zone.

To ignore a single one set `disabled: true`. To get rid of all of them, including the forwarding from `LAN` to `WAN`:

```yaml
nftables_setdefaultzones: false
nftables_zoneshost:
  UPLINK:
    devices: ["eth0"]
    input: "REJECT"
    forward: "REJECT"
    output: "ACCEPT"
```

The predefined DHCP rules of these zones disappear with them, the other [predefined rules](#predefined-rules) stay.

If one of your own rules, forwardings or redirects refers to a zone that is neither predefined nor defined by you, the play stops. That is most likely a typo.

### Own zones

Any name that is not in the table above is an own zone. It starts with a letter and consists of up to 32 letters, digits and underscores. There is nothing it could inherit from, so `input`, `forward` and `output` are mandatory:

```yaml
nftables_zoneshost:
  IOT:
    devices: ["eth0.40"]
    input: "REJECT"
    forward: "REJECT"
    output: "ACCEPT"
```

### Zone attributes

| Attribute | Type | Without it | Description |
| --- | --- | --- | --- |
| `input` | policy | mandatory | Traffic from the zone to this host |
| `forward` | policy | mandatory | Traffic between devices of the **same** zone |
| `output` | policy | mandatory | Traffic from this host to the zone |
| `devices` | list | any device | Network devices, `veth*` works |
| `subnets` | list | any address | Restricts the zone to subnets, or defines it without any device |
| `masq` | boolean | `false` | Masquerading for IPv4 |
| `masq6` | boolean | `false` | Masquerading for IPv6 |
| `masq_src`, `masq_dest` | list | any address | Limit masquerading to source / destination addresses, `!` negates. A family that is missing in the list is [not masqueraded](#ipv4-and-ipv6) |
| `mtu_fix` | boolean | `false` | MSS clamping, for uplinks with a small MTU like PPPoE |
| `log` | boolean | `nftables_default_log` | Log rejected and dropped packets, see [Logging](#logging) |
| `counter` | boolean | `false` | Count packets |
| `accept_dnat` | boolean | `false` | Accept forwarded traffic that another table has DNATed, see [Containers](#containers) |
| `disabled` | boolean | `false` | Ignore the zone |

A policy is `ACCEPT`, `REJECT` (the sender gets an error) or `DROP` (silent). "Mandatory" applies to own zones, predefined zones have a value already. A zone needs `devices`, `subnets` or both, otherwise it is inactive.

### input, forward and output

The three policies decide what happens to traffic that no rule and no forwarding has matched:

| Traffic | Decided by |
| --- | --- |
| LAN client -> this host | `input` of `LAN` |
| this host -> LAN client | `output` of `LAN` |
| LAN client on `eth1` -> LAN client on `eth3`, both in `LAN` | `forward` of `LAN` |
| LAN client -> WAN | a [forwarding](#forwardings) from `LAN` to `WAN`, **not** `forward` |

Replies to a connection that was accepted are always allowed.

### Examples: predefined zones

What you do not mention keeps the value from the table of [predefined zones](#predefined-zones):

```yaml
nftables_zoneshost:
  # only attach the device, keep all policies (input REJECT, forward REJECT, output ACCEPT)
  WAN:
    devices: ["eth0"]
  # clients may use the internet, but not this host (forward and output stay ACCEPT)
  LAN:
    devices: ["eth1", "wlan0"]
    input: "REJECT"
  # guests are isolated from each other, silently (output stays ACCEPT)
  GUESTS:
    devices: ["eth0.30"]
    input: "DROP"
    forward: "DROP"
```

With `input: "REJECT"` remember to accept the services this host offers to the zone, see the DNS rule below. DHCP is already accepted for the predefined zones except `WAN` and `LAN`.

### Examples: own zones

Without a forwarding the zone can not reach any other zone:

```yaml
nftables_zoneshost:
  # devices that may use the internet and DNS on this host, nothing else
  IOT:
    devices: ["eth0.40"]
    input: "REJECT"
    forward: "REJECT"
    output: "ACCEPT"
    log: true
  # a VPN that is trusted like the LAN
  VPN:
    devices: ["wg*"]
    input: "ACCEPT"
    forward: "ACCEPT"
    output: "ACCEPT"
  # cameras: this host may connect to them, they may not connect to anything
  CAMERAS:
    devices: ["eth0.50"]
    input: "DROP"
    forward: "DROP"
    output: "ACCEPT"
nftables_forwardingshost:
  - src: "IOT"
    dest: "WAN"
  - src: "VPN"
    dest: "WAN"
  - src: "VPN"
    dest: "LAN"
  - src: "LAN"
    dest: "CAMERAS"
nftables_ruleshost:
  "DNS from IOT":
    src: "IOT"
    dest_port: 53
    target: "ACCEPT"
  # own zones have no predefined DHCP rules
  "DHCP from IOT":
    family: "ipv4"
    src: "IOT"
    proto: "udp"
    dest_port: 67
    target: "ACCEPT"
```

### Examples: restricting output

```yaml
nftables_zoneshost:
  # this host has a static address and may only open the connections listed below
  WAN:
    devices: ["eth0"]
    output: "REJECT"
nftables_ruleshost:
  "Updates":
    dest: "WAN"
    proto: "tcp"
    dest_port: [80, 443]
    target: "ACCEPT"
  "DNS and NTP":
    dest: "WAN"
    dest_port: [53, 123]
    target: "ACCEPT"
  "ICMPv6 of this host":
    family: "ipv6"
    dest: "WAN"
    proto: "icmp"
    target: "ACCEPT"
```

Do not forget ICMPv6, neighbour discovery depends on it. `output` does not affect forwarded traffic, LAN clients can still use `WAN`.

### Examples: groups, subnets, masquerading

```yaml
nftables_zonesgroup:
  # all hosts: never answer unwanted packets from WAN
  all:
    WAN:
      input: "DROP"
      forward: "DROP"
  apps_mariadb_server:
    # two zones on one device, told apart by their addresses
    BACKUP:
      devices: ["ens18"]
      subnets: ["192.168.70.0/24", "2001:db8:70::/64"]
      input: "REJECT"
      forward: "REJECT"
      output: "ACCEPT"
    OFFICE:
      devices: ["ens18"]
      subnets: ["192.168.10.0/24", "2001:db8:10::/64"]
      input: "REJECT"
      forward: "REJECT"
      output: "ACCEPT"
nftables_zoneshost:
  # masquerade only one network, IPv6 as well
  WAN:
    devices: ["eth0"]
    masq6: true
    masq_src: ["192.168.10.0/24", "2001:db8:10::/64"]
  # a predefined zone that is not wanted on this host
  NEIGHBOURS:
    disabled: true
```

### Examples: IPv6 masquerading

Hosts with nothing but an [ULA](https://www.rfc-editor.org/rfc/rfc4193) address, e.g. WireGuard roadwarriors, can only use the IPv6 internet with masquerading. That is why `WAN` masquerades IPv6 by default, but only for ULA. Hosts with a public address keep it. A forwarding is all that is needed:

```yaml
nftables_zoneshost:
  WAN:
    devices: ["eth0"]
  VPN:
    devices: ["wg*"]
    input: "REJECT"
    forward: "REJECT"
    output: "ACCEPT"
nftables_forwardingshost:
  - src: "VPN"
    dest: "WAN"
```

These are the defaults of `WAN` that do it:

```yaml
nftables_zoneshost:
  WAN:
    devices: ["eth0"]
    masq: true
    masq6: true
    masq_src: ["0.0.0.0/0", "fc00::/7"]
```

No IPv6 masquerading at all:

```yaml
nftables_zoneshost:
  WAN:
    devices: ["eth0"]
    masq6: false
```

Masquerading for all of IPv6, including public addresses:

```yaml
nftables_zoneshost:
  WAN:
    devices: ["eth0"]
    masq_src: ["0.0.0.0/0", "::/0"]
```

If you set `masq_src` for `WAN` your list replaces the default, so mention both families. Own zones do not masquerade anything by default.

### Examples: masquerading with exceptions

`!` excludes addresses. `masq_src` looks at the sender, `masq_dest` at the destination. If both are set, both have to match:

```yaml
nftables_zoneshost:
  WAN:
    devices: ["eth0"]
    # all of IPv4 and ULA like the default, except one ULA network that is routed without NAT
    masq_src: ["0.0.0.0/0", "fc00::/7", "!fd12:3456:789a:99::/64"]
    # never towards the other site, neither IPv4 nor IPv6
    masq_dest: ["!198.51.100.0/24", "!2001:db8:50::/48"]
```

| `masq_src` or `masq_dest` with `masq` and `masq6` | IPv4 | IPv6 |
| --- | --- | --- |
| not set (own zones) | everything | everything |
| `["0.0.0.0/0", "fc00::/7"]`, default of `masq_src` for `WAN` | everything | ULA only |
| `["0.0.0.0/0", "!2001:db8:50::/48"]` | everything | everything except this network |
| `["!198.51.100.0/24", "!2001:db8:50::/48"]` | everything except this network | everything except this network |
| `["!2001:db8:50::/48"]` | **nothing** | everything except this network |

The last line is a common mistake: the list contains no IPv4 address, so [IPv4 is not masqueraded](#ipv4-and-ipv6). Add `0.0.0.0/0`.

### Traffic without a zone

Devices that are in no zone are handled by the global policies:

```yaml
nftables_default_input: "REJECT"
nftables_default_forward: "REJECT"
nftables_default_output: "ACCEPT"
```

## Forwardings

A forwarding allows everything from one zone to another one. It only works in one direction, replies are always allowed. For anything more specific use a [rule](#rules) with `src` and `dest`.

| Attribute | Description |
| --- | --- |
| `src`, `dest` | Zones, mandatory |
| `family` | `ipv4`, `ipv6` or `any` (default) |
| `enabled` | Boolean, default `true` |
| `name` | For your own documentation only |

Predefined in `nftables_forwardingsdefault`:

```yaml
nftables_forwardingsdefault:
  - src: "LAN"
    dest: "WAN"
```

Your own ones are added to it:

```yaml
nftables_forwardingshost:
  - src: "GUESTS"
    dest: "WAN"
  # both directions need two entries
  - src: "LAN"
    dest: "DMZ"
  - src: "DMZ"
    dest: "LAN"
    family: "ipv6"
```

Lists can not be merged, so to get rid of the predefined one set `nftables_forwardingsdefault: []`.

## Rules

`src` and `dest` decide which traffic is meant. `*` is any zone.

| `src` | `dest` | Traffic |
| --- | --- | --- |
| set | - | to this host |
| set | set | forwarded |
| - | set | from this host |

### Rule attributes

| Attribute | Description |
| --- | --- |
| `target` | `ACCEPT`, `REJECT` or `DROP`, mandatory |
| `family` | `ipv4`, `ipv6` or `any` (default) |
| `proto` | Default is `[tcp, udp]` like in OpenWrt. `any` for everything |
| `src_ip`, `dest_ip` | Addresses, networks or ranges. IPv4 and IPv6 can be mixed, `!` negates |
| `src_port`, `dest_port` | Port, range (`6000-6010`), list or service name, `!` negates |
| `icmp_type` | Together with `proto: icmp` |
| `src_mac` | Source MAC address |
| `ipset` | Name of an ipset, `"!name"` negates, `"name dest"` matches the destination |
| `limit`, `limit_burst` | e.g. `10/minute`. `limit_burst` is the number of packets that may arrive at once, default is 5 or, for limits per second, the limit itself |
| `log`, `counter`, `enabled` | Boolean |
| `extra` | Raw nftables match, e.g. `ip dscp 0x10` |

A rule with addresses only ever applies to the address families that are present in **all** of its address lists, including the ipset. See [IPv4 and IPv6](#ipv4-and-ipv6).

### Predefined rules

These are defined in `nftables_rulesdefault`. They are what a host needs to get an address and to be reachable at all. `*` means every zone and devices without a zone.

| Name | From | To | Accepts |
| --- | --- | --- | --- |
| `Allow DHCPv4 client` | `*` | this host | UDP 68, IPv4 |
| `Allow DHCPv6 client` | `*` | this host | UDP 546 from link-local addresses |
| `Allow ping` | `*` | this host | IPv4 echo request, 1000/second |
| `Allow IGMP` | `*` | this host | IGMP |
| `Allow ICMPv6 input` | `*` | this host | Errors, echo request and reply, 1000/second |
| `Allow ICMPv6 neighbour discovery` | `*` | this host | Neighbour discovery, router advertisements |
| `Allow MLD` | `*` | this host | Multicast listener discovery |
| `Allow ICMPv6 SEND` | `*` | this host | Secure neighbour discovery |
| `Allow ICMPv6 multicast router discovery` | `*` | this host | Multicast router discovery |
| `Drop ICMPv6 redirect and node information input` | `*` | this host | nothing, it drops them |
| `Drop ICMPv6 experimental and unassigned input` | `*` | this host | nothing, it drops them |
| `Allow ICMPv6 forward` | `*` | `*` | Errors, echo request and reply, 1000/second |
| `Allow Mobile IPv6 forward` | `*` | `*` | Mobile IPv6, 1000/second |
| `Drop ICMPv6 forward` | `*` | `*` | nothing, it drops types that must not leave a site |
| `NEIGHBOURS DHCPv4 server`, `GUESTS DHCPv4 server`, `DMZ DHCPv4 server`, `MGMT DHCPv4 server` | the zone | this host | UDP 67, IPv4 |
| `NEIGHBOURS DHCPv6 server`, `GUESTS DHCPv6 server`, `DMZ DHCPv6 server`, `MGMT DHCPv6 server` | the zone | this host | UDP 547 from link-local addresses |

DNS is **not** included. If this host is the resolver of a zone with `input: "REJECT"`, add a rule for it. For the reasons behind the ICMPv6 rules see [ICMPv6 and RFC 4890](#icmpv6-and-rfc-4890).

Change or disable them by their name, see [the examples](#examples-groups-and-default-rules). `nftables_setdefaultrules: false` removes all of them.

### Examples: traffic to this host

`src` without `dest`:

```yaml
nftables_ruleshost:
  # open for everybody, IPv4 and IPv6
  "Web":
    src: "*"
    proto: "tcp"
    dest_port: [80, 443]
    target: "ACCEPT"
  # TCP and UDP is the default for proto
  "DNS from LAN":
    src: "LAN"
    dest_port: 53
    target: "ACCEPT"
  # IPv4 and IPv6 sources in one rule
  "PostgreSQL for the app servers":
    src: "*"
    src_ip: ["192.168.10.0/24", "2001:db8:10::/64"]
    proto: "tcp"
    dest_port: 5432
    target: "ACCEPT"
  # port range
  "Mosh":
    src: "WAN"
    proto: "udp"
    dest_port: "60000-61000"
    target: "ACCEPT"
  # everything from one address, all protocols
  "Monitoring may do anything":
    src: "MGMT"
    src_ip: "192.168.99.5"
    proto: "any"
    target: "ACCEPT"
  # protocol without ports
  "VRRP":
    family: "ipv4"
    src: "LAN"
    proto: "vrrp"
    target: "ACCEPT"
```

### Examples: forwarded traffic

`src` and `dest`. These are for routers and container hosts:

```yaml
nftables_ruleshost:
  # IPv6 needs no port forwarding, just a rule
  "HTTPS to the webserver":
    src: "WAN"
    dest: "DMZ"
    dest_ip: "2001:db8:20::80"
    proto: "tcp"
    dest_port: 443
    target: "ACCEPT"
  "Admin PC to MGMT":
    src: "LAN"
    src_ip: "192.168.1.50"
    dest: "MGMT"
    proto: "tcp"
    dest_port: [22, 443]
    target: "ACCEPT"
  # from any zone to any zone
  "Block SMB between all zones":
    src: "*"
    dest: "*"
    proto: "tcp"
    dest_port: 445
    target: "REJECT"
  # an exception from the default forwarding LAN -> WAN
  "Printer has no internet":
    src: "LAN"
    src_ip: "192.168.1.60"
    dest: "WAN"
    proto: "any"
    target: "REJECT"
```

### Examples: traffic from this host

`dest` without `src`. Only needed to restrict something, because `output` is `ACCEPT` by default:

```yaml
nftables_ruleshost:
  "Mail only through the relay":
    dest: "*"
    dest_ip: "!192.168.1.25"
    family: "ipv4"
    proto: "tcp"
    dest_port: 25
    log: true
    target: "REJECT"
```

### Examples: ICMP, limits, logging, ipsets

```yaml
nftables_ipsetshost:
  blocklist:
    entries: ["198.51.100.0/24", "203.0.113.66", "2001:db8:bad::/48"]
nftables_ruleshost:
  "Drop blocklist":
    src: "WAN"
    ipset: "blocklist"
    proto: "any"
    counter: true
    target: "DROP"
  # packets above the limit are not accepted by this rule and fall through to the next ones
  "WireGuard with a limit":
    src: "WAN"
    proto: "udp"
    dest_port: 51820
    limit: "100/second"
    limit_burst: 200
    target: "ACCEPT"
  "Log and reject telnet":
    src: "*"
    proto: "tcp"
    dest_port: 23
    log: true
    target: "REJECT"
  # answer IPv4 pings from MGMT only: switch off the default rule, add an own one
  "Allow ping":
    enabled: false
  "Ping from MGMT":
    family: "ipv4"
    src: "MGMT"
    proto: "icmp"
    icmp_type: "echo-request"
    target: "ACCEPT"
```

### Examples: groups and default rules

```yaml
nftables_rulesgroup:
  all:
    # switch off a default rule
    "Allow IGMP":
      enabled: false
    # change a single attribute of a default rule
    "Allow ping":
      limit: "10/second"
  apps_mariadb_server:
    "MariaDB":
      src: "*"
      src_ip: "192.168.10.0/24"
      proto: "tcp"
      dest_port: 3306
      target: "ACCEPT"
nftables_ruleshost:
  # same name as in the group: this host accepts one more network
  "MariaDB":
    src_ip: ["192.168.10.0/24", "192.168.11.0/24"]
```

### Order matters

The first matching rule decides. Rules with `src: "*"` are evaluated before the rules of a zone, so a rule for `WAN` can not take back what a rule for `*` has accepted already. Rules of a zone are evaluated before its forwardings and policies, that is why the printer in the example above is blocked although `LAN` may access `WAN`.

```yaml
nftables_ruleshost:
  "Except this one":
    src: "WAN"
    src_ip: "203.0.113.66"
    proto: "tcp"
    dest_port: 8443
    target: "DROP"
  "Everybody else":
    src: "WAN"
    proto: "tcp"
    dest_port: 8443
    target: "ACCEPT"
```

## ICMPv6 and RFC 4890

The default rules follow [RFC 4890](https://www.rfc-editor.org/rfc/rfc4890), for traffic to this host (section 4.4) as well as for forwarded traffic (section 4.3):

| Types | To this host | Forwarded |
| --- | --- | --- |
| 1 - 4 errors, 128 / 129 echo | accepted, up to 1000/second | accepted, up to 1000/second |
| 133 - 136, 141, 142 neighbour discovery, 148, 149 SEND | accepted with hop limit 255 | policy |
| 130 - 132, 143 MLD | accepted from link-local addresses | policy |
| 151 - 153 multicast router discovery | accepted from link-local addresses with hop limit 1 | policy |
| 144 - 147 Mobile IPv6 | policy | accepted, up to 1000/second |
| 137 redirect | dropped | policy |
| 139, 140 node information | dropped | dropped |
| 138 router renumbering | policy | dropped |
| 100, 101, 127, 200, 201, 255 experimental, extension | dropped | dropped |
| other unassigned informational types | dropped | policy |
| 150 Seamoby, unassigned errors | policy | policy |

*policy* means that the zones and forwardings decide, like for any other traffic.

Errors that belong to a known connection are always accepted and are not subject to the limit. ICMPv6 is exempt from `nftables_default_drop_invalid`, because connection tracking considers several of these types invalid.

RFC 4890 lists errors and echo as "Traffic That Must Not Be Dropped", for forwarded traffic as well (section 4.3.1). So IPv6 ping passes between **all** zones, also from `WAN` to `LAN`, no matter what zones, forwardings and rules of a zone say. IPv4 ping is only forwarded where the zones allow it.

To forward IPv4 ping everywhere, too:

```yaml
nftables_ruleshost:
  "Ping everywhere":
    src: "*"
    dest: "*"
    proto: "icmp"
    icmp_type: "echo-request"
    target: "ACCEPT"
```

The other way round, against the RFC: the zones decide about IPv6 ping like they do for IPv4. Your list replaces the default one, so keep the errors in it, IPv6 does not work without them:

```yaml
nftables_ruleshost:
  "Allow ICMPv6 forward":
    icmp_type: ["destination-unreachable", "packet-too-big", "time-exceeded", "parameter-problem"]
```

All of these are default rules and can be changed by their name, see `nftables_rulesdefault`. Examples:

```yaml
nftables_ruleshost:
  # no Mobile IPv6 on this site
  "Allow Mobile IPv6 forward":
    enabled: false
  # a busy router
  "Allow ICMPv6 forward":
    limit: "10000/second"
```

With `nftables_setdefaultrules: false` you have to take care of ICMPv6 yourself.

## Redirects

DNAT sends incoming connections to another host or port. SNAT gives outgoing connections a fixed source address, for general masquerading use `masq` of the zone.

| Attribute | DNAT (default) | SNAT |
| --- | --- | --- |
| `target` | `DNAT` | `SNAT`, mandatory |
| `src` | Zone the connection comes from, mandatory | - |
| `src_ip` | Limit to source addresses | Internal addresses, mandatory |
| `src_dip` | Limit to one public address of this host per family | New source address, one per family, mandatory |
| `src_dport` | Public port, range or several ports separated by a space, mandatory | - |
| `dest` | Zone of the target, mandatory with `dest_ip` | Zone the connection leaves to, mandatory |
| `dest_ip` | Target address, one per family. Without it the connection goes to this host | Limit to destination addresses |
| `dest_port` | Target port, default is the public port. Mandatory without `dest_ip` | Limit to a destination port |
| `proto` | Default `[tcp, udp]` | Default is any |
| `reflection_subnets` | Networks that may use the public address from inside | - |
| `family` | `ipv4`, `ipv6` or `any` (default) | the same |
| `counter`, `enabled` | Boolean | Boolean |

For IPv4 and IPv6 write one address of each family into `dest_ip` and `src_dip`. A redirect with an address of one family only does not exist for the other one, see [IPv4 and IPv6](#ipv4-and-ipv6).

```yaml
nftables_redirectshost:
  "Webserver":
    src: "WAN"
    src_dport: 8080
    dest: "LAN"
    dest_ip: ["192.168.1.10", "2001:db8:1::10"]
    dest_port: 80                             # optional
    proto: "tcp"
  "SSH on another port":                      # no dest_ip: redirect to this host
    src: "WAN"
    src_dport: 2222
    dest_port: 22
    proto: "tcp"
  "Mailserver has its own address":
    target: "SNAT"
    dest: "WAN"
    src_ip: ["192.168.1.25", "2001:db8:1::25"]
    src_dip: ["203.0.113.25", "2001:db8:a::25"]
```

```yaml
nftables_redirectshost:
  # several ports, the target uses the same ones
  "Mail":
    src: "WAN"
    src_dport: "25 465 993"
    dest: "DMZ"
    dest_ip: "192.168.20.25"
    proto: "tcp"
  # a range, only for one customer
  "Game server":
    src: "WAN"
    src_ip: ["203.0.113.0/24"]
    src_dport: "27000-27100"
    dest: "DMZ"
    dest_ip: "192.168.20.30"
    proto: "udp"
  # clients in LAN can use the public address as well
  "Cloud":
    src: "WAN"
    src_dip: ["198.51.100.10", "2001:db8:a::10"]
    src_dport: 443
    dest: "LAN"
    dest_ip: ["192.168.1.10", "2001:db8:1::10"]
    proto: "tcp"
    reflection_subnets: ["192.168.1.0/24", "2001:db8:1::/64"]
```

Only the DNAT target is opened, nothing else in the zone. Without `src_dip` a redirect applies to all addresses of this host.

`reflection_subnets` needs `src_dip`. The target sees the address of this host instead of the one of the client then. This differs from OpenWrt, where reflection is on by default.

## ipsets

Named lists of addresses that can be used by several rules.

| Attribute | Description |
| --- | --- |
| `family` | `ipv4`, `ipv6` or `any` (default) |
| `entries` | Addresses, networks or ranges, both families can be mixed. May only be empty if `family` is `ipv4` or `ipv6` |
| `comment` | Text |

```yaml
nftables_ipsetsgroup:
  all:
    trusted:
      entries: ["2001:db8:1::/48", "2001:db8:2::/48", "192.0.2.0/24"]
      comment: "Our sites"
nftables_ruleshost:
  "Node exporter from our sites":
    src: "*"
    ipset: "trusted"
    proto: "tcp"
    dest_port: 9100
    target: "ACCEPT"
```

nftables has no sets with mixed families, so there is one set per family: `trusted_v4` and `trusted_v6`. Use these names in [raw nftables code](#raw-nftables-code).

Every change of the ruleset replaces the ipsets with the entries from Ansible. Entries that were added on the host with `nft` are lost.

## Lockout protection

SSH (`nftables_management_port`, default `ansible_port` or 22) is accepted from the addresses in `nftables_management_src` before any other rule. Use fixed addresses or networks that include the Ansible controller.

If the list is empty the role stops before it changes anything and tells you which address Ansible connects from. If you prefer to handle SSH with your own rules, switch this one off:

```yaml
nftables_management_enabled: false
nftables_ruleshost:
  "SSH from MGMT":
    src: "MGMT"
    proto: "tcp"
    dest_port: 22
    target: "ACCEPT"
```

Zones with `input: "ACCEPT"`, like the predefined `LAN`, can reach SSH as well.

If `ansible_port` is not the port sshd listens on, e.g. because of a port forwarding, set `nftables_management_port`.

After loading a ruleset, Ansible drops its connection and opens a new one. If that fails, the host restores the previous ruleset after `nftables_rollback_timeout` seconds (default 60). The new one is only stored for the next boot after the connection succeeded.

## Containers

An accept in one nftables table does not overrule a reject in another one, so container networks need a zone:

```yaml
nftables_zoneshost:
  WAN:
    devices: ["eth0"]
    accept_dnat: true       # published ports
  CONTAINERS:
    devices: ["podman*"]    # docker: ["docker0", "br-*"]
    input: "REJECT"
    forward: "ACCEPT"
    output: "ACCEPT"
nftables_forwardingshost:
  - src: "CONTAINERS"
    dest: "WAN"
nftables_ruleshost:
  "Container DNS":
    src: "CONTAINERS"
    dest_port: 53
    target: "ACCEPT"
```

With `accept_dnat` every published port is reachable from that zone.

### Containers without firewall rules of podman

With `podman_firewall_driver: "none"` in [ansible_podman](../ansible_podman/README.md#firewall) this role does everything. Outgoing connections are masqueraded by `WAN`, published ports are redirects to the fixed address of the container:

```yaml
podman_firewall_driver: "none"
podman_networks:
  - name: "podmannet0"
    driver: "bridge"
    ipv6: true
    net_config:
      - {subnet: "10.99.7.0/24", gateway: "10.99.7.1"}
      - {subnet: "fd00:7::/64", gateway: "fd00:7::1"}
nftables_zoneshost:
  WAN:
    devices: ["eth0"]
  CONTAINERS:
    devices: ["podman*"]
    input: "REJECT"
    forward: "ACCEPT"
    output: "ACCEPT"
nftables_forwardingshost:
  - src: "CONTAINERS"
    dest: "WAN"
nftables_ruleshost:
  "Container DNS":
    src: "CONTAINERS"
    dest_port: 53
    target: "ACCEPT"
nftables_redirectshost:
  "Webserver":
    src: "WAN"
    src_dport: 443
    dest: "CONTAINERS"
    dest_ip: ["10.99.7.10", "fd00:7::10"]
    proto: "tcp"
```

`accept_dnat` is not needed here.

## Logging

`nftables_default_log` decides globally if packets that are rejected or dropped by a policy are logged. `log` of a zone overrides it in both directions:

| `nftables_default_log` | `log` of the zone | Logged |
| --- | --- | --- |
| `true` (default) | not set | yes |
| `true` | `false` | no |
| `false` | not set | no |
| `false` | `true` | yes |

Log everything except the noise from the internet:

```yaml
nftables_default_log: true
nftables_zoneshost:
  WAN:
    devices: ["eth0"]
    log: false
  LAN:
    devices: ["eth1"]
```

Log nothing except what guests are trying to do:

```yaml
nftables_default_log: false
nftables_zoneshost:
  WAN:
    devices: ["eth0"]
  GUESTS:
    devices: ["eth0.30"]
    log: true
```

The messages are in the kernel log, `journalctl -k`. The prefix tells which policy it was:

| Prefix | Meaning | Decided by |
| --- | --- | --- |
| `reject WAN in: ` | from `WAN` to this host | `log` of `WAN` |
| `reject WAN forward: ` | from `WAN` to another zone | `log` of `WAN`, the zone the packet comes from |
| `reject WAN out: ` | from this host to `WAN`, or between two devices of `WAN` | `log` of `WAN` |
| `reject input: `, `reject forward: `, `reject output: ` | device without a zone | `nftables_default_log` |

With the policy `DROP` they start with `drop`. Every log statement is limited to `nftables_log_limit`, `10/minute` by default, so not every packet shows up in the log. That keeps a flood of packets from filling the disk and slowing the firewall down.

For complete statistics set it far above what is normal, e.g. `1000/second`. Limits per second also apply to packets that arrive at once, others only allow 5 of them. `""` removes the limit, then every packet of an attack is written to the log as well.

Packets that are rejected or dropped by a **rule** are not affected, set `log: true` for the rule. The only exception are rules with `dest` set to a zone and the target `REJECT` or `DROP`: they use the policy chain of that zone and are logged if the zone is. Invalid packets are dropped without a log message.

## Global settings

| Variable | Default | Description |
| --- | --- | --- |
| `nftables_table` | `mmn` | Name of the nftables table. After changing it delete the old one with `nft delete table inet mmn`, it stays active otherwise |
| `nftables_default_input` | `REJECT` | Policy for traffic to this host that belongs to no zone |
| `nftables_default_forward` | `REJECT` | Policy for forwarded traffic that nothing else has accepted |
| `nftables_default_output` | `ACCEPT` | Policy for traffic from this host that belongs to no zone |
| `nftables_default_drop_invalid` | `true` | Drop packets that connection tracking considers invalid, except ICMPv6 |
| `nftables_default_tcp_reject_code` | `tcp-reset` | Answer of `REJECT` for TCP |
| `nftables_default_any_reject_code` | `port-unreachable` | Answer of `REJECT` for everything else |
| `nftables_default_synflood_protect` | `false` | Limit new TCP connections to this host. The limit is for all clients together |
| `nftables_default_synflood_rate` | `25/second` | Raise it before enabling the protection on a busy server |
| `nftables_default_synflood_burst` | `50` | |
| `nftables_default_log` | `true` | Log rejected and dropped packets, see [Logging](#logging) |
| `nftables_log_limit` | `10/minute` | Limit of every log statement, `""` logs every packet |
| `nftables_management_enabled` | `true` | See [Lockout protection](#lockout-protection) |
| `nftables_management_src` | `[]` | Who may use SSH, mandatory |
| `nftables_management_port` | `ansible_port` or `22` | |
| `nftables_rollback_timeout` | `60` | Seconds, at least 20 |
| `nftables_disable_conflicting` | `true` | Stop and disable firewalld and ufw |
| `nftables_setdefaultzones` | `true` | Use the [predefined zones](#predefined-zones) and the predefined forwarding |
| `nftables_setdefaultrules` | `true` | Use the [predefined rules](#predefined-rules) |
| `nftables_includes` | `[]` | See [Raw nftables code](#raw-nftables-code) |

`mmn_verbose: true` prints the merged zones, rules, forwardings, redirects and ipsets. That helps if a group variable does not end up on the host as expected.

## Raw nftables code

For everything this role has no attribute for:

| Attribute | Description |
| --- | --- |
| `name` | Shown as comment |
| `position` | `chain-pre`, `chain-post`, `table-pre`, `table-post`, `ruleset-pre` or `ruleset-post`, mandatory |
| `chain` | Mandatory for `chain-pre` and `chain-post` |
| `content` | The code |
| `path` | Instead of `content`: a file on the host. It has to exist at boot, otherwise no ruleset is loaded |

Traffic of a zone does not reach `chain-post` of `input` and `forward`, use the chain of the zone for that. Chains: `input`, `forward`, `output`, `dstnat`, `srcnat`, `mangle_forward`, and for every active zone `input_ZONE`, `forward_ZONE`, `output_ZONE`, `dstnat_ZONE` and `srcnat_ZONE`.

```yaml
nftables_includes:
  - name: "Drop telnet early"
    position: "chain-pre"
    chain: "input_WAN"
    content: "tcp dport 23 drop"
  - name: "Count traffic of a host"
    position: "table-pre"
    content: |
      counter printer {
        comment "Traffic of the printer"
      }
  - name: "Use the counter"
    position: "chain-pre"
    chain: "forward"
    content: 'ip saddr 192.168.1.60 counter name "printer"'
```

## Distributions

These variables depend on the distribution and are set in `vars/`. The first file that exists is used: `<distribution>.yml`, `<os_family>.yml`, `default.yml`. With `default.yml` the role prints a warning.

| Variable | Example (Debian) | Description |
| --- | --- | --- |
| `nftables_packages` | `["nftables"]` | Installed by `ansible_packages` |
| `nftables_servicename` | `nftables` | |
| `nftables_binpath` | `/usr/sbin/nft` | |
| `nftables_mainconf` | `/etc/nftables.conf` | File that the service loads at boot |
| `nftables_pathconfig` | `/etc/nftables` | Directory for the files of this role |
| `nftables_fileowner`, `nftables_filegroup` | `root` | |
| `nftables_conflicting_services` | `["ufw", "firewalld"]` | Used by `nftables_disable_conflicting` |

They have a higher precedence than host_vars and group_vars. To change one, edit or add a file in `vars/`, or use extra vars.

## Files on the host

| File | Content |
| --- | --- |
| `/etc/nftables/mmn.nft` | Active ruleset |
| `/etc/nftables/mmn.candidate` | Last rendered ruleset |
| `nftables_mainconf`, e.g. `/etc/nftables.conf` on Debian or `/etc/sysconfig/nftables.conf` on Fedora | Loads the active ruleset at boot. A previous file is kept as backup, but not loaded anymore |

The role enables `nftables.service` for the next boot but does not start it, so it may be shown as inactive until then. Do not start, stop, restart or reload it by hand: depending on the distribution this flushes **all** tables, including those of fail2ban and podman. To load the ruleset again use `nft -f /etc/nftables/mmn.nft`.

## Migration

The former version of this role had modes (`nftablesmode`) and different variables. They are not supported anymore. If only old variables are defined the role stops with an error. The live ruleset of the old version is removed after the new one was applied.

| Old | New |
| --- | --- |
| `nftablesmode` | not needed |
| `nftablespolicy: "reject"` | `nftables_default_input`, `input` of a zone |
| `nftableslogging` | `log` of a zone or rule |
| `nftablesopenhost` | `nftables_ruleshost` |
| `nftablesopengroup` | `nftables_rulesgroup` |
| `nftables_masks` | zones `WAN` and `LAN` |
| `nftables_forward` | `nftables_ruleshost` with `src` and `dest` |
| `nftables_dnat` | `nftables_redirectshost` |
| `nftables_allow_inbound: true` | a forwarding from `WAN` to `LAN` |
| `ansibleip`, `ansibleip6` | `nftables_management_src` |

Rule attributes: `dport` -> `dest_port`, `sport` -> `src_port`, `saddr` -> `src_ip`, `daddr` -> `dest_ip`, `inif` -> `src` (a zone), `comment` -> name of the rule, `family: 46` -> omit, `proto: tcpudp` -> omit, `"{ a, b }"` -> a real list.

## Tests

Details and how to write your own scenario: [tests/README.md](tests/README.md).

- `tests/container.sh` runs the next three in rootless podman containers and needs nothing but podman. It covers the nft versions of Debian trixie, bookworm and Ubuntu 24.04, or only the ones you name: `tests/container.sh trixie`.
- `tests/flows.py` compares a declarative list of flows with what the firewall really does, including DNAT, SNAT and masquerading, always for IPv4 and IPv6.
- `tests/readme.sh` renders every example of this README and checks it with nft. It also fails if a variable, attribute, predefined zone or predefined rule is not documented.
- `tests/packets.sh` sends real packets through rendered rulesets in network namespaces, no root needed.
- `tests/lifecycle.sh debian ubuntu fedora rocky alpine arch suse` runs the role in podman containers: idempotency, rollback after a real SSH lockout, reboot and migration.
