# Tests of ansible_nftables

Do the rules really do what the variables describe? `flows.py` builds the network of a scenario from network namespaces, renders the ruleset with the templates of the role and sends real packets, every flow over IPv4 **and** IPv6. No virtual machine and no root is needed, only podman. The firewall of your machine is not involved.

## Run it

```sh
./container.sh flows                       # all scenarios in flows/, live output
./container.sh flows flows/nat.yml         # one scenario, can be any file
./container.sh flows --ruleset my.yml      # print the rendered ruleset as well
./container.sh                             # everything, on three distributions
```

Run the scripts with `bash`, e.g. `bash container.sh flows`. The exit code is 0 only if everything has passed, so a CI job has to do nothing but call `container.sh`.

```text
  DNAT to another port
    ipv4 ok   ipv6 ok    internet -> fw            tcp/8080   accept at web:80
  Masquerading
    ipv4 ok   ipv6 FAIL  pc -> internet            tcp/443    accept, seen as fw@eth0
         ipv6: expected accept, seen as fw@eth0, got accept
```

Before the ruleset is loaded, all flows are sent once without any firewall and have to get through. So a rejected flow was really stopped by the firewall and not by a mistake in the test network.

## Scenario

```yaml
network:
  eth0:
    fw: ["203.0.113.1/24", "2001:db8:a::1/64"]
    hosts:
      internet: ["203.0.113.2", "2001:db8:a::2"]
  eth1:
    fw: ["192.168.1.1/24", "2001:db8:1::1/64"]
    hosts:
      pc: ["192.168.1.50", "2001:db8:1::50"]

firewall:
  nftables_management_src: ["192.168.1.50", "2001:db8:1::50"]
  nftables_zoneshost:
    WAN:
      devices: ["eth0"]
    LAN:
      devices: ["eth1"]

flows:
  - name: "LAN may use the internet"
    from: pc
    to: internet
    proto: [tcp, udp]
    port: 443
    expect: accept
    seen_as: {ipv4: fw@eth0}    # masquerading for IPv4 only
  - name: "Nobody gets in"
    from: internet
    to: [fw, pc]
    port: [22, 443]
    expect: reject
```

`network`: the interfaces of the firewall. Every address has to exist for IPv4 and IPv6.

| Attribute | Description |
| --- | --- |
| `fw` | Addresses of the firewall with prefix length |
| `hosts` | Hosts behind the interface |
| `aliases` | Additional addresses of the firewall, e.g. for SNAT |
| `mtu` | MTU of the interface, default 1500 |

`firewall`: the variables of the role, like in host_vars.

`flows`: `from`, `to`, `proto` and `port` may be lists, every combination is tested.

| Attribute | Description |
| --- | --- |
| `name` | Headline in the output, mandatory |
| `from` | A host or `fw`, mandatory |
| `to` | A host, an alias, `fw` (the address on the side of the sender) or `fw@eth0`, mandatory |
| `proto` | `tcp` (default), `udp` or `icmp` (ping) |
| `port` | Mandatory except for `icmp` |
| `expect` | `accept`, `reject` (the sender gets an error) or `drop` (silence), mandatory |
| `arrives_at` | DNAT: who has to receive it, `host` or `host:port`. Default is `to` |
| `seen_as` | SNAT: which source address the receiver has to see. Default is the one of the sender, so unwanted NAT is an error |
| `clamped_to_mtu` | The MSS has to match this MTU on arrival |

There is no way to test one family only. If the families differ, write it down: `expect: {ipv4: accept, ipv6: reject}`. This works for `expect`, `arrives_at` and `seen_as`.

## Limits

- Interfaces like `eth0.20` or `wg0` are virtual cables with that name. The rules only see the name, VLAN tagging and WireGuard itself are not tested.
- The containers have the nft version of their distribution, but the kernel of the machine that runs them.

## Other tests

- `readme.sh` renders every example of the role's README and checks it with nft.
- `packets.sh` tests ICMPv6 according to RFC 4890, foreign tables, includes and rate limits.
- `lifecycle.sh` runs the whole role against containers via SSH: idempotency, rollback, reboot. Not part of `container.sh`, it needs Ansible on the host.
