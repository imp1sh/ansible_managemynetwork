# ansible_sysctl

Sets Linux kernel parameters at runtime and for the next boot.

On OpenWrt use [ansible_openwrtsystem](../ansible_openwrtsystem/README.md) instead, that is why there is no imagebuilder support.

## Example

```yaml
# a router has to forward packets
sysctl_paramshost:
  net.ipv4.ip_forward: 1
  net.ipv6.conf.all.forwarding: 1

sysctl_paramsgroup:
  tags_databases:
    vm.swappiness: 10
```

The keys of `sysctl_paramsgroup` are names of Ansible groups, `all` is valid as well. The host wins over groups. Write `1` and `0`, not `true` and `false`. If the name of an interface contains a dot, use slashes: `net/ipv4/conf/eth0.100/rp_filter`.

## Variables

| Variable | Default | Description |
|----------|---------|-------------|
| `sysctl_paramshost` | `{}` | Parameters of the host |
| `sysctl_paramsgroup` | `{}` | Parameters of groups |
| `sysctl_file` | `/etc/sysctl.d/99-mmn.conf` | File for the next boot, completely owned by this role |

## Behaviour

- Unknown parameters and values the kernel does not accept stop the play and never get into the file. Parameters of a kernel module are unknown until it is loaded.
- Values that were changed by hand are corrected.
- A parameter you remove from the inventory disappears from the file, but keeps its value until the next reboot. If you remove all of them, the role does nothing, so delete the file yourself.
- Only the own file is managed. `/etc/sysctl.conf` and other files in `/etc/sysctl.d` stay as they are.

## Platforms

Debian 12 and 13. Other distributions with `sysctl` should work, but are not tested.

## Tests

`bash tests/lifecycle.sh` runs the role against podman containers.

## License

BSD-3-Clause
