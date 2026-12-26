#!/usr/bin/env python3
"""Tests whether a firewall does what its variables describe.

Every scenario describes a network, the role variables and the expected flows.
Each host gets its own network namespace, the ruleset is rendered with the
templates of the role and every flow is sent as real packets, always over IPv4
AND IPv6. See README.md in this directory for the format.

Usage: flows.py [--ruleset] [scenario.yml ...]      (default: flows/*.yml)
"""
import contextlib
import ctypes
import errno
import ipaddress
import itertools
import json
import os
import re
import resource
import selectors
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time

import yaml

HERE = os.path.dirname(os.path.abspath(__file__))
FAMILIES = {"ipv4": socket.AF_INET, "ipv6": socket.AF_INET6}
VERDICTS = ("accept", "reject", "drop")
FLOW_KEYS = {"name", "from", "to", "proto", "port", "expect", "arrives_at", "seen_as", "clamped_to_mtu"}
TIMEOUT = 1.0  # seconds of silence until a packet counts as dropped
COLOR = sys.stdout.isatty() and "NO_COLOR" not in os.environ


class ScenarioError(Exception):
    """The scenario itself is wrong, not the firewall."""


def paint(text, code):
    return f"\033[{code}m{text}\033[0m" if COLOR else text


def aslist(value):
    return value if isinstance(value, list) else [value]


def pick(value, family):
    """A value is either valid for both families or a dict of ipv4 and ipv6."""
    return value.get(family) if isinstance(value, dict) else value


# ---- scenario ----

class Network:
    """Names and addresses of a scenario."""

    def __init__(self, definition):
        self.interfaces = definition
        self.hosts = {}      # host -> interface
        self.addresses = {}  # name -> {family: address}, fw@eth0 for the firewall
        self.prefixes = {}   # interface -> {family: prefix length}
        self.aliases = {}    # additional address of the firewall -> interface
        for dev, conf in definition.items():
            unknown = set(conf) - {"fw", "hosts", "aliases", "mtu"}
            if unknown or not re.fullmatch(r"[A-Za-z0-9_.-]{1,15}", dev):
                raise ScenarioError(f"interface {dev} is invalid {unknown or ''}")
            networks = [ipaddress.ip_interface(a) for a in conf["fw"]]
            self.prefixes[dev] = {f"ipv{n.version}": n.network.prefixlen for n in networks}
            self.add(f"fw@{dev}", [str(n.ip) for n in networks])
            for kind, target in (("hosts", self.hosts), ("aliases", self.aliases)):
                for name, addresses in conf.get(kind, {}).items():
                    if name in self.addresses or name == "fw" or not re.fullmatch(r"[a-z][a-z0-9_-]*", name):
                        raise ScenarioError(f"name {name} is invalid or not unique")
                    self.add(name, addresses)
                    target[name] = dev
        self.names = {a: name for name, both in self.addresses.items() for a in both.values()}

    def add(self, name, addresses):
        both = {f"ipv{ipaddress.ip_address(a).version}": str(ipaddress.ip_address(a)) for a in addresses}
        if len(addresses) != 2 or set(both) != set(FAMILIES):
            raise ScenarioError(f"{name} needs exactly one IPv4 and one IPv6 address")
        self.addresses[name] = both

    def address(self, name, family, peer):
        """fw is the address of the firewall on the side of the peer."""
        if name == "fw":
            if peer not in self.hosts:
                raise ScenarioError(f"fw is ambiguous here (other side: {peer}), use fw@interface")
            name = f"fw@{self.hosts[peer]}"
        if name not in self.addresses:
            raise ScenarioError(f"unknown host or address {name}")
        return self.addresses[name][family]

    def owner(self, name):
        return name if name in self.hosts else "fw"


