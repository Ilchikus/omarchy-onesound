"""Optional DNS-SD hints. Only an authenticated UDP exchange establishes a peer."""
import hashlib
import hmac
import ipaddress
import queue
import re
import shutil
import subprocess
import threading
import time

SERVICE = "_onesound._udp"


def name(key, sender, port):
    body = f"os1-discovery|{sender}|{port}".encode("ascii")
    tag = hmac.new(key, body, hashlib.sha256).hexdigest()[:24]
    return f"os1-{sender}-{tag}"


def resolve(key, own_id, line):
    # avahi-browse --parsable escapes separators inside names. Ignore all
    # free-form fields, including DNS hostnames and TXT records.
    fields = line.rstrip(b"\r\n").split(b";", 9)
    if len(fields) != 10 or fields[0] != b"=" or fields[2] != b"IPv4":
        return None
    if fields[4:6] != [SERVICE.encode(), b"local"]:
        return None
    match = re.fullmatch(rb"os1-([a-f0-9]{12})-[a-f0-9]{24}", fields[3])
    if not match or not re.fullmatch(rb"[0-9]{1,5}", fields[8]):
        return None
    sender, port = match[1].decode(), int(fields[8])
    if sender == own_id or not 1 <= port <= 65535:
        return None
    if not hmac.compare_digest(fields[3], name(key, sender, port).encode()):
        return None
    try:
        ip = ipaddress.IPv4Address(fields[7].decode("ascii"))
    except ValueError:
        return None
    if not ip.is_private or ip.is_loopback or ip.is_unspecified or ip.is_reserved:
        return None
    return sender, (str(ip), port)


class Discovery:
    def __init__(self, group):
        self.group = group
        self.processes = []
        self.pending = queue.SimpleQueue()
        self.hints = {}

    def start(self):
        if not all(shutil.which(exe) for exe in ("avahi-browse", "avahi-publish-service")):
            return
        port = self.group.sock.getsockname()[1]
        instance = name(self.group.key, self.group.id, port)
        try:
            self.spawn(["avahi-publish-service", "-f", instance, SERVICE, str(port)])
            proc = self.spawn(["avahi-browse", "-fprk", "-d", "local", SERVICE], True)
        except OSError:
            self.close()
            return
        threading.Thread(target=self.read, args=(proc,), daemon=True).start()

    def spawn(self, args, capture=False):
        proc = subprocess.Popen(["setpriv", "--pdeathsig", "TERM", "--", *args],
                                stdin=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                                stdout=subprocess.PIPE if capture else subprocess.DEVNULL)
        self.processes.append(proc)
        return proc

    def read(self, proc):
        with proc.stdout as lines:
            for line in lines:
                if len(line) > 4096:
                    continue
                hint = resolve(self.group.key, self.group.id, line)
                if hint:
                    self.pending.put(hint)

    def retry(self, sender, address):
        self.hints.setdefault((sender, address), (0, time.monotonic() + 16))

    def poll(self):
        # A unicast hello lets a stateful firewall recognize replies even when
        # it dropped replies to the broadcast. Retry briefly for packet loss
        # and when two firewalls need to see an outgoing hello first.
        for _ in range(64):
            try:
                sender, address = self.pending.get_nowait()
            except queue.Empty:
                break
            self.retry(sender, address)
        now = time.monotonic()
        for hint, (due, expiry) in list(self.hints.items()):
            sender, address = hint
            if now >= expiry or sender in self.group.peers:
                del self.hints[hint]
            elif now >= due:
                self.group.send("hello", to=address)
                self.hints[hint] = (now + 4, expiry)

    def close(self):
        for proc in self.processes:
            if proc.poll() is None:
                proc.terminate()
                try:
                    proc.wait(timeout=1)
                except subprocess.TimeoutExpired:
                    proc.kill()
                    proc.wait()
        self.processes.clear()
