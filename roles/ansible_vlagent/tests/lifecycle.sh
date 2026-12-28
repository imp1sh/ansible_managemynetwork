#!/bin/bash
# Runs ansible_podman with the plugin vlagent inside of a disposable rootless
# podman container, which runs podman itself. A second container on the outside is
# VictoriaLogs. Checks that no line of the journal is lost or sent twice while
# VictoriaLogs or vlagent are away.
# Needs podman, ansible, curl and the collection containers.podman.
# Usage: lifecycle.sh [trixie] [bookworm]
set -u
tmp=$(mktemp -d); name=mmn-vlagent-test; logs=$name-logs; failed=0
trap 'podman rm -f -v -t 0 $name $logs >/dev/null 2>&1; podman network rm -f $name >/dev/null 2>&1; rm -rf "$tmp"' EXIT
agent=docker.io/victoriametrics/vlagent:v1.57.0
# Older than vlagent on purpose, both are updated independently
server=docker.io/victoriametrics/victoria-logs:v1.55.0
[ $# = 0 ] && set -- trixie bookworm

cat >"$tmp/Containerfile" <<'E'
ARG BASE
FROM docker.io/library/debian:${BASE}-slim
RUN apt-get update -q && DEBIAN_FRONTEND=noninteractive apt-get install -qy systemd systemd-sysv python3 python3-apt iproute2 \
    podman podman-docker conmon aardvark-dns netavark fuse-overlayfs >/dev/null 2>&1 && mkdir -p /var/log/journal
CMD ["/sbin/init"]
E
printf -- '- hosts: all\n  become: true\n  roles:\n    - imp1sh.ansible_managemynetwork.ansible_podman\n' >"$tmp/play.yml"
printf -- '- hosts: all\n  become: true\n  roles:\n    - imp1sh.ansible_managemynetwork.ansible_vlagent\n' >"$tmp/check.yml"
cat >"$tmp/inv.yml" <<E
all:
  hosts:
    $name:
      ansible_connection: containers.podman.podman
      ansible_user: root
      ansible_become_method: su
      ansible_python_interpreter: /usr/bin/python3
      podman_container_plugin_vlagent: ["vlagent0"]
      podman_containers:
        - name: "vlagent0"
          state: started
          network: host
          image: "$agent"
          command:
            - "-remoteWrite.url=http://$logs:9428/insert/native"
            - "-remoteWrite.maxDiskUsagePerURL=500MB"
            - "-tmpDataPath=/var/lib/vlagent"
            - "-httpListenAddr=127.0.0.1:9429"
          volume: ["/mnt/cntr/unsynced/vlagent/0/data/:/var/lib/vlagent"]
E
check() { if [ "$1" = 0 ]; then echo "ok    $2"; else echo "FAIL  $2"; failed=1; fi; }
in_c() { podman exec $name "$@"; }
play() { timeout 900 ansible-playbook -i "$tmp/inv.yml" "$tmp/play.yml" -e "podman_use_quadlet=$quadlet" "$@" >"$tmp/log" 2>&1; }
refused() { ! play -e "$1" && grep -qE "$2" "$tmp/log"; local r=$?; check $r "$3"; [ $r = 0 ] || tail -15 "$tmp/log"; }
query() { curl -sm 5 "http://127.0.0.1:19428/select/logsql/query" --data-urlencode "query=$1"; }
write() { in_c sh -c "for i in \$(seq 1 $2); do echo \"$1 line \$i\"; done | systemd-cat -t $1"; }
# Exactly the expected number of lines, and all of them different
arrived() {
    local r=1 n
    for _ in $(seq 1 45); do
        n=$(query "SYSLOG_IDENTIFIER:=$1 | stats count() a, count_uniq(_msg) b")
        [[ $n == *"\"a\":\"$2\""* && $n == *"\"b\":\"$2\""* ]] && { r=0; break; }
        sleep 2
    done
    check $r "$3"; [ $r = 0 ] || { echo "      got: $n"; in_c systemctl status systemd-journal-upload $unit --no-pager -n 8; }
}

for distro in "$@"; do
    echo "== $distro"
    # podman of Debian 12 is too old for quadlets
    quadlet=true; unit=vlagent0; [ "$distro" = bookworm ] && { quadlet=false; unit=container-vlagent0; }
    podman build -q -t "localhost/$name:$distro" --build-arg "BASE=$distro" "$tmp" >/dev/null 2>"$tmp/build" || { cat "$tmp/build"; failed=1; continue; }
    podman rm -f -v -t 0 $name $logs >/dev/null 2>&1; podman network rm -f $name >/dev/null 2>&1; podman network create $name >/dev/null
    podman run -d --name $logs --network $name --publish 127.0.0.1:19428:9428 $server -storageDataPath=/data >/dev/null
    podman run -d --name $name --network $name --systemd=always --privileged --volume /var/lib/containers "localhost/$name:$distro" >/dev/null
    sleep 5
    write before 100

    # Not with ansible_podman, that can not check a container without a unit
    timeout 300 ansible-playbook -i "$tmp/inv.yml" "$tmp/check.yml" --check >"$tmp/log" 2>&1; r=$?; check $r "check mode on a new host"; [ $r = 0 ] || tail -30 "$tmp/log"
    play; r=$?; check $r "first run"; [ $r = 0 ] || { tail -40 "$tmp/log"; continue; }
    arrived before 100 "journal from before the first run arrives"
    write first 100; arrived first 100 "new lines arrive"
    query 'SYSLOG_IDENTIFIER:=first | limit 1' | grep -q '"_HOSTNAME":"'; check $? "with the name of the host"
    in_c ss -Hltn 'sport = :9429' | grep -q '127.0.0.1:9429'; check $? "vlagent only listens on localhost"
    play; grep -E '^changed' -B3 "$tmp/log" | grep TASK | sed 's/^/      /'; ! grep -E '^changed' -B3 "$tmp/log" | grep -q vlagent; check $? "second run does not change vlagent"

    podman stop -t 5 $logs >/dev/null; write outage 500; sleep 15
    in_c systemctl restart $unit; sleep 5; write outage2 500; sleep 5
    podman start $logs >/dev/null
    arrived outage 500 "lines from an outage of VictoriaLogs arrive, vlagent was restarted meanwhile"
    arrived outage2 500 "and those after the restart"

    in_c systemctl stop $unit; sleep 2; write away 300; sleep 40
    in_c systemctl start $unit
    arrived away 300 "lines written while vlagent was away arrive"

    refused '{"vlagent_containername": "vlagent1"}' 'There is no container' "wrong name of the container is refused"
    refused '{"vlagent_path_data": "/srv/other"}' 'has to mount' "buffer that is not mounted is refused"
    refused '{"vlagent_journald_url": "http://127.0.0.1:9429"}' 'ends with /insert/journald' "wrong URL is refused"

    play -e vlagent_journald_upload=false; r=$?; check $r "without the journal"; [ $r = 0 ] || tail -20 "$tmp/log"
    ! in_c systemctl is-active -q systemd-journal-upload && ! in_c systemctl is-enabled -q systemd-journal-upload; check $? "upload is stopped and disabled"
    in_c systemctl is-active -q $unit; check $? "vlagent is still running"
    podman rmi -f "localhost/$name:$distro" >/dev/null 2>&1
done
[ $failed = 0 ] && echo "all tests passed"
exit $failed
