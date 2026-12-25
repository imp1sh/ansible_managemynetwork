# ansible_systemd_networkd

Configures systemd-networkd network interfaces, links, and netdevs (including
WireGuard) from simple dictionary variables. Deploys automatic DNS endpoint
management for WireGuard interfaces with dynamic endpoints.

## Origin

Forked from [stackhpc/ansible-role-systemd-networkd](https://github.com/stackhpc/ansible-role-systemd-networkd),
which itself adapts code from the [OpenStack ansible-role-systemd_networkd](https://github.com/openstack/ansible-role-systemd_networkd).
Original BSD-3-Clause license retained. Attribution: Anthony Ruhier, StackHPC Ltd,
OpenStack Foundation.

## Enhancements over upstream

### WireGuard endpoint DNS management

When a WireGuard `.netdev` specifies an `Endpoint` as a hostname (not an IP),
systemd-networkd resolves it **once** at interface creation time and never
updates it. This causes two problems:

1. **Boot race**: WG interface comes up before DNS is available — endpoint
   stays unresolved permanently, tunnel never connects.
2. **Dynamic endpoint**: server IP changes, DNS updates, but networkd keeps
   sending to the old cached IP forever.

This role detects WireGuard interfaces with hostname-based endpoints (any number
of peers per interface), installs `wireguard-tools` for them and
deploys two mechanisms per interface:

#### Boot refresh (`wg-endpoint-refresh-<iface>.service`)

A oneshot service that waits up to 30 seconds per hostname for DNS to become available
after boot, then runs the watcher script below once to set the endpoint. The role
enables it but does not start it. Ordered after `systemd-networkd-wait-online.service`.

#### Periodic DNS watcher (`wg-endpoint-watch-<iface>.timer`)

A timer that fires every `systemd_networkd_wireguard_watch_interval` seconds
(default 300). Runs a script that:
1. Resolves the endpoint hostname of every such peer via `getent`
2. Compares to the current `wg show` endpoint IP
3. Updates the peer with `wg set` only when the IP actually changed

No interface restart, no tunnel flap, no needless reconfigure cycles. The
watcher is silent when the endpoint is unchanged.

`<iface>` is the `Name` from the `NetDev` section, or the dictionary key if there is
no `Name`. Files of interfaces that no longer need them are removed.

Disable both, and remove what was deployed earlier, with:
```yaml
systemd_networkd_wireguard_refresh: false
```

Tune the watch interval:
```yaml
systemd_networkd_wireguard_watch_interval: 120
```

## Behaviour

The role does nothing and prints a message when `systemd_networkd_link`,
`systemd_networkd_netdev` and `systemd_networkd_network` are all empty.
Otherwise it deploys the configuration and starts systemd-networkd first, and only
then disables ifupdown, so a failure in between does not cut off the host.

Packages are installed through `ansible_packages`, but only if something is missing.
A host with broken DNS can therefore still be repaired with this role.

## Platforms

| Platform | Notes |
|----------|-------|
| Debian 12, 13 | ifupdown is disabled if present |
| Ubuntu 24.04 | |
| Fedora | |
| EL 9 | systemd-networkd is only available from EPEL, which has to be enabled beforehand |

NetworkManager is not touched. If it is active (default on Fedora and EL), make sure
that it does not manage the same interfaces.

## Example

```yaml
systemd_networkd_network:
  10-eth0:
    - Match:
        - Name: eth0
    - Network:
        - Description: "Uplink"
        - Address: "192.0.2.10/24"
        - Gateway: "192.0.2.1"
        - DNS: "192.0.2.53"
```

## Variables

| Variable | Default | Description |
|----------|---------|-------------|
| `systemd_networkd_link` | `{}` | Dict of `.link` files |
| `systemd_networkd_netdev` | `{}` | Dict of `.netdev` files (incl. WireGuard) |
| `systemd_networkd_network` | `{}` | Dict of `.network` files |
| `systemd_networkd_apply_config` | `false` | Restart systemd-networkd on config change |
| `systemd_networkd_enable_resolved` | `true` | Install, enable and start systemd-resolved |
| `systemd_networkd_symlink_resolv_conf` | `true` | Symlink `/etc/resolv.conf` to resolved stub. Only if `systemd_networkd_enable_resolved` is `true` |
| `systemd_networkd_cleanup` | `true` | Remove all files in `/etc/systemd/network/` that are not defined in the three dicts above |
| `systemd_networkd_disable_ifupdown` | `true` | Remove the ifupdown configuration and stop `networking.service` if the host has an `/etc/network/interfaces`, and mask `cloud-init-network.service`. Only if `systemd_networkd_network` is not empty |
| `systemd_networkd_wireguard_refresh` | `true` | Deploy WG endpoint DNS refresh + watcher |
| `systemd_networkd_wireguard_watch_interval` | `300` | Seconds between endpoint DNS checks |

## License

BSD-3-Clause (retained from upstream)
