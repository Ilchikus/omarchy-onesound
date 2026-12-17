#!/usr/bin/env python3
"""OneSound Linux helper. Owned by the shell plugin or a standalone user process."""
import fcntl
import getpass
import json
import os
from pathlib import Path
import queue
import re
import secrets
import select
import signal
import subprocess
import sys
import tempfile
import threading
import time

ROOT = Path(__file__).resolve().parent
sys.path.insert(0, str(ROOT))
from group import Group, PORT, endpoint

CONFIG = Path(os.environ.get("XDG_CONFIG_HOME") or Path.home() / ".config") / "onesound"
SETTINGS = CONFIG / "settings.json"
DEFAULT = dict(glow=True, intensity=65, sensitivity=100, color="theme",
               muffle=True, level=60, cutoff=700, fade=250,
               syncVolume=True, syncTalk=True, discover=True, port=PORT, peers=[])
BOUNDS = dict(intensity=(10, 100), sensitivity=(25, 200), level=(0, 100),
              cutoff=(150, 5000), fade=(0, 1000), port=(1, 65535))
FILTER_SINK = "onesound_filter"
FILTER_OUTPUT = FILTER_SINK + ".output"
OW_BINARY = "open-whispr-app"
OW_NODE = "open-whispr"
STEP_S = 0.02
VOLUME_SCALE = 10000


def validate(key, value):
    if key not in DEFAULT or type(value) is not type(DEFAULT[key]):
        raise ValueError("Invalid setting")
    if key in BOUNDS and not BOUNDS[key][0] <= value <= BOUNDS[key][1]:
        raise ValueError("Out of range")
    if key == "color" and value != "theme" and not re.fullmatch(r"#[a-fA-F0-9]{6}", value):
        raise ValueError("Use #rrggbb or theme")
    if key == "peers":
        for peer in value:
            if not isinstance(peer, str):
                raise ValueError("Expected IP addresses")
            endpoint(peer)
    return value


def load():
    settings = {**DEFAULT, "id": secrets.token_hex(6), "key": ""}
    if SETTINGS.exists():
        saved = json.loads(SETTINGS.read_text())
        if not isinstance(saved, dict):
            raise ValueError("Expected a JSON object")
        for key in DEFAULT.keys() & saved.keys():
            settings[key] = validate(key, saved[key])
        for key, pattern in [("key", "[0-9a-f]{64}|"), ("id", "[0-9a-f]{12}")]:
            if key in saved:
                if not isinstance(saved[key], str) or not re.fullmatch(pattern, saved[key]):
                    raise ValueError("Invalid " + key)
                settings[key] = saved[key]
    return settings


