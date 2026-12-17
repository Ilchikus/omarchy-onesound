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
    f = tempfile.NamedTemporaryFile(mode="w", dir=CONFIG, delete=False)
    try:
        with f:
            json.dump(settings, f, indent=2)
            f.write("\n")
        os.replace(f.name, SETTINGS)
    finally:
        Path(f.name).unlink(missing_ok=True)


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


class FilterError(Exception):
    """The owned filter could not be configured or verified."""


def set_params(node_id, params):
    body = " ".join('"%s" %.6f' % kv for kv in params.items())
    rc, _ = run(["pw-cli", "set-param", str(node_id), "Props", "{ params = [ %s ] }" % body], timeout=2)
    if rc:
        raise FilterError("PipeWire rejected a filter change")


def verify_params(node_id, expected):
    # pw-dump can also return an unrelated object whose serial matches the
    # requested ID. Confirm both the ID and name before trusting the data.
    rc, out = run(["pw-dump", str(node_id)], timeout=2)
    try:
        for node in ([] if rc else json.loads(out)):
            if node.get("id") != node_id:
                continue
            info = node["info"]
            if info["props"].get("node.name") != FILTER_SINK:
                continue
            params = {}
            for prop in info["params"]["Props"]:
                values = prop.get("params", [])
                params.update(zip(values[::2], values[1::2]))
            if all(abs(params[k] - v) < 0.00001 for k, v in expected.items()):
                return
    except (ValueError, KeyError, TypeError, IndexError, AttributeError):
        pass
    raise FilterError("Could not verify PipeWire filter state")


class Filter:
    def __init__(self, config):
        self.config = config
        self.sink = None
        self.level = 0.0

    def connect(self):
        nodes = find_nodes()
        sink = nodes.get(FILTER_SINK)
        if sink is None:
            self.sink = None
            return False
        # Editing the cutoff or gain during dictation must not momentarily
        # reset the crossfade to unfiltered playback.
        level = self.level if sink == self.sink else 0.0
        params = {
            "lp1:Freq": self.config["cutoff"], "lp2:Freq": self.config["cutoff"],
            "ls:Gain": 3, "gwet:Mult": (self.config["level"] / 100) ** 3,
            "level:Offset": level, "level:Ampl": 0.0, "level:Freq": 0.0,
        }
        set_params(sink, params)
        verify_params(sink, params)
        if FILTER_OUTPUT in nodes:
            rc, _ = run(["pw-cli", "set-param", str(nodes[FILTER_OUTPUT]), "Props", "{ volume = 1.0 }"], timeout=2)
            if rc:
                raise FilterError("Could not reset filter output gain")
        self.sink, self.level = sink, level
        return True

    def fade_to(self, target):
        if self.sink is None:
            raise FilterError("No filter sink")
        start = self.level
        steps = max(1, int(round((self.config["fade"] / 1000) / STEP_S)))
        for i in range(1, steps + 1):
            t = i / steps
            t = t * t * (3 - 2 * t)
            set_params(self.sink, {"level:Offset": start + (target - start) * t})
            if i < steps:
                time.sleep(STEP_S)
        verify_params(self.sink, {"level:Offset": target})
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
                channels = tuple(c["value"] for c in sink["volume"].values())
                raw = max(channels)
                level = min(VOLUME_SCALE, round(raw * VOLUME_SCALE / 65536))
                return name, {"volume": level, "mute": int(sink["mute"])}, channels
    except (ValueError, KeyError, TypeError):
        pass
    return None


def channel_levels(value, balance):
    # pactl treats a single absolute volume as "make every channel equal".
    target = round(value * 65536 / VOLUME_SCALE)
    peak = max(balance, default=0)
    if not peak:
        return (target,)
    return tuple(round(v * target / peak) for v in balance)


def write_output(name, field, value, balance):
    if field == "mute":
        return run(["pactl", "set-sink-mute", name, str(value)])[0] == 0
    levels = channel_levels(value, balance)
    return run(["pactl", "set-sink-volume", name, *map(str, levels)])[0] == 0


