"""Regression cases for group changes, mixer balance and filter failures."""
import json
from pathlib import Path
import secrets
import tempfile
import unittest
from unittest.mock import Mock, patch

import group
import onesound as app


def config():
    return dict(app.DEFAULT, id=secrets.token_hex(6), key=secrets.token_hex(32),
                port=0, discover=False, muffle=False)


class PairingTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        path = Path(tmp.name) / "settings.json"
        files = patch.multiple(app, CONFIG=path.parent, SETTINGS=path)
        files.start()
        self.addCleanup(files.stop)
        # Even when testing the service's reconnect path, bind only loopback.
        loopback = patch.object(app, "Group", side_effect=lambda cfg, **kw:
                         group.Group(cfg, bind="127.0.0.1", **kw))
        loopback.start()
        self.addCleanup(loopback.stop)
        self.engine = app.Engine(config())
        self.addCleanup(self.engine.close)
        self.engine.connect()

    def test_unrelated_toggle_cannot_unmute_or_raise_volume(self):
        engine = self.engine
        peer = group.Group(dict(config(), key=engine.config["key"]), bind="127.0.0.1")
        self.addCleanup(peer.close)
        mixer = {"volume": 4500, "mute": 1}

        def write(_, field, value, balance):
            mixer[field] = value
            return True

        def advertise():
            peer.targets = {engine.group.sock.getsockname()}
            peer.next_hello = 0
            peer.tick(False)
            engine.group.drain(engine.apply)

        with patch.object(app, "read_output", side_effect=lambda: ("A", mixer.copy(), (64000,))), \
             patch.object(app, "write_output", side_effect=write):
            peer.publish("volume", 9000)
            peer.publish("mute", 0)
            advertise()
            self.assertEqual(mixer, {"volume": 9000, "mute": 0})
            engine.group.peers.clear()  # peer misses both newer changes
            engine.command(dict(action="volume", value=1200))
            engine.command(dict(action="mute", value=1))
            for name, value in [("syncTalk", False), ("peers", []), ("syncVolume", False),
                                ("syncVolume", True), ("syncTalk", True)]:
                engine.command(dict(action="set", name=name, value=value))
                if engine.group:
                    advertise()
                self.assertEqual(mixer, {"volume": 1200, "mute": 1})
            engine.command(dict(action="leave"))
            engine.command(dict(action="create"))
            self.assertEqual(engine.group.latest, {})

    def test_leave_failure_immediately_stops_sync_and_allows_retry(self):
        engine = self.engine
        sock = engine.group.sock
        with patch.object(app, "save", side_effect=OSError("disk full")):
            engine.command(dict(action="leave"))
        self.assertEqual(sock.fileno(), -1)
        self.assertIsNone(engine.group)
        self.assertTrue(engine.state()["paired"])  # key is still on disk
        self.assertFalse(engine.state()["online"])
        self.assertEqual(engine.state()["issue"], "leaveFailed")
        engine.command(dict(action="set", name="syncTalk", value=False))
        self.assertIsNone(engine.group)
        engine.command(dict(action="leave"))
        self.assertFalse(engine.state()["paired"])
        self.assertFalse(engine.state()["issue"])
        self.assertEqual(json.loads(app.SETTINGS.read_text())["key"], "")

    def test_failed_replace_does_not_change_live_config_or_leave_key_copy(self):
        engine = self.engine
        net = engine.group
        with patch.object(app.os, "replace", side_effect=OSError("read-only")):
            engine.command(dict(action="set", name="syncVolume", value=False))
        self.assertIs(net, engine.group)
        self.assertTrue(engine.config["syncVolume"])
        self.assertTrue(net.config["syncVolume"])
        self.assertEqual(engine.issue(), "saveFailed")
        self.assertEqual(list(app.CONFIG.iterdir()), [])


class BalanceTests(unittest.TestCase):
    def test_preserve_relative_channel_gains(self):
        self.assertEqual(app.channel_levels(5000, (30, 60)), (16384, 32768))
        self.assertEqual(app.channel_levels(5000, (0, 60, 30, 15)), (0, 32768, 16384, 8192))
        self.assertEqual(app.channel_levels(5000, (0, 0)), (32768,))

    def test_silence_and_a_new_sink(self):
        engine = app.Engine(config())
        start = ("A", {"volume": 6000, "mute": 0}, (0, 39322))
        zero = ("A", {"volume": 0, "mute": 0}, (0, 0))
        other = ("B", {"volume": 2000, "mute": 0}, (13107, 13107))
        with patch.object(app, "read_output", side_effect=[start, zero, other]), \
             patch.object(app, "run", return_value=(0, "")) as run:
            engine.apply("volume", 0)
            engine.apply("volume", 5000)
            run.assert_called_with(["pactl", "set-sink-volume", "A", "0", "32768"])
            engine.apply("volume", 5000)
            run.assert_called_with(["pactl", "set-sink-volume", "B", "32768", "32768"])


class FilterTests(unittest.TestCase):
    def test_failed_release_removes_filter_then_retries(self):
        engine = app.Engine(dict(config(), muffle=True, fade=0))
        old = engine.process = Mock()
        engine.filter.sink = 123
        engine.filter.level = 1.0
        engine.wet = True
        with patch.object(app, "run", return_value=(1, "")), patch.object(app, "stop") as stop, \
             patch.object(app, "log"):
            engine.set_wet(False)
            stop.assert_called_once_with(old)
        self.assertIsNone(engine.process)
        self.assertFalse(engine.wet)
        self.assertEqual(engine.issue(), "filterDown")
        self.assertGreater(engine.next_filter, 0)
        with patch.object(app, "child") as new, patch.object(app, "run", return_value=(0, "")), \
             patch.object(app, "find_nodes", return_value={app.FILTER_SINK: 456}), \
             patch.object(app, "verify_params"):
            engine.update_filter()
            new.assert_called_once()
            self.assertEqual(engine.issue(), "")
            engine.set_wet(True)
            self.assertTrue(engine.wet)
            engine.set_wet(False)
            self.assertFalse(engine.wet)

    def test_verify_actual_node_and_detect_silent_write_failure(self):
        data = [{"id": 4, "info": {}},
                {"id": 5, "info": {"props": {"node.name": app.FILTER_SINK},
                                    "params": {"Props": [{"params": ["level:Offset", 1.0]}]}}}]
        with patch.object(app, "run", return_value=(0, json.dumps(data))):
            app.verify_params(5, {"level:Offset": 1.0})
            with self.assertRaises(app.FilterError):
                app.verify_params(5, {"level:Offset": 0.0})

    def test_settings_change_keeps_active_crossfade(self):
        effect = app.Filter(app.DEFAULT)
        effect.sink, effect.level = 123, 1.0
        with patch.object(app, "find_nodes", return_value={app.FILTER_SINK: 123}), \
             patch.object(app, "set_params") as send, patch.object(app, "verify_params"):
            self.assertTrue(effect.connect())
            self.assertEqual(send.call_args.args[1]["level:Offset"], 1.0)


if __name__ == "__main__":
    unittest.main()
