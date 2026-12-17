"""OneSound authenticated LAN group. This module has no audio dependencies."""
import hashlib
import hmac
import ipaddress
import re
import socket
import time

from discovery import Discovery

PORT = 47812
WINDOW = 30_000_000
LIMITS = {"hello": 0, "ping": 2**52, "pong": 2**52, "talk": 1, "volume": 10000, "mute": 1}


def wall():
    return time.time_ns() // 1000


def endpoint(value):
    host, _, port = value.strip().partition(":")
    host = ipaddress.IPv4Address(host)
    number = int(port or PORT)
    if host.is_multicast or host.is_unspecified or not 1 <= number <= 65535:
        raise ValueError("Invalid address")
    return str(host), number


def encode(key, sender, field, value, rev, sent):
    body = f"os1|{sender}|{field}|{value}|{rev}|{sent}".encode("ascii")
    return body + b"|" + hmac.new(key, body, hashlib.sha256).hexdigest().encode("ascii")


def decode(key, data, now):
    if not 80 <= len(data) <= 200:
        return None
    body, _, sig = data.rpartition(b"|")
    if not hmac.compare_digest(sig, hmac.new(key, body, hashlib.sha256).hexdigest().encode()):
        return None
    try:
        version, sender, kind, value, rev, sent = body.decode("ascii").split("|")
        if version != "os1" or not re.fullmatch("[0-9a-f]{12}", sender) or kind not in LIMITS:
            return None
        value, rev, sent = int(value), int(rev), int(sent)
        if not (0 <= value <= LIMITS[kind] and 0 < rev <= sent + WINDOW and abs(now - sent) <= WINDOW):
            return None
        if kind == "talk" and abs(now - sent) > 3_000_000:
            return None
        return sender, kind, value, rev, sent
    except ValueError:
        return None


class Group:
    """One UDP socket per installation. Discover with signed beacons, then use unicast."""

    def __init__(self, config, bind="0.0.0.0", *, latest=None):
        self.id = config["id"]
        self.key = config["key"].encode("ascii")
        if not re.fullmatch(b"[a-f0-9]{64}", self.key):
            raise ValueError("Invalid group key")
        self.config = config
        self.targets = {endpoint(t) for t in config["peers"]}
        if config["discover"]:
            self.targets.add(("255.255.255.255", PORT))
        self.sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        try:
            self.sock.setsockopt(socket.SOL_SOCKET, socket.SO_BROADCAST, 1)
            self.sock.bind((bind, config["port"]))
            self.sock.setblocking(False)
        except Exception:
            self.sock.close()
            raise
        self.peers = {}  # installation id -> (address, last seen)
        self.seen = {}
        self.until = {}
        # Ordering belongs to the pairing, not the lifetime of this socket.
        self.latest = latest if latest is not None else {}
        self.talking = False
        self.next_hello = self.next_talk = 0
        self.probe = 0
        self.replies = set()
        self.failed = False
        self.discovery = Discovery(self)
        if config["discover"]:
            self.discovery.start()

    def send(self, kind, value=0, rev=None, to=None):
        now = wall()
        packet = encode(self.key, self.id, kind, value, rev or now, now)
        targets = {to} if to else {a for a, _ in self.peers.values()}
        if not to:
            targets.update(self.targets if kind == "hello" else
                           (a for a in self.targets if a[0] != "255.255.255.255"))
        for addr in targets:
            try:
                self.sock.sendto(packet, addr)
            except OSError:
                self.failed = True

    def probe_group(self):
        self.replies.clear()
        self.probe = wall()
        self.send("hello")
        self.send("ping", self.probe)

    def publish(self, field, value):
        if not self.config["syncVolume"]:
            return
        rev = max(wall(), self.latest.get(field, (0,))[0] + 1)
        self.latest[field] = (rev, self.id, value)
        self.send(field, value, rev)

    def tick(self, talking):
        self.discovery.poll()
        now = time.monotonic()
        for other, (address, last) in list(self.peers.items()):
            if now - last > 13:
                self.peers.pop(other)
                if self.config["discover"]:
                    self.discovery.retry(other, address)
                self.replies.discard(other)
                self.until.pop(other, None)
        self.seen = {k: v for k, v in self.seen.items() if v > wall() - WINDOW}
        if now >= self.next_hello:
            self.failed = False
            self.send("hello")
            self.next_hello = now + 4
            if self.config["syncVolume"]:
                for field, (rev, author, value) in self.latest.items():
                    if author == self.id and value is not None:
                        self.send(field, value, rev)
        talking = talking and self.config["syncTalk"]
        if talking != self.talking or (talking and now >= self.next_talk):
            self.send("talk", int(talking))
            self.next_talk = now + 0.9
            self.talking = talking

    def active(self):
        now = time.monotonic()
        return self.config["syncTalk"] and any(t > now for t in self.until.values())

    def receive(self, data, address, apply):
        message = decode(self.key, data, wall())
        if not message:
            return
        sender, kind, value, rev, sent = message
        if sender == self.id or sent <= self.seen.get((sender, kind), 0):
            return
        self.seen[sender, kind] = sent
        now = time.monotonic()
        new = sender not in self.peers or self.peers[sender][0] != address
        self.peers[sender] = (address, now)
        if new:
            self.send("hello", to=address)
            if self.talking:
                self.send("talk", 1, to=address)
            self.next_hello = 0
        if kind == "ping":
            self.send("pong", value, to=address)
        elif kind == "pong" and self.probe and value == self.probe:
            self.replies.add(sender)
        elif kind == "talk" and self.config["syncTalk"]:
            self.until[sender] = now + 3 if value else 0
        elif kind in ("volume", "mute") and self.config["syncVolume"]:
            change = (rev, sender)
            if change <= self.latest.get(kind, (0, ""))[:2]:
                return
            # apply reads the local mixer first, in case a key event is still queued.
            if apply(kind, value, change):
                self.latest[kind] = (rev, sender, value)

    def drain(self, apply):
        for _ in range(128):  # leave time for audio and control messages under load
            try:
                data, address = self.sock.recvfrom(256)
            except BlockingIOError:
                break
            self.receive(data, address, apply)

    def close(self):
        if self.talking:
            self.send("talk", 0)
        self.sock.close()
        self.discovery.close()
