"""Tiny TCP/UDP peer for packets.sh"""
import socket
import sys
import threading
import time

cmd = sys.argv[1]
if cmd == "serve":
    def serve(port):
        s = socket.socket(socket.AF_INET6, socket.SOCK_STREAM)
        s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        s.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 0)
        s.bind(("::", port))
        s.listen(20)
        while True:
            c, peer = s.accept()
            c.sendall(peer[0].replace("::ffff:", "").encode())
            c.close()
    for p in sys.argv[2:]:
        threading.Thread(target=serve, args=(int(p),)).start()
elif cmd == "connect":
    # prints "open <address the server saw>" or "closed <reason>"
    source = (sys.argv[4], 0) if len(sys.argv) > 4 and sys.argv[4] else None
    try:
        c = socket.create_connection((sys.argv[2], int(sys.argv[3])), timeout=2, source_address=source)
        print("open", c.recv(100).decode())
    except TimeoutError:
        print("closed timeout")
    except OSError as e:
        print("closed", type(e).__name__)
elif cmd == "send-icmp6":
    # target hoplimit type...
    s = socket.socket(socket.AF_INET6, socket.SOCK_RAW, socket.IPPROTO_ICMPV6)
    s.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_UNICAST_HOPS, int(sys.argv[3]))
    addr = socket.getaddrinfo(sys.argv[2], None, socket.AF_INET6)[0][4]
    for t in map(int, sys.argv[4:]):
        s.sendto(bytes([t, 0, 0, 0, 0, 0, 0, 0]) + b"MARKER" + bytes(60), addr)
        time.sleep(0.02)
elif cmd == "listen-icmp6":
    # prints all received types, sorted
    s = socket.socket(socket.AF_INET6, socket.SOCK_RAW, socket.IPPROTO_ICMPV6)
    s.settimeout(1.5)
    types = set()
    try:
        while True:
            data = s.recv(2000)
            if data[8:14] == b"MARKER":
                types.add(data[0])
    except TimeoutError:
        print(*sorted(types))
elif cmd == "burst-icmp6":
    # target source...: one echo request per source, all at once
    socks = []
    for source in sys.argv[3:]:
        s = socket.socket(socket.AF_INET6, socket.SOCK_RAW, socket.IPPROTO_ICMPV6)
        s.bind((source, 0))
        socks.append(s)
    for s in socks:
        s.sendto(bytes([128, 0, 0, 0, 0, 0, 0, 0]) + b"BURST", (sys.argv[2], 0))
elif cmd == "count-icmp6":
    # prints the number of different senders
    s = socket.socket(socket.AF_INET6, socket.SOCK_RAW, socket.IPPROTO_ICMPV6)
    s.settimeout(1.5)
    senders = set()
    try:
        while True:
            data, peer = s.recvfrom(2000)
            if data[0] == 128 and data[8:13] == b"BURST":
                senders.add(peer[0])
    except TimeoutError:
        print(len(senders))
elif cmd == "listen-udp":
    s = socket.socket(socket.AF_INET6, socket.SOCK_DGRAM)
    s.bind(("::", int(sys.argv[2])))
    s.settimeout(4)
    try:
        s.recvfrom(10)
        print("received", flush=True)
    except TimeoutError:
        print("nothing", flush=True)
elif cmd == "send-udp":
    addr = socket.getaddrinfo(sys.argv[2], int(sys.argv[3]), type=socket.SOCK_DGRAM)[0]
    socket.socket(addr[0], socket.SOCK_DGRAM).sendto(b"x", addr[4])