class Engine:
    def __init__(self, config):
        self.config = config
        self.group = self.process = self.sub = self.sink = None
        self.filter = Filter(config)
        self.last = {}
        self.balance = ()
        self.latest = {}
        self.leave_pending = False
        self.save_error = False
        self.recording = self.wet = self.mic = False
        self.preview = self.next_mic = self.next_filter = self.next_sub = 0
        self.notice = self.previous = self.problem = ""
        self.done = False
        self.events = queue.Queue()
        self.legacy = False

    def retire_output(self):
        # Keep the revision barrier, but don't announce a previous sink's
        # levels, or values from before a pause, as the current controls.
        for field, (rev, author, _) in self.latest.items():
            if author == self.config["id"]:
                self.latest[field] = (rev, author, None)

    def observe(self):
        result = read_output()
        if not result:
            self.sink, self.last, self.balance = None, {}, ()
            self.retire_output()
            return False
        name, values, channels = result
        if self.sink != name:
            self.retire_output()
            self.balance = ()
        # Keep the last nonzero channel ratios across a trip through silence.
        # Avoid accumulating rounding error on repeated programmatic writes.
        if len(channels) != len(self.balance) or (
                any(channels) and channels != channel_levels(values["volume"], self.balance)):
            self.balance = channels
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
            if not write_output(self.sink, field, value, self.balance):
                return False
            self.last[field] = value
        if change is None and self.group:
            self.group.publish(field, value)
        return True

    def disconnect(self):
        if self.group:
            self.group.close()
            self.group = None
        self.problem = ""

    def connect(self):
        self.disconnect()
        if self.leave_pending:
            return
        if self.config["key"] and (self.config["syncVolume"] or self.config["syncTalk"]):
            try:
                self.group = Group(self.config, latest=self.latest)
            except OSError:
                self.problem = "portBusy"

    def persist(self, changes):
        # Save a candidate first. Filter and Group both reference the live
        # dictionary, so mutating it before a successful replace leaks changes.
        try:
            save({**self.config, **changes})
        except OSError:
            self.save_error = True
            return False
        self.save_error = False
        self.config.update(changes)
        return True

    def stop_filter(self):
        stop(self.process)
        self.process = self.filter.sink = None
        self.filter.level = 0.0
        self.wet = False

    def filter_failed(self, error):
        # Removing our smart filter returns the graph to normal playback
        # even if pw-cli is unavailable. Rebuild and reapply on the next retry.
        log(error)
        self.stop_filter()
        self.next_filter = time.monotonic() + 2

    def update_filter(self, force=False):
        if not self.config["muffle"]:
            self.stop_filter()
            return
        if self.process is None or self.process.poll() is not None:
            self.stop_filter()
            self.legacy = "ow_muffle" in run(["pactl", "list", "short", "sinks"])[1]
            if self.legacy:
                self.next_filter = time.monotonic() + 8
                return
            self.process = child("pipewire", "-c", str(ROOT / "filter.conf"))
        if self.filter.sink is None or force:
            try:
                if self.filter.connect():
                    self.wet = bool(self.filter.level)
            except FilterError as error:
                self.filter_failed(error)
                return
        self.next_filter = time.monotonic() + (5 if self.filter.sink else .6)

    def set_wet(self, wanted):
        if self.filter.sink is not None and wanted != self.wet:
            try:
                self.filter.fade_to(float(wanted))
            except FilterError as error:
                self.filter_failed(error)
                return
            self.wet = wanted

    def issue(self):
        if self.leave_pending:
            return "leaveFailed"
        if self.save_error:
            return "saveFailed"
        if self.problem:
            return self.problem
        if self.group and self.group.failed:
            return "sendFailed"
        if self.config["muffle"] and self.filter.sink is None:
            return "legacy" if self.legacy else "filterDown"
        return ""

    def state(self):
        net = self.group
        return dict(settings={k: self.config[k] for k in DEFAULT if k != "peers"},
                    paired=bool(self.config["key"]), online=bool(net),
                    devices=sorted(net.peers) if net else [], device=self.config["id"],
                    replies=len(net.replies) if net else 0,
                    notice=self.notice, issue=self.issue(),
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
            if not self.persist({key: validate(key, req["value"])}):
                return
            if key == "syncVolume" and not self.config[key]:
                self.retire_output()
            if key in ("syncVolume", "syncTalk", "port", "peers", "discover"):
                self.connect()
            if key in ("muffle", "cutoff", "level"):
                self.update_filter(force=True)
        elif action in ("create", "join", "leave"):
            if action == "leave":
                # Fail closed even on a full disk. Keep Leave available to
                # retry removal of the saved key, and forbid reconnection.
                self.disconnect()
                self.leave_pending = True
                self.latest.clear()
                key = ""
            elif self.config["key"]:
                return
            elif action == "create":
                key = secrets.token_hex(32)
            else:
                # Clipboard access happens only after a click. Never put keys
                # in command arguments, process logs or the shell's UI state.
                key = clipboard_key()
                if not re.fullmatch("[0-9a-f]{64}", key):
                    self.notice = "invalidKey"
                    return
            if not self.persist({"key": key}):
                return
            self.latest.clear()
            self.leave_pending = False
            if action == "create":
                self.notice = "newKey"
            self.connect()
        elif action == "copy" and self.config["key"] and not self.leave_pending:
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
            self.set_wet(bool(wanted))
            if interactive:
                self.emit()
            # Only re-read the mixer on change. Bound network receive latency.
            wait = .04 if self.group else .15 if self.mic or self.wet else .5
            try:
                first = self.events.get(timeout=wait)
            except queue.Empty:
                pass

    def close(self):
        self.disconnect()
        stop(self.sub)
        self.stop_filter()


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