class Check:
    """One line of the result: sender, target, protocol and port, for both families."""

    def __init__(self, network, flow, sender, target, proto, port):
        self.net, self.flow = network, flow
        self.sender, self.target, self.proto, self.port = sender, target, proto, port
        if sender != "fw" and sender not in network.hosts:
            raise ScenarioError(f"'{flow['name']}': unknown sender {sender}")
        if (port is None) != (proto == "icmp") or proto not in ("tcp", "udp", "icmp"):
            raise ScenarioError(f"'{flow['name']}': tcp and udp need a port, icmp must not have one")
        if proto == "icmp" and set(flow) & {"arrives_at", "seen_as"}:
            raise ScenarioError(f"'{flow['name']}': arrives_at and seen_as can not be observed with icmp")
        if proto != "tcp" and "clamped_to_mtu" in flow:
            raise ScenarioError(f"'{flow['name']}': clamped_to_mtu is only possible with tcp")
        self.expected = {family: self.expectation(family) for family in FAMILIES}
        self.destination = {family: network.address(target, family, sender) for family in FAMILIES}

    def expectation(self, family):
        verdict = pick(self.flow["expect"], family)
        if verdict not in VERDICTS:
            raise ScenarioError(f"'{self.flow['name']}': expect needs {', '.join(VERDICTS)} for {family}")
        if verdict != "accept" or self.proto == "icmp":
            return {"verdict": verdict}
        name, _, port = str(pick(self.flow.get("arrives_at"), family) or self.target).partition(":")
        receiver = self.net.owner(name)
        self.net.address(name, family, self.sender)
        # without seen_as nobody may have touched the source address
        source = pick(self.flow.get("seen_as"), family) or self.sender
        result = {"verdict": verdict, "host": receiver, "port": int(port or self.port),
                  "peer": self.net.address(source, family, self.sender if self.sender != "fw" else receiver)}
        if "clamped_to_mtu" in self.flow:
            result["mss"] = self.flow["clamped_to_mtu"] - (40 if family == "ipv4" else 60)
        return result

    def text(self, result, family):
        text = result["verdict"]
        if "host" in result:
            if (result["host"], result["port"]) != (self.net.owner(self.target), self.port):
                text += f" at {result['host']}:{result['port']}"
            if result["peer"] != self.net.addresses.get(self.sender, {}).get(family):
                text += f", seen as {self.net.names.get(result['peer'], result['peer'])}"
            if "clamped_to_mtu" in self.flow:
                text += f", mss {result['mss']}"
        return text

    def ports(self):
        return {self.port} | {e["port"] for e in self.expected.values() if "port" in e}


def read_scenario(path):
    with open(path, encoding="utf-8") as f:
        scenario = yaml.safe_load(f)
    if set(scenario) != {"network", "firewall", "flows"}:
        raise ScenarioError("a scenario consists of network, firewall and flows")
    network = Network(scenario["network"])
    checks = []
    for flow in scenario["flows"]:
        # a typo must not turn into a weaker test
        if set(flow) - FLOW_KEYS or not {"name", "from", "to", "expect"} <= set(flow):
            raise ScenarioError(f"flow {flow} has unknown or missing attributes, allowed: {sorted(FLOW_KEYS)}")
        for combination in itertools.product(*(aslist(flow.get(k, d)) for k, d in
                                               (("from", None), ("to", None), ("proto", "tcp"), ("port", None)))):
            checks.append(Check(network, flow, *combination))
    if not checks:
        raise ScenarioError("no flows")
    return network, scenario["firewall"], checks


def render(firewall, tmp, name):
    variables, output = f"{tmp}/{name}.json", f"{tmp}/{name}.nft"
    with open(variables, "w", encoding="utf-8") as f:
        json.dump(firewall, f)
    result = subprocess.run(
        ["ansible-playbook", "-i", f"{HERE}/inventory.yml", f"{HERE}/render.yml", "-e", f"scenario={variables}", "-e", f"output={output}"],
        stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, check=False)
    if result.returncode:
        raise ScenarioError(f"the role refuses the variables:\n{result.stdout}")
    return output


