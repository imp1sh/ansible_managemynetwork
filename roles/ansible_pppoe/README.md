# ansible_pppoe

Dials in to the internet with PPPoE, e.g. through a DSL modem in bridge mode. It uses [pppd](https://ppp.samba.org/) and the PPPoE support of the kernel.

This role brings up the connection and nothing else:

| Task | Role |
|------|------|
| VLAN below the connection, delegated IPv6 prefix, addresses of the router | [ansible_systemd_networkd](../ansible_systemd_networkd/README.md) |
| IP forwarding | [ansible_sysctl](../ansible_sysctl/README.md) |
| Firewall, masquerading, MSS clamping | [ansible_nftables](../ansible_nftables/README.md) |
| Router advertisements | [ansible_radvd](../ansible_radvd/README.md) |
| PPPoE on OpenWrt | [ansible_openwrtnetwork](../ansible_openwrtnetwork/README.md) |

## Quickstart

```yaml
pppoe_connectionshost:
  wan:
    device: "eno1.7"
    username: "user@provider.example"
    password: !vault |
      ...
```

This creates the interface `pppoe-wan` and the service `pppoe@wan`. The device has to exist by then, so run `ansible_systemd_networkd` first.

## Connections

| Attribute | Default | Description |
|-----------|---------|-------------|
| `device` | — | Network device the modem is connected to, or a VLAN on top of it |
| `username`, `password` | — | Credentials of the provider |
| `ifname` | `pppoe-<name>` | Name of the interface, 15 characters at most |
| `mtu` | `1492` | Up to `1500` if modem and provider support RFC 4638. The device needs an MTU that is larger by 8 in that case |
| `ipv6` | `true` | Negotiate IPv6 |
| `defaultroute` | `true` | Set the IPv4 default route. An existing one is **not** replaced, so there must not be another uplink, e.g. with DHCP |
| `lcp_echo_interval`, `lcp_echo_failure` | `10`, `3` | The line is considered dead after this many unanswered requests |
| `holdoff` | `10` | Seconds before the next attempt |
| `options` | `[]` | Additional lines for pppd, see [pppd(8)](https://manpages.debian.org/stable/ppp/pppd.8.en.html) |
| `state` | `present` | `absent` disconnects and removes the configuration |

| Variable | Description |
|----------|-------------|
| `pppoe_connectionshost` | Connections of the host |
| `pppoe_connectionsgroup` | Connections of groups. The keys are names of Ansible groups, `all` is valid as well |
| `pppoe_connectiondefault` | Attributes of every connection |
| `mmn_verbose` | Print the merged connections without the password |

Precedence: default < group < host. Dictionaries are merged, lists are replaced.

## systemd-networkd

networkd creates the VLAN and takes care of IPv6 as soon as the interface shows up:

```yaml
systemd_networkd_netdev:
  "eno1.7":
    - NetDev:
        - Name: "eno1.7"
        - Kind: "vlan"
    - VLAN:
        - Id: "7"
systemd_networkd_network:
  eno1:
    - Match:
        - Name: "eno1"
    # The network of this host is complete without the internet, do not wait during boot
    - Link:
        - RequiredForOnline: "no"
    - Network:
        - VLAN: "eno1.7"
        - LinkLocalAddressing: "no"
        - IPv6AcceptRA: "no"
  "eno1.7":
    - Match:
        - Name: "eno1.7"
    - Link:
        - RequiredForOnline: "no"
    - Network:
        - LinkLocalAddressing: "no"
        - IPv6AcceptRA: "no"
  pppoe-wan:
    - Match:
        - Name: "pppoe-wan"
    - Link:
        - RequiredForOnline: "no"
    - Network:
        - DHCP: "ipv6"
        - IPv6AcceptRA: "yes"
        # Or a restart of networkd removes the IPv4 address and the default route
        - KeepConfiguration: "yes"
    - DHCPv6:
        - PrefixDelegationHint: "::/56"
        - WithoutRA: "solicit"
  lan:
    - Match:
        - Name: "enp2s0"
    - Network:
        - DHCPPrefixDelegation: "yes"
    - DHCPPrefixDelegation:
        - UplinkInterface: "pppoe-wan"
        - SubnetId: "1"
```

## Firewall

Put the interface into the zone `WAN`, not the device below it:

```yaml
nftables_zoneshost:
  WAN:
    devices: ["pppoe-wan"]
```

The rules belong to the name of the interface, so they apply again after every dial-in.

## Behaviour

- pppd dials again on its own if the line is dead or the provider hangs up, without a limit. It also keeps trying after wrong credentials.
- The unit comes from this role. The one of the distribution gives up for good if the device shows up too late during boot.
- **Changes are applied at the end of the play.** That interrupts the connection for a few seconds and the provider may assign other addresses and another prefix.
- pppd checks the configuration before it is written. If there is a mistake, the play stops and the connection stays as it is.
- DNS servers of the provider are not requested with IPv4.
- To get rid of a connection set its `state` to `absent`. If you only remove it from the inventory, it stays.

## Platforms

Debian 13. There is no container mode, because without this connection no image could be downloaded. There is no imagebuilder support, on OpenWrt use `ansible_openwrtnetwork`.

## Tests

`bash tests/lifecycle.sh` runs the role in a virtual machine against a simulated provider. It needs podman and `/dev/kvm`, but not root.

## License

BSD-3-Clause
