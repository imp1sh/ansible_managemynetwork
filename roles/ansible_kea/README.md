# ansible_kea

Installs and configures [ISC Kea](https://www.isc.org/kea/): the DHCPv4 server, the DHCPv6 server and optionally the server for DNS updates (DDNS).

This role hands out leases and nothing else:

| Task | Role |
|------|------|
| Addresses of the router itself, prefix delegation from the provider | [ansible_systemd_networkd](../ansible_systemd_networkd/README.md) |
| Router advertisements | [ansible_radvd](../ansible_radvd/README.md) |
| IP forwarding | [ansible_sysctl](../ansible_sysctl/README.md) |
| Firewall | [ansible_nftables](../ansible_nftables/README.md) |
| DHCP on OpenWrt | [ansible_openwrtdhcp](../ansible_openwrtdhcp/README.md) |

## Quickstart

```yaml
kea_dhcp4_subnetshost:
  LAN:
    id: 1
    subnet: "192.168.1.0/24"
    interface: "eth1"
    pools:
      - pool: "192.168.1.100 - 192.168.1.199"
    option-data:
      - name: "routers"
        data: "192.168.1.1"
      - name: "domain-name-servers"
        data: "192.168.1.1"
    reservations:
      - hostname: "printer"
        hw-address: "00:00:5e:00:53:01"
        ip-address: "192.168.1.50"
```

The name of the subnet (`LAN`) is only used by Ansible. Everything below it is passed on to Kea as it is, so all parameters of the Kea manual can be used: [DHCPv4](https://kea.readthedocs.io/en/stable/arm/dhcp4-srv.html), [DHCPv6](https://kea.readthedocs.io/en/stable/arm/dhcp6-srv.html), [DDNS](https://kea.readthedocs.io/en/stable/arm/ddns.html). Mind the version of your distribution, some parameters have been renamed in Kea 3.

- **`id`** is mandatory and has to be unique. Leases belong to it, so never change or reuse it.
- **`interface`** is the interface the subnet is connected to. Kea listens on the interfaces of all subnets. Only set `interfaces-config.interfaces` in the options if that does not fit, e.g. for subnets behind a relay.

## Variables

| Default | Group | Host | Content |
|---------|-------|------|---------|
| — | `kea_dhcp4_subnetsgroup` | `kea_dhcp4_subnetshost` | DHCPv4 subnets |
| `kea_dhcp4_optionsdefault` | `kea_dhcp4_optionsgroup` | `kea_dhcp4_optionshost` | Everything else in `Dhcp4` |
| — | `kea_dhcp6_subnetsgroup` | `kea_dhcp6_subnetshost` | DHCPv6 subnets |
| `kea_dhcp6_optionsdefault` | `kea_dhcp6_optionsgroup` | `kea_dhcp6_optionshost` | Everything else in `Dhcp6` |
| — | `kea_ddns_optionsgroup` | `kea_ddns_optionshost` | `DhcpDdns` |

| Variable | Default | Description |
|----------|---------|-------------|
| `kea_restart_on_failure` | `true` | Let systemd restart a server that has failed. Kea refuses to start as long as an interface does not exist, which can happen during boot |
| `mmn_verbose` | `false` | Print the merged DHCP configuration |

A server is installed and started as soon as it has options or subnets of a group or the host. If it has none (anymore) but another one does, it is stopped and disabled. Without any configuration at all the role does nothing.

### Groups

The keys of the group variables are names of Ansible groups, `all` is valid as well. Precedence: default < group < host. Dictionaries are merged, lists are replaced:

```yaml
kea_dhcp4_optionsgroup:
  routers:
    valid-lifetime: 43200
    option-data:
      - name: "domain-name"
        data: "example.org"
```

### Defaults

- `authoritative: true` for DHCPv4: clients that ask for an address of another network get a refusal at once and do not have to wait for a timeout. Set it to `false` if there is another DHCP server in the same network.
- Interfaces without a link or a usable address are tried again every 10 seconds, without an end. Kea logs a warning each time.

## DHCPv6

DHCPv6 can not announce a default gateway, that is only possible with router advertisements. Clients also need the *managed* flag in there to ask for an address at all: `AdvManagedFlag: true` in [ansible_radvd](../ansible_radvd/README.md).

Kea needs fixed prefixes. If your provider delegates a prefix that changes, only use DHCPv6 for your [ULA](https://www.rfc-editor.org/rfc/rfc4193) prefix and leave the public one to SLAAC:

```yaml
kea_dhcp6_subnetshost:
  LAN:
    id: 1
    subnet: "fd00:1::/64"
    interface: "eth1"
    pools:
      - pool: "fd00:1::1000 - fd00:1::1fff"
```

Android does not request addresses with DHCPv6, so keep SLAAC enabled for networks with such devices.

## DNS updates

```yaml
kea_ddns_optionshost:
  tsig-keys:
    - name: "kea"
      algorithm: "HMAC-SHA256"
      secret: "{{ vault_kea_tsig }}"
  forward-ddns:
    ddns-domains:
      - name: "lan.example.org."
        key-name: "kea"
        dns-servers:
          - ip-address: "192.168.1.1"

kea_dhcp4_optionshost:
  dhcp-ddns:
    enable-updates: true
  ddns-qualifying-suffix: "lan.example.org."
```

The configuration of this server never shows up in the output of `--diff`. That is not the case for passwords of a lease database in the DHCP options.

## Firewall

The predefined zones of `ansible_nftables` already accept DHCP, apart from `WAN`. Zones of your own need a rule for UDP 547 from `fe80::/10`. Kea receives DHCPv4 requests of directly connected clients with raw sockets, in front of the firewall. So a missing rule does not stop DHCPv4, only not listening on the interface does.

## Behaviour

- Every configuration is checked by Kea itself before it becomes active. If there is a mistake, the play stops and the server keeps running with the former configuration. The rejected one is in `/etc/kea/*.conf.candidate`.
- The interfaces have to exist by then, so run `ansible_systemd_networkd` first.
- Changes restart the server. Leases are kept.
- Packages are installed through `ansible_packages`, but only if something is missing. So changes are possible while the uplink is down.
- No control socket is configured, because its syntax depends on the version. Add `control-socket` (Kea 2) or `control-sockets` (Kea 3) to the options if you need one.

## Platforms

| Platform | Kea |
|----------|-----|
| Debian 12 | 2.2 |
| Debian 13 | 2.6 |
| Debian 13 with trixie-backports | 3.0 |

The role installs whatever version apt prefers. To get Kea 3 on Debian 13, set up backports and pin `kea*`. There is no imagebuilder support, on OpenWrt use `ansible_openwrtdhcp`.

## Tests

`bash tests/lifecycle.sh` runs the role against podman containers with all three versions and lets a client ask for leases.

## License

BSD-3-Clause