# ---- network namespaces ----

libc = ctypes.CDLL(None, use_errno=True)


def setns(fd):
    if libc.setns(fd, 0x40000000):  # CLONE_NEWNET
        raise OSError(ctypes.get_errno(), "setns")


@contextlib.contextmanager
def inside(namespace):
    """Sockets that are created here stay in the namespace."""
    home = os.open("/proc/thread-self/ns/net", os.O_RDONLY)
    target = os.open(f"/run/netns/{namespace}", os.O_RDONLY)
    try:
        setns(target)
        yield
    finally:
        setns(home)
        os.close(home)
        os.close(target)


def ip(*lines, namespace=None):
    subprocess.run(["ip", *(["-n", namespace] if namespace else []), "-batch", "-"], input="\n".join(lines) + "\n", text=True, check=True)


def sysctl(namespace, **values):
    with inside(namespace):
        for key, value in values.items():
            with open("/proc/sys/net/" + key.replace("__", "/"), "w", encoding="ascii") as f:
                f.write(str(value))


def build(network):
    """One namespace per host, one bridge per interface of the firewall."""
    for namespace in ["fw", "switch", *network.hosts]:
        ip(f"netns add {namespace}")
        # independent of the settings of the machine that runs the tests
        sysctl(namespace, ipv4__conf__all__rp_filter=0, ipv4__conf__default__rp_filter=0,
               ipv6__conf__all__accept_dad=0, ipv6__conf__default__accept_dad=0)
        ip("link set lo up", namespace=namespace)
    # Rejects are ICMP errors. The kernel limits them per receiver, the test
    # would mistake a suppressed one for a drop.
    sysctl("fw", ipv4__ip_forward=1, ipv6__conf__all__forwarding=1, ipv4__icmp_ratelimit=0, ipv6__icmp__ratelimit=0)
    port = itertools.count()

    def plug(namespace, dev, bridge, mtu=1500):
        cable = f"p{next(port)}"
        ip(f"link add {cable} netns switch type veth peer name {dev} netns {namespace}")
        ip(f"link set {cable} master {bridge} up", namespace="switch")
        ip(f"link set {dev} mtu {mtu} up", namespace=namespace)

    for number, (dev, conf) in enumerate(network.interfaces.items()):
        bridge, prefix = f"br{number}", network.prefixes[dev]
        ip(f"link add {bridge} type bridge", f"link set {bridge} up", namespace="switch")
        plug("fw", dev, bridge, conf.get("mtu", 1500))
        gateway = network.addresses[f"fw@{dev}"]
        lines = [f"addr add {gateway[f]}/{prefix[f]} dev {dev}{' nodad' if f == 'ipv6' else ''}" for f in FAMILIES]
        for alias in conf.get("aliases", {}):
            both = network.addresses[alias]
            # deprecated: never chosen as source on its own, only by a SNAT rule
            lines += [f"addr add {both['ipv4']}/{prefix['ipv4']} dev {dev}",
                      f"addr add {both['ipv6']}/{prefix['ipv6']} dev {dev} nodad preferred_lft 0"]
        ip(*lines, namespace="fw")
        for host in conf.get("hosts", {}):
            plug(host, "eth0", bridge)
            both = network.addresses[host]
            ip(f"addr add {both['ipv4']}/{prefix['ipv4']} dev eth0", f"addr add {both['ipv6']}/{prefix['ipv6']} dev eth0 nodad",
               f"route add default via {gateway['ipv4']}", f"route add default via {gateway['ipv6']}", namespace=host)


# ---- packets ----

def syn_mss(connection, family):
    """MSS of the SYN packet as it arrived."""
    syn = connection.getsockopt(socket.IPPROTO_TCP, 28, 256)  # TCP_SAVED_SYN
    tcp = syn[(syn[0] & 15) * 4 if family == socket.AF_INET else 40:]
    options = tcp[20:(tcp[12] >> 4) * 4]
    while options and options[0]:
        if options[0] == 2:
            return int.from_bytes(options[2:4], "big")
        options = options[1 if options[0] == 1 else options[1]:]
    return None


