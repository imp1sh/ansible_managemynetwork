#!/bin/bash
# Runs the complete role against disposable podman containers: first run,
# idempotency, rollback after a real SSH lockout, reboot and migration.
# Usage: lifecycle.sh [debian] [ubuntu] [fedora] [rocky] [alpine] [arch] [suse]
set -u
cd "$(dirname "$0")"
tmp=$(mktemp -d); name=mmn-nftables-test; failed=0
trap 'podman rm -f $name >/dev/null 2>&1; rm -rf "$tmp"' EXIT
ssh-keygen -q -t ed25519 -N '' -f "$tmp/key"

ssh_setup='mkdir -p /root/.ssh /run/sshd && cp /key.pub /root/.ssh/authorized_keys && chmod 700 /root/.ssh && chmod 600 /root/.ssh/authorized_keys && ssh-keygen -A'
for d in debian ubuntu fedora rocky alpine arch suse; do mkdir "$tmp/$d"; cp "$tmp/key.pub" "$tmp/$d/key.pub"; done
cat >"$tmp/debian/Containerfile" <<X
FROM docker.io/library/debian:trixie-slim
RUN apt-get update -q && DEBIAN_FRONTEND=noninteractive apt-get install -qy systemd systemd-sysv python3 python3-apt openssh-server iproute2 procps >/dev/null 2>&1
COPY key.pub /key.pub
RUN $ssh_setup && systemctl enable ssh
CMD ["/sbin/init"]
X
sed 's|debian:trixie-slim|ubuntu:24.04|' "$tmp/debian/Containerfile" >"$tmp/ubuntu/Containerfile"
cat >"$tmp/fedora/Containerfile" <<X
FROM registry.fedoraproject.org/fedora:latest
RUN dnf install -qy systemd python3 python3-libdnf5 openssh-server iproute procps-ng firewalld >/dev/null 2>&1
COPY key.pub /key.pub
RUN $ssh_setup && systemctl enable sshd firewalld
CMD ["/sbin/init"]
X
sed -e 's|registry.fedoraproject.org/fedora:latest|docker.io/rockylinux/rockylinux:9|' -e 's|python3-libdnf5|python3-dnf|' "$tmp/fedora/Containerfile" >"$tmp/rocky/Containerfile"
cat >"$tmp/arch/Containerfile" <<X
FROM docker.io/library/archlinux:latest
RUN pacman -Syu --noconfirm python openssh iproute2 >/dev/null 2>&1
COPY key.pub /key.pub
RUN $ssh_setup && systemctl enable sshd
CMD ["/sbin/init"]
X
cat >"$tmp/suse/Containerfile" <<X
FROM registry.opensuse.org/opensuse/tumbleweed:latest
RUN zypper -nq in systemd python3 python3-rpm openssh-server iproute2 firewalld >/dev/null 2>&1
COPY key.pub /key.pub
RUN $ssh_setup && systemctl enable sshd firewalld
CMD ["/usr/lib/systemd/systemd"]
X
cat >"$tmp/alpine/Containerfile" <<X
FROM docker.io/library/alpine:latest
RUN apk add -q openrc python3 openssh iproute2 && sed -i 's/^#\?rc_sys=.*/rc_sys="podman"/' /etc/rc.conf && rc-update add sshd default
COPY key.pub /key.pub
RUN $ssh_setup && passwd -u root; sed -i '/getty/d' /etc/inittab
CMD ["/sbin/init"]
X
cat >"$tmp/play.yml" <<X
- hosts: all
  roles:
    - imp1sh.ansible_managemynetwork.ansible_nftables
X
check() { if [ "$1" = 0 ]; then echo "ok    $2"; else echo "FAIL  $2"; failed=1; fi; }
in_c() { podman exec $name "$@"; }
# Published ports of rootless podman arrive on the loopback interface, which is
# always accepted. Connect from the bridge network instead.
play() { ANSIBLE_HOST_KEY_CHECKING=false ANSIBLE_SSH_ARGS="-F /dev/null -o IdentitiesOnly=yes -o IdentityAgent=none -o UserKnownHostsFile=/dev/null -o ControlMaster=auto -o ControlPersist=60s" \
    timeout 400 podman unshare --rootless-netns ansible-playbook -i "$tmp/inv.yml" "$tmp/play.yml" -e '{"nftables_rollback_timeout": 20}' "$@" >"$tmp/log" 2>&1; }

