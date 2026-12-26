# ansible_radvd

Sends IPv6 router advertisements with [radvd](https://radvd.litech.org/), so that clients get a default route, addresses (SLAAC) and DNS servers.

| Task | Role |
|------|------|
| Addresses of the router itself, prefix delegation from the provider | [ansible_systemd_networkd](../ansible_systemd_networkd/README.md) |
| IP forwarding | [ansible_sysctl](../ansible_sysctl/README.md) |
| DHCPv4 and DHCPv6 | [ansible_kea](../ansible_kea/README.md) |
| Firewall | [ansible_nftables](../ansible_nftables/README.md) |
| Router advertisements on OpenWrt | [ansible_openwrtdhcp](../ansible_openwrtdhcp/README.md) |

Do not set `IPv6SendRA` in systemd-networkd for the same interface.

## Quickstart

```yaml
radvd_interfaceshost:
  eth1:
    prefix:
      "::/64": {}
    RDNSS: ["fd00:1::1"]
    DNSSL: ["example.org"]
```

`::/64` stands for all prefixes the interface has, apart from link-local ones. If your provider delegates a prefix that changes, the new one is announced without another run of Ansible.

If clients should also get an address from a DHCPv6 server, add `AdvManagedFlag: true` and `AdvOtherConfigFlag: true`.

## Interfaces

All names are those of [radvd.conf(5)](https://manpages.debian.org/stable/radvd/radvd.conf.5.en.html). `true` and `false` become `on` and `off`.

```yaml
radvd_interfaceshost:
  eth1:
    AdvLinkMTU: 1400
    # with options of their own: prefix, route, nat64prefix, abro
    prefix:
      "2001:db8:1::/64":
        AdvAutonomous: false
    route:
      "fd00:2::/48":
        AdvRoutePreference: "high"
    # a list, or a dictionary if you need options: RDNSS, DNSSL
    RDNSS:
      entries: ["fd00:1::53", "fd00:1::54"]
      AdvRDNSSLifetime: 600
    # simple lists: clients, AdvRASrcAddress, autoignoreprefixes
    autoignoreprefixes: ["fd00:9::/64"]
```

Which options exist depends on the version, Debian 12 comes with radvd 2.19 and does not know all of the current ones.

## Variables

| Variable | Default | Description |
|----------|---------|-------------|
| `radvd_interfaceshost` | `{}` | Interfaces of the host |
| `radvd_interfacesgroup` | `{}` | Interfaces of groups. The keys are names of Ansible groups, `all` is valid as well |
| `radvd_interfacedefault` | `AdvSendAdvert: true`, `MaxRtrAdvInterval: 200` | Options of every interface |
| `radvd_prefixdefault` | `AdvPreferredLifetime: 2700`, `AdvValidLifetime: 5400` | Options of every prefix |
| `mmn_verbose` | `false` | Print the merged interfaces |

Precedence: default < group < host. Dictionaries are merged, lists are replaced.

The lifetimes are those of [RFC 9096](https://www.rfc-editor.org/rfc/rfc9096). If the provider replaces a prefix, radvd announces the new one but does not withdraw the old one. Clients may still use it for up to 45 minutes. With the defaults of radvd that would be up to 4 hours.

## Behaviour

- radvd checks a new configuration before it is written. If there is a mistake, the play stops and radvd keeps running with the former one.
- Changes are applied with a reload. A restart would make all clients drop their default route.
- An interface that does not exist or has no link is ignored until that changes. So a typo in its name goes unnoticed.
- Without any interface in the inventory the role does nothing, stop the service yourself in that case.

## Platforms

Debian 12 and 13. There is no imagebuilder support, on OpenWrt use `ansible_openwrtdhcp`.

## Tests

`bash tests/lifecycle.sh` runs the role against podman containers with a client that is plugged in later.

## License

BSD-3-Clause