def serve(network, ports):
    """Every host and the firewall listen on every port of the scenario. The
    answer tells who received the packet and where it came from."""
    selector = selectors.DefaultSelector()
    for name, both in network.addresses.items():
        host = network.owner(name)
        with inside(host):
            for (family, address), port, kind in itertools.product(both.items(), ports, (socket.SOCK_STREAM, socket.SOCK_DGRAM)):
                s = socket.socket(FAMILIES[family], kind)
                s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
                s.bind((address, port))
                if kind == socket.SOCK_STREAM:
                    s.setsockopt(socket.IPPROTO_TCP, 27, 1)  # TCP_SAVE_SYN
                    s.listen(16)
                s.setblocking(False)
                selector.register(s, selectors.EVENT_READ, (host, port))

    def loop():
        while True:
            for key, _ in selector.select():
                s, (host, port) = key.fileobj, key.data
                with contextlib.suppress(OSError):
                    if s.type == socket.SOCK_DGRAM:
                        _, peer = s.recvfrom(100)
                        s.sendto(json.dumps({"host": host, "port": port, "peer": peer[0]}).encode(), peer)
                    else:
                        connection, peer = s.accept()
                        with connection:
                            answer = {"host": host, "port": port, "peer": peer[0], "mss": syn_mss(connection, s.family)}
                            connection.sendall(json.dumps(answer).encode())
    threading.Thread(target=loop, daemon=True).start()


def ping(s, family, address):
    marker = os.urandom(8)
    request, reply = (8, 0) if family == "ipv4" else (128, 129)
    packet = bytes([request, 0, 0, 0, 0, 1, 0, 1]) + marker
    if family == "ipv4":  # the kernel only calculates the one of ICMPv6
        total = sum(int.from_bytes(packet[i:i + 2], "big") for i in range(0, len(packet), 2))
        total = (total & 0xffff) + (total >> 16)
        checksum = ~(total + (total >> 16)) & 0xffff
        packet = packet[:2] + checksum.to_bytes(2, "big") + packet[4:]
    s.connect((address, 0))
    with contextlib.suppress(PermissionError):
        s.send(packet)
    end = time.monotonic() + TIMEOUT
    while time.monotonic() < end:
        data = s.recv(2000)
        data = data[(data[0] & 15) * 4:] if family == "ipv4" else data
        if data[0] == reply and data[8:16] == marker:
            return {"verdict": "accept"}
    raise TimeoutError


def send(check, family):
    kinds = {"tcp": (socket.SOCK_STREAM, 0), "udp": (socket.SOCK_DGRAM, 0),
             "icmp": (socket.SOCK_RAW, socket.IPPROTO_ICMP if family == "ipv4" else socket.IPPROTO_ICMPV6)}
    with inside(check.sender):
        s = socket.socket(FAMILIES[family], *kinds[check.proto])
    with s:
        s.settimeout(TIMEOUT)
        try:
            if check.proto == "icmp":
                return ping(s, family, check.destination[family])
            s.connect((check.destination[family], check.port))
            if check.proto == "udp":
                # the own output chain has blocked it, the error tells how
                with contextlib.suppress(PermissionError):
                    s.send(b"?")
            return {"verdict": "accept", **json.loads(s.recv(1000))}
        except TimeoutError:
            return {"verdict": "drop"}
        except ConnectionRefusedError:
            return {"verdict": "reject"}
        except (OSError, ValueError) as e:
            return {"verdict": f"error {errno.errorcode.get(getattr(e, 'errno', None), type(e).__name__)}"}


# ---- run ----