for distro in "${@:-debian}"; do
    echo "== $distro"
    case $distro in
        debian|ubuntu) install="apt-get install -qy nftables" ;;
        fedora|rocky) install="dnf install -qy nftables" ;;
        alpine) install="apk add nftables" ;;
        arch) install="pacman -S --noconfirm nftables" ;;
        suse) install="zypper -n in nftables" ;;
    esac
    podman build -q -t "localhost/$name-$distro" "$tmp/$distro" >/dev/null 2>"$tmp/build" || { cat "$tmp/build"; failed=1; continue; }
    podman rm -f $name >/dev/null 2>&1
    podman run -d --name $name --systemd=always --network bridge --cap-add NET_ADMIN,AUDIT_WRITE,SYS_CHROOT "localhost/$name-$distro" >/dev/null
    sleep 6
    ip=$(podman inspect -f '{{.NetworkSettings.IPAddress}}' $name)
    gw=$(podman inspect -f '{{.NetworkSettings.Gateway}}' $name)
    printf 'all:\n  hosts:\n    fw:\n      ansible_host: %s\n      ansible_user: root\n      ansible_ssh_private_key_file: %s\n      ansible_python_interpreter: /usr/bin/python3\n      nftables_ruleshost: {"HTTPS": {src: "*", proto: tcp, dest_port: 443, target: ACCEPT}}\n' "$ip" "$tmp/key" >"$tmp/inv.yml"

    play --check --diff -e "{\"nftables_management_src\": [\"$gw\"]}"; r=$?; check $r "check mode on a new host"
    [ $r = 0 ] || grep -A4 -E "ERROR|fatal" "$tmp/log" | head -12
    # a foreign table that exists before the role runs for the first time
    podman exec $name sh -c "$install" >/dev/null 2>&1; in_c nft add table inet f2b-table
    play; grep -q "Ansible currently connects from $gw" "$tmp/log"; check $? "missing management_src is refused"
    ! in_c nft list table inet mmn >/dev/null 2>&1; check $? "and nothing was changed"
    echo "      nftables_management_src: [\"$gw\"]" >>"$tmp/inv.yml"
    play; r=$?; check $r "first run"; [ $r = 0 ] || { tail -40 "$tmp/log"; continue; }
    in_c nft list chain inet mmn input 2>/dev/null | grep -q '"HTTPS"'; check $? "ruleset is live"
    in_c nft list tables | grep -q f2b-table; check $? "foreign table survives the first run"
    [[ $distro =~ fedora|rocky|suse ]] && { ! in_c systemctl is-enabled -q firewalld; check $? "firewalld is disabled"; }
    play; grep -q 'changed=0 .*unreachable=0 .*failed=0' "$tmp/log"; r=$?; check $r "second run is idempotent"; [ $r = 0 ] || grep -B3 -A3 ^changed "$tmp/log"
    play --check --diff; grep -q 'changed=0 .*unreachable=0 .*failed=0' "$tmp/log"; check $? "check mode"

    play -e '{"nftables_management_enabled": false}'; grep -q 'Reconnect through the new ruleset' "$tmp/log" && ! grep -q 'Confirm ruleset' "$tmp/log"; check $? "lockout is detected"
    sleep 22
    in_c nft list chain inet mmn input | grep -q "Ansible management"; check $? "lockout is rolled back"
    play; r=$?; check $r "host is reachable again"; [ $r = 0 ] || tail -20 "$tmp/log"

    play -e '{"nftables_includes": [{"name": "broken", "position": "table-pre", "content": "nonsense"}]}'; grep -q 'failed to validate' "$tmp/log"; check $? "broken ruleset is refused before it is written"
    play -e '{"nftables_ruleshost": {"HTTP": {"src": "*", "proto": "tcp", "dest_port": 80, "target": "ACCEPT"}}}'; check $? "rule change"
    in_c nft list chain inet mmn input | grep -q '"HTTP"'; check $? "rule change is live"
    in_c nft list tables | grep -q f2b-table; check $? "foreign table survives"

    podman restart -t 5 $name >/dev/null 2>&1; sleep 8
    sed -i "s/ansible_host: .*/ansible_host: $(podman inspect -f '{{.NetworkSettings.IPAddress}}' $name)/" "$tmp/inv.yml"
    in_c nft list chain inet mmn input | grep -q '"HTTP"'; check $? "ruleset is loaded after a reboot"

    conf=$(in_c sh -c 'grep -ls mmn.nft /etc/sysconfig/nftables.conf /etc/nftables.nft /etc/nftables.conf /etc/nftables/rules/main.nft | head -1')
    in_c sh -c "printf '#!/usr/sbin/nft -f\n# Deployed by Ansible\n\nflush ruleset\n\ntable inet filter { chain input { type filter hook input priority 0; reject; }; }\n' >$conf; nft add table inet filter; nft add table ip nat; nft add chain ip nat prerouting; nft add chain ip nat DOCKER"
    play; check $? "migration from the former role version"
    ! in_c nft list table inet filter >/dev/null 2>&1; check $? "former table is gone"
    in_c nft list table ip nat | grep -q DOCKER; check $? "chains of docker are kept"
    podman rm -f $name >/dev/null 2>&1; podman rmi "localhost/$name-$distro" >/dev/null 2>&1
done
[ $failed = 0 ] && echo "all tests passed"
exit $failed
