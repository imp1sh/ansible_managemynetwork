# ansible_vlagent

Sends logs to [VictoriaLogs](https://docs.victoriametrics.com/victorialogs/) with [vlagent](https://docs.victoriametrics.com/victorialogs/vlagent/), as a plugin of [ansible_podman](../ansible_podman/README.md). Logs that can not be delivered are kept on disk until VictoriaLogs is back.

```
journald --> systemd-journal-upload --> vlagent (container) --> VictoriaLogs
              package on the host        buffer on disk
```

vlagent can not read the journal itself, so systemd sends it. This includes the kernel, and containers that log to the journal.

| Task | Role |
|------|------|
| Image, flags and life cycle of the container | [ansible_podman](../ansible_podman/README.md) |
| Directory for the buffer, sending the journal | this role |

## Quickstart

```yaml
podman_container_plugin_vlagent:
  - "vlagent0"
podman_containers:
  - name: "vlagent0"
    state: started
    network: host
    image: "docker.io/victoriametrics/vlagent:v1.57.0"
    command:
      - "-remoteWrite.url=https://logs.example.org/insert/native"
      - "-remoteWrite.maxDiskUsagePerURL=1GB"
      - "-tmpDataPath=/var/lib/vlagent"
      - "-httpListenAddr=127.0.0.1:9429"
      - "-enableTCP6"
    volume:
      - "/mnt/cntr/unsynced/vlagent/0/data/:/var/lib/vlagent"
```

- vlagent has no configuration file, everything is a [flag](https://docs.victoriametrics.com/victorialogs/vlagent/#advanced-usage) in `command`.
- Without `-enableTCP6` vlagent only uses IPv4, also for connections to VictoriaLogs.
- Without `-remoteWrite.maxDiskUsagePerURL` the buffer may fill the disk. If the limit is reached, the oldest logs are dropped. Use a multiple of 500MB.
- The image only knows public CAs. If the certificate of VictoriaLogs is from a CA of your own that the host trusts, e.g. with [ansible_cacert](../ansible_cacert/README.md), mount its certificate, e.g. `/usr/local/share/ca-certificates/my-ca.crt:/etc/ssl/certs/my-ca.crt:ro`. Restart the container after the CA has changed.
- Port 9429 has no authentication. Keep it on localhost unless other hosts should send logs.

## Variables

| Variable | Default | Description |
|----------|---------|-------------|
| `vlagent_containername` | `vlagent0` | Name in `podman_containers` |
| `vlagent_path_data` | `/mnt/cntr/unsynced/vlagent/0/data` | Directory on the host for the buffer. Has to be mounted, and `-tmpDataPath` has to point to it |
| `vlagent_journald_upload` | `true` | Send the journal of the host. `false` stops and disables it again |
| `vlagent_journald_url` | `http://127.0.0.1:9429/insert/journald` | Where the journal is sent to, has to match `-httpListenAddr` |

## Logs of other devices

vlagent also accepts syslog. Open the port in the firewall for these devices only, there is no authentication:

```yaml
    command:
      - "-syslog.listenAddr.udp=:514"
      - "-syslog.timezone=Europe/Berlin"
```

## Behaviour

- The first run sends everything that is in the journal, not only new lines.
- systemd remembers what it has sent. If vlagent is away, it continues at that point.
- The unit of the distribution gives up for good after five attempts within about a second. The role changes that to an attempt every 5 seconds or slower, without a limit.
- The name of the host is in the field `_HOSTNAME`, the unit in `_SYSTEMD_UNIT`. With syslog it is `hostname` and `app_name`. Example: `{_HOSTNAME="router"} _SYSTEMD_UNIT:="sshd.service"`
- The role stops before it changes anything if the container, its destination or its buffer is missing in `podman_containers`.
- Removing the container does not stop the upload. Run the role with `vlagent_journald_upload: false` first.

## Platforms

Debian 12 and 13. There is no imagebuilder support, container images can not be part of a firmware image. OpenWrt has no journal, use `openwrt_system_log_ip` of [ansible_openwrtsystem](../ansible_openwrtsystem/README.md) there.

## Tests

`bash tests/lifecycle.sh` runs the role with a real VictoriaLogs and counts the lines after outages of VictoriaLogs and vlagent.

## License

BSD-3-Clause