def run(path, ruleset):
    """Runs inside of the namespaces. Returns the number of failed checks."""
    network, _, checks = read_scenario(path)
    build(network)
    serve(network, sorted(set().union(*(c.ports() for c in checks)) - {None}))
    total = 2 * len(checks)
    print(paint(f"\n{os.path.basename(path)}: {len(network.interfaces)} interfaces, {len(network.hosts)} hosts", 1))

    # Without the firewall everything has to be reachable. Otherwise "blocked"
    # might only mean that the test network is broken.
    broken = []
    for check, family in itertools.product(checks, FAMILIES):
        got = send(check, family)
        if got["verdict"] != "accept" or got.get("host", network.owner(check.target)) != network.owner(check.target):
            broken.append(f"  {family} {check.sender} -> {check.target} {check.proto}/{check.port}: {got}")
    if broken:
        print(paint("FAIL  test network is broken, not reachable without the firewall:", 31), *broken, sep="\n")
        return len(broken)
    print(f"control: all {total} connections work without the firewall")

    with inside("fw"):
        subprocess.run(["nft", "-f", ruleset], check=True)

    width = max(len(f"{c.sender} -> {c.target}") for c in checks) + 2
    failed, title = 0, None
    for check in checks:
        if check.flow["name"] != title:
            title = check.flow["name"]
            print(f"\n  {paint(title, 1)}")
        got = {family: send(check, family) for family in FAMILIES}
        bad = [f for f in FAMILIES if any(got[f].get(k) != v for k, v in check.expected[f].items())]
        want = {f: check.text(check.expected[f], f) for f in FAMILIES}
        both = want["ipv4"] if len(set(want.values())) == 1 else f"v4 {want['ipv4']} | v6 {want['ipv6']}"
        states = " ".join(f"{f} " + (paint("FAIL", 31) if f in bad else paint("ok", 32) + "  ") for f in FAMILIES)
        service = check.proto if check.port is None else f"{check.proto}/{check.port}"
        print(f"    {states}  {f'{check.sender} -> {check.target}':<{width}}{service:<11}{both}")
        for family in bad:
            print(paint(f"         {family}: expected {want[family]}, got {check.text(got[family], family)}", 31))
        failed += len(bad)
    print(f"\n{paint('FAIL', 31) if failed else paint('ok', 32)}  {os.path.basename(path)}: {total - failed} of {total} checks passed")
    return failed


def main():
    args = sys.argv[1:]
    if args[:1] == ["--inside"]:
        subprocess.run(["mount", "-t", "tmpfs", "none", "/run"], check=True)
        _, hard = resource.getrlimit(resource.RLIMIT_NOFILE)
        resource.setrlimit(resource.RLIMIT_NOFILE, (hard, hard))
        sys.exit(bool(run(args[1], args[2])))

    show = "--ruleset" in args
    paths = [a for a in args if a != "--ruleset"]
    paths = paths or sorted(f"{HERE}/flows/{f}" for f in os.listdir(f"{HERE}/flows") if f.endswith(".yml"))
    failed, tmp = [], tempfile.mkdtemp()
    try:
        for path in paths:
            name = os.path.basename(path)
            try:
                _, firewall, _ = read_scenario(path)
                ruleset = render(firewall, tmp, name)
            except (ScenarioError, OSError, yaml.YAMLError) as e:
                print(f"{paint('FAIL', 31)}  {name}: {e}")
                failed.append(name)
                continue
            if show:
                with open(ruleset, encoding="utf-8") as f:
                    print(f.read())
            sys.stdout.flush()
            # own user, mount and network namespace: no root needed, nothing to clean up
            if subprocess.run(["unshare", "-rnm", sys.executable, os.path.abspath(__file__), "--inside", path, ruleset], check=False).returncode:
                failed.append(name)
    finally:
        shutil.rmtree(tmp)
    print("\n" + (paint(f"FAILED: {', '.join(failed)}", 31) if failed else paint("all tests passed", 32)))
    sys.exit(bool(failed))


if __name__ == "__main__":
    main()
