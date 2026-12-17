"""Run from the repository root with python3 -B -m unittest discover -s tests."""
import json
from pathlib import Path
import secrets
import tempfile
import unittest
from unittest.mock import patch

import group
import onesound as app


def config(**extra):
    return {**app.DEFAULT, "id": secrets.token_hex(6), "key": secrets.token_hex(32),
            "port": 0, "discover": False, **extra}


class TestPackets(unittest.TestCase):
    def setUp(self):
        self.sender = secrets.token_hex(6)
        self.key = secrets.token_hex(32).encode()
        self.now = group.wall()

    def packet(self, kind="volume", value=4512, sender=None):
        return group.encode(self.key, sender or self.sender, kind, value, self.now, self.now)

    def test_authentication(self):
        packet = self.packet()
        self.assertEqual(group.decode(self.key, packet, self.now),
                         (self.sender, "volume", 4512, self.now, self.now))
        for bad in [packet.replace(b"|4512|", b"|9000|"), packet[:-1], b"", b"x" * 256,
                    self.packet("mute", 2), self.packet("volume", -100),
                    self.packet("mixer", 0), self.packet(sender="<b>hello</b>")]:
            self.assertIsNone(group.decode(self.key, bad, self.now))
        self.assertIsNone(group.decode(secrets.token_bytes(32), packet, self.now))

    def test_stale_packets(self):
        for delta in [-31, 31]:
            self.assertIsNone(group.decode(self.key, self.packet(), self.now + delta * 10**6))
        self.assertIsNone(group.decode(self.key, self.packet("talk", 1), self.now + 3_000_001))

    def test_manual_peers(self):
        self.assertEqual(group.endpoint("192.0.2.1"), ("192.0.2.1", group.PORT))
        self.assertEqual(group.endpoint("192.0.2.1:1234"), ("192.0.2.1", 1234))
        for target in ["example.org", "127.0.0.1:65536", "0.0.0.0", "224.1.2.3", "a;ls"]:
            with self.assertRaises(ValueError):
                group.endpoint(target)


class TestGroup(unittest.TestCase):
    def setUp(self):
        self.nodes = []
        self.received = {}
        key = secrets.token_hex(32)
        for _ in range(5):
            n = group.Group(config(key=key), bind="127.0.0.1")
            self.nodes.append(n)
            self.received[n] = []
            self.addCleanup(n.close)
        for n in self.nodes:
            n.targets = {other.sock.getsockname() for other in self.nodes if other != n}
            n.tick(False)
        self.drain()

    def drain(self):
        for _ in range(3):
            for n in self.nodes:
                def apply(kind, value, revision):
                    self.received[n].append((kind, value))
                    return True
                n.drain(apply)

    def test_discovery_and_probe(self):
        for n in self.nodes:
            self.assertEqual(len(n.peers), len(self.nodes) - 1)
        n.probe_group()
        self.drain()
        self.assertEqual(n.replies, set(n.peers))

    def test_any_member_can_control_group_and_repeats_are_idempotent(self):
        for i, n in enumerate(self.nodes):
            n.publish("volume", 2000 + i)
            n.publish("mute", i % 2)
            n.next_hello = 0
            n.tick(False)
            self.drain()
            for other in self.nodes:
                self.assertEqual(other.latest, n.latest)
                if other != n:
                    self.assertEqual(self.received[other], [("volume", 2000 + i), ("mute", i % 2)])
                    self.received[other].clear()
                else:
                    self.assertEqual(self.received[n], [])

    def test_independent_fields_with_simultaneous_events(self):
        a, b = self.nodes[:2]
        with patch.object(group, "wall", return_value=group.wall() + 100):
            a.publish("volume", 900)
            b.publish("volume", 1600)
            a.publish("mute", 1)
            self.drain()
        for other in self.nodes:
            self.assertEqual(other.latest["volume"][2], 900 if a.id > b.id else 1600)
            self.assertEqual(other.latest["mute"][2], 1)

    def test_overlap_expiry_and_replay(self):
        a, b, c = self.nodes[:3]
        a.tick(True)
        b.tick(True)
        self.drain()
        self.assertTrue(c.active())
        stamp = c.seen[b.id, "talk"]
        repeat = group.encode(b.key, b.id, "talk", 1, stamp, stamp)
        a.tick(False)
        self.drain()
        self.assertTrue(c.active())
        with patch.object(group.time, "monotonic", return_value=group.time.monotonic() + 3.2):
            c.receive(repeat, b.sock.getsockname(), lambda *_: True)
            self.assertFalse(c.active())

    def test_feature_switches(self):
        a, b, c = self.nodes[:3]
        b.config["syncVolume"] = False
        c.config["syncTalk"] = False
        a.tick(True)
        a.publish("mute", 1)
        self.drain()
        self.assertTrue(b.active())
        self.assertFalse(c.active())
        self.assertFalse(self.received[b])
        self.assertEqual(self.received[c], [("mute", 1)])
        b.publish("volume", 1200)
        c.tick(True)
        self.drain()
        self.assertFalse(a.active())
        self.assertFalse(self.received[a])


class TestEngine(unittest.TestCase):
    def test_local_default_private_settings_and_leave(self):
        with tempfile.TemporaryDirectory() as d:
            folder = Path(d) / "onesound"
            with patch.object(app, "CONFIG", folder), patch.object(app, "SETTINGS", folder / "settings.json"):
                engine = app.Engine(app.load())
                self.addCleanup(engine.close)
                with patch.object(group.socket, "socket", side_effect=AssertionError):
                    engine.connect()
                engine.config.update(port=0, discover=False)
                engine.command({"action": "create"})
                self.assertIsNotNone(engine.group)
                self.assertEqual(app.SETTINGS.stat().st_mode & 0o777, 0o600)
                self.assertNotIn(engine.config["key"], json.dumps(engine.state()))
                engine.command({"action": "set", "name": "syncTalk", "value": False})
                engine.command({"action": "set", "name": "syncVolume", "value": False})
                self.assertIsNone(engine.group)
                engine.config["port"] = group.PORT
                engine.command({"action": "leave"})
                self.assertEqual(app.load()["key"], "")

    def test_invalid_key_leaves_pairing_unchanged(self):
        engine = app.Engine(config(key=""))
        with patch.object(app, "clipboard_key", return_value="invalid"):
            engine.command({"action": "join"})
        self.assertFalse(engine.config["key"])
        self.assertEqual(engine.notice, "invalidKey")

    def test_mixer_echo_and_sink_change(self):
        engine = app.Engine(config())
        self.addCleanup(engine.close)
        engine.connect()
        def mixer(sink="A", volume=5500):
            return sink, {"volume": volume, "mute": 0}
        with patch.object(app, "read_output", side_effect=[
            mixer(), mixer(), mixer(volume=6600), mixer(volume=4700), mixer("B")
        ]), patch.object(app, "write_output", return_value=True) as write:
            engine.observe()
            self.assertTrue(engine.apply("volume", 6600, (1, "other")))
            engine.observe()
            self.assertFalse(engine.group.latest)
            engine.observe()
            self.assertEqual(engine.group.latest["volume"][2], 4700)
            engine.observe()
            self.assertFalse(engine.group.latest)
            write.assert_called_once_with("A", "volume", 6600)

    def test_setting_bounds(self):
        for name, value in [("level", True), ("fade", -1), ("cutoff", 5001),
                            ("color", "<img src='x'>"), ("port", 0), ("key", "x")]:
            with self.assertRaises(ValueError):
                app.validate(name, value)


if __name__ == "__main__":
    unittest.main()