def save(settings):
    CONFIG.mkdir(mode=0o700, parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(mode="w", dir=CONFIG, delete=False) as f:
        json.dump(settings, f, indent=2)
        f.write("\n")
    os.replace(f.name, SETTINGS)


def log(*args):
    print(*args, file=sys.stderr, flush=True)


def child(*args):
    # No stale filter or subscriber if the shell/helper is killed.
    return subprocess.Popen(["setpriv", "--pdeathsig", "TERM", "--", *args],
                            stdin=subprocess.DEVNULL,
                            stdout=subprocess.PIPE if args[0] == "pactl" else subprocess.DEVNULL,
                            text=True, env={**os.environ, "LC_ALL": "C"})


def stop(p):
    if p is not None and p.poll() is None:
        p.terminate()
        try:
            p.wait(timeout=2)
        except subprocess.TimeoutExpired:
            p.kill()
            p.wait()


def run(cmd, timeout=3):
    try:
        r = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
        return r.returncode, r.stdout
    except (OSError, UnicodeError, subprocess.TimeoutExpired):
        return 1, ""


def clipboard_key():
    # Ignore non-text selections. Never buffer a large or unbounded clipboard.
    with subprocess.Popen(["wl-paste", "--type", "text", "--no-newline"],
                          stdout=subprocess.PIPE, stderr=subprocess.DEVNULL) as p:
        try:
            data = bytearray()
            end = time.monotonic() + 3
            while len(data) < 128:
                if not select.select([p.stdout], [], [], max(0, end - time.monotonic()))[0]:
                    return ""
                chunk = os.read(p.stdout.fileno(), 128 - len(data))
                if not chunk:
                    return data.strip().decode("ascii") if p.wait(timeout=1) == 0 else ""
                data.extend(chunk)
            return ""
        except (UnicodeError, subprocess.TimeoutExpired):
            return ""
        finally:
            stop(p)


# ---------------------------------------------------------------- PipeWire

def find_nodes():
    """{node.name: id} for the filter's sink and output nodes."""
    rc, out = run(["pw-dump"], timeout=5)
    found = {}
    if rc != 0:
        return found
    try:
        for o in json.loads(out):
            p = ((o.get("info") or {}).get("props")) or {}
            if o.get("type", "").endswith(":Node") and p.get("node.name") in (FILTER_SINK, FILTER_OUTPUT):
                found[p["node.name"]] = o["id"]
    except ValueError:
        pass
    return found


def set_params(node_id, params):
    body = " ".join('"%s" %.6f' % kv for kv in params.items())
    run(["pw-cli", "set-param", str(node_id), "Props", "{ params = [ %s ] }" % body], timeout=2)


class Filter:
    def __init__(self, config):
        self.config = config
        self.sink = None
        self.level = 0.0

    def connect(self):
        nodes = find_nodes()
        self.sink = nodes.get(FILTER_SINK)
        if self.sink is None:
            return False
        # Settings only change while idle (wet path silent), so this is inaudible.
        set_params(self.sink, {
            "lp1:Freq": self.config["cutoff"], "lp2:Freq": self.config["cutoff"],
            "ls:Gain": 3, "gwet:Mult": (self.config["level"] / 100) ** 3,
            "level:Offset": 0.0, "level:Ampl": 0.0, "level:Freq": 0.0,
        })
        self.level = 0.0
        if FILTER_OUTPUT in nodes:
            # The filter's own output must always be at unity gain.
            run(["pw-cli", "set-param", str(nodes[FILTER_OUTPUT]), "Props", "{ volume = 1.0 }"], timeout=2)
        return True

    def fade_to(self, target):
        if self.sink is None and not self.connect():
            log("filter sink 'onesound_filter' not found")
            return
        start = self.level
        steps = max(1, int(round((self.config["fade"] / 1000) / STEP_S)))
        for i in range(1, steps + 1):
            t = i / steps
            t = t * t * (3 - 2 * t)  # ease in/out
            self.level = start + (target - start) * t
            set_params(self.sink, {"level:Offset": self.level})
            if i < steps:
                time.sleep(STEP_S)
        self.level = target


# ---------------------------------------------------------------- OpenWhispr

def ow_mic_open():
    rc, out = run(["pactl", "-f", "json", "list", "source-outputs"])
    if rc != 0:
        return False
    try:
        for so in json.loads(out):
            p = so.get("properties") or {}
            if p.get("application.process.binary") == OW_BINARY or p.get("node.name") == OW_NODE:
                return True
    except ValueError:
        pass
    return False


def ow_status():
    rc, out = run(["busctl", "--user", "call", "com.openwhispr.App", "/com/openwhispr/App",
                   "com.openwhispr.App", "GetStatus"], timeout=1)
    if rc != 0:
        return "idle"
    return out.strip().split(" ", 1)[-1].strip('"')


def read_output():
    rc, name = run(["pactl", "get-default-sink"])
    name = name.strip()
    if rc or not name or name in (FILTER_SINK, "ow_muffle"):
        return None
    rc, data = run(["pactl", "-f", "json", "list", "sinks"])
    if rc:
        return None
    try:
        for sink in json.loads(data):
            if sink["name"] == name:
                raw = max(c["value"] for c in sink["volume"].values())
                level = min(VOLUME_SCALE, round(raw * VOLUME_SCALE / 65536))
                return name, {"volume": level, "mute": int(sink["mute"])}
    except (ValueError, KeyError, TypeError):
        pass
    return None


def write_output(name, field, value):
    if field == "mute":
        return run(["pactl", "set-sink-mute", name, str(value)])[0] == 0
    return run(["pactl", "set-sink-volume", name, str(round(value * 65536 / VOLUME_SCALE))])[0] == 0


class Engine:
    def __init__(self, config):
        self.config = config
        self.group = self.process = self.sub = self.sink = None
        self.filter = Filter(config)
        self.last = {}
        self.recording = self.wet = self.mic = False
        self.preview = self.next_mic = self.next_filter = self.next_sub = 0
        self.notice = self.previous = self.problem = ""
        self.done = False
        self.events = queue.Queue()
        self.legacy = False

    def observe(self):
        result = read_output()
        if not result:
            self.sink, self.last = None, {}
            return False
        name, values = result
        if self.group and self.sink != name:
            # Do not keep advertising the previous device's settings.
            self.group.latest = {k: v for k, v in self.group.latest.items() if v[1] != self.group.id}
        if self.group and self.sink == name:
            for field, value in values.items():
                if self.last[field] != value:
                    self.group.publish(field, value)
        self.sink, self.last = name, values
        return True

    def apply(self, field, value, change=None):
        if not self.observe():
            return False
        if change and change <= self.group.latest.get(field, (0, ""))[:2]:
            return False
        if self.last[field] != value:
            if not write_output(self.sink, field, value):
                return False
            self.last[field] = value
        if change is None and self.group:
            self.group.publish(field, value)
        return True

    def connect(self):
        if self.group:
            self.group.close()
            self.group = None
        self.problem = ""
        if self.config["key"] and (self.config["syncVolume"] or self.config["syncTalk"]):
            try:
                self.group = Group(self.config)
            except OSError:
                self.problem = "portBusy"

    def update_filter(self, force=False):
        if not self.config["muffle"]:
            stop(self.process)
            self.process = self.filter.sink = None
            self.wet = False
            return
        if self.process is None or self.process.poll() is not None:
            # Avoid stacking effects if upgrading from an existing setup.
            self.legacy = "ow_muffle" in run(["pactl", "list", "short", "sinks"])[1]
            if self.legacy:
                self.next_filter = time.monotonic() + 8
                return
            self.process = child("pipewire", "-c", str(ROOT / "filter.conf"))
            self.filter.sink = None
            self.wet = False
        if self.filter.sink is None or force:
            if self.filter.connect():
                self.wet = False
        self.next_filter = time.monotonic() + (5 if self.filter.sink else .6)

    def state(self):
        net = self.group
        return dict(settings={k: self.config[k] for k in DEFAULT if k != "peers"},
                    paired=bool(self.config["key"]), online=bool(net),
                    devices=sorted(net.peers) if net else [], device=self.config["id"],
                    replies=len(net.replies) if net else 0,
                    notice=self.notice, issue=self.problem or ("sendFailed" if net and net.failed else
                    "legacy" if self.legacy and self.config["muffle"] else
                    "filterDown" if self.config["muffle"] and not self.filter.sink else ""),
                    talking=self.recording, wet=self.wet,
                    volume=self.last.get("volume", 0), muted=bool(self.last.get("mute", 0)),
                    mixer=bool(self.last))

    def emit(self):
        text = json.dumps(self.state(), separators=(",", ":"))
        if self.previous != text:
            print(text, flush=True)
            self.previous = text

    def command(self, req):
        action = req.get("action")
        self.notice = ""
        if action in ("volume", "mute"):
            value = req.get("value")
            if type(value) is not int or not 0 <= value <= (1 if action == "mute" else 10000):
                raise ValueError("Invalid mixer value")
            if not self.apply(action, value):
                self.notice = "noMixer"
        elif action == "preview":
            self.preview = time.monotonic() + 2.5
        elif action == "set":
            key = req["name"]
            self.config[key] = validate(key, req["value"])
            save(self.config)
            if key in ("syncVolume", "syncTalk", "port", "peers", "discover"):
                self.connect()
            if key in ("muffle", "cutoff", "level"):
                self.update_filter(force=True)
        elif action in ("create", "join", "leave"):
            if action == "leave":
                key = ""
            elif action == "create":
                if self.config["key"]:
                    return
                key = secrets.token_hex(32)
            else:
                # Clipboard access happens only after a click. Never put keys
                # in command arguments, process logs or the shell's UI state.
                key = clipboard_key()
                if not re.fullmatch("[0-9a-f]{64}", key):
                    self.notice = "invalidKey"
                    return
            self.config["key"] = key
            if action == "create":
                self.notice = "newKey"
            save(self.config)
            self.connect()
        elif action == "copy" and self.config["key"]:
            p = subprocess.run(["wl-copy", "--sensitive"], input=self.config["key"], text=True,
                               stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=3)
            self.notice = "copied" if p.returncode == 0 else "clipboardFailed"
        elif action == "probe" and self.group:
            self.group.probe_group()
            self.notice = "probed"
        elif action == "quit":
            self.done = True

    def subscribe(self):
        self.sub = child("pactl", "subscribe")
        def watch(proc):
            for line in proc.stdout:
                if "source-output" in line:
                    self.events.put("mic")
                elif " on sink #" in line or " on server #" in line:
                    self.events.put("output")
                if " on sink #" in line and "'new'" in line:
                    self.events.put("sink")
        threading.Thread(target=watch, args=(self.sub,), daemon=True).start()
        self.events.put("mic")
        self.events.put("output")
        self.next_sub = time.monotonic() + 3

    def run(self, interactive):
        if interactive:
            def commands():
                # A dedicated reader avoids a lock on sys.stdin at interpreter exit.
                for line in os.fdopen(os.dup(0), encoding="utf-8"):
                    if len(line) < 65536:
                        self.events.put(("cmd", line))
                self.events.put(("cmd", '{"action":"quit"}'))
            threading.Thread(target=commands, daemon=True).start()
        self.connect()
        self.subscribe()
        self.update_filter()
        first = None
        while not self.done:
            now = time.monotonic()
            if self.sub.poll() is not None and now >= self.next_sub:
                self.subscribe()
            if self.config["muffle"] and now >= self.next_filter:
                self.update_filter()
            if self.group:
                self.group.drain(self.apply)
            pending = set()
            for _ in range(256):
                try:
                    e = first if first is not None else self.events.get_nowait()
                    first = None
                except queue.Empty:
                    break
                if isinstance(e, tuple):
                    try:
                        req = json.loads(e[1])
                        if isinstance(req, dict):
                            self.command(req)
                    except (ValueError, KeyError, TypeError, OSError, subprocess.TimeoutExpired):
                        self.notice = "invalidSetting"
                else:
                    pending.add(e)
            if "output" in pending:
                self.observe()
            if "sink" in pending and self.process and find_nodes().get(FILTER_SINK) != self.filter.sink:
                self.update_filter(force=True)
            if "mic" in pending:
                self.mic = ow_mic_open()
                self.next_mic = 0
            if now >= self.next_mic:
                self.recording = self.mic and ow_status() == "recording"
                self.next_mic = now + .18 if self.mic else float("inf")
            if self.group:
                self.group.tick(self.recording)
            wanted = self.config["muffle"] and (self.recording or now < self.preview or
                                                 (self.group is not None and self.group.active()))
            if self.filter.sink and bool(wanted) != self.wet:
                self.filter.fade_to(float(wanted))
                self.wet = bool(wanted)
            if interactive:
                self.emit()
            # Only re-read the mixer on change. Bound network receive latency.
            wait = .04 if self.group else .15 if self.mic or self.wet else .5
            try:
                first = self.events.get(timeout=wait)
            except queue.Empty:
                pass

    def close(self):
        if self.group:
            self.group.close()
        stop(self.sub)
        stop(self.process)


def main():
    actions = ("--plugin", "--standalone", "--create", "--join", "--leave")
    if len(sys.argv) != 2 or sys.argv[1] not in actions:
        sys.exit("Usage: onesound.py " + " | ".join(actions))
    action = sys.argv[1]
    os.umask(0o077)
    CONFIG.mkdir(mode=0o700, parents=True, exist_ok=True)
    with (CONFIG / "run.lock").open("a") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            sys.exit("OneSound is already running")
        config = load()
        if action in ("--create", "--join", "--leave"):
            if action != "--leave" and config["key"]:
                sys.exit("Already paired. Use --leave before changing groups.")
            if action == "--join":
                if not sys.stdin.isatty():
                    sys.exit("Please join from an interactive terminal.")
                key = getpass.getpass("Paste your OneSound group key: ").strip()
                if not re.fullmatch("[0-9a-f]{64}", key):
                    sys.exit("Invalid group key.")
            else:
                key = secrets.token_hex(32) if action == "--create" else ""
            config["key"] = key
            save(config)
            print(f"Saved {SETTINGS}. Run with --standalone to start.")
            return
        if not SETTINGS.exists():
            save(config)
        engine = Engine(config)
        def finish(*_):
            engine.done = True
        signal.signal(signal.SIGTERM, finish)
        signal.signal(signal.SIGINT, finish)
        try:
            engine.run(action == "--plugin")
        finally:
            engine.close()


if __name__ == "__main__":
    main()
