#!/usr/bin/env python3
"""Tests for the Meetings service extension.

Run them with `scripts/test-extensions.sh`, which is what CI does.

Meetings is Swift, because it needs EventKit, so most of what's worth testing
lives in the program itself: `meetings --self-test` replays the meeting rules
(diffing, reminders, the morning summary, join detection, the Today rows) with
fixed clocks and an injected calendar, and exits non-zero on a failure. These
tests build it and run that, check the line protocol without starting the
service (so EventKit is never reached and nothing asks for calendar access),
and check the launcher fails cleanly where it can't build.

The Swift parts need macOS and are skipped elsewhere (CI validates extensions
on Linux). The launcher and manifest tests run everywhere.
"""

import json
import os
import pathlib
import shutil
import subprocess
import sys
import tempfile
import unittest

HERE = pathlib.Path(__file__).resolve().parent
ON_MAC = sys.platform == "darwin"


def build(into):
    """Compiles meetings.swift the way ./run does, into a scratch directory, so
    a test never leaves a build behind in the extension itself."""
    binary = pathlib.Path(into) / "meetings"
    subprocess.run(["swiftc", "-O", str(HERE / "meetings.swift"), "-o", str(binary)],
                   check=True, capture_output=True, timeout=600)
    return binary


@unittest.skipUnless(ON_MAC and shutil.which("swiftc"), "needs macOS and swiftc")
class Program(unittest.TestCase):

    @classmethod
    def setUpClass(cls):
        cls.scratch = tempfile.mkdtemp(prefix="meetings-test-")
        cls.binary = build(cls.scratch)

    @classmethod
    def tearDownClass(cls):
        shutil.rmtree(cls.scratch, ignore_errors=True)

    def test_the_meeting_rules_pass_their_self_test(self):
        # Added, moved and cancelled meetings, with a grace period for a
        # calendar re-sync; the heads-up that the start alert replaces under one
        # key and that goes five minutes after the start; joining clearing it;
        # the morning summary's time, weekdays and catch-up until noon; join
        # link and join-target parsing; the Today rows; config parsing; the
        # calendar choices and the selection rule. See
        # selfTest() in meetings.swift.
        result = subprocess.run([str(self.binary), "--self-test"],
                                capture_output=True, text=True, timeout=60)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("meetings self-test: ok", result.stdout)

    def test_before_hello_it_answers_pings_skips_unknown_types_and_stops(self):
        # No hello, so EventKit is never touched: this is the protocol alone.
        lines = [
            {"type": "something-from-a-newer-host", "x": 1},
            {"type": "ping", "id": 17},
            {"type": "stop"},
        ]
        result = subprocess.run(
            [str(self.binary)],
            input="".join(json.dumps(line) + "\n" for line in lines),
            capture_output=True, text=True, timeout=10, env={"PATH": "/usr/bin:/bin"})
        self.assertEqual(result.returncode, 0)
        # Nothing but protocol lines on stdout, and nothing before `ready`
        # except the pong the host asked for.
        out = [json.loads(line) for line in result.stdout.splitlines()]
        self.assertEqual(out, [{"type": "pong", "id": 17}])

    def test_it_exits_when_the_host_closes_stdin(self):
        result = subprocess.run([str(self.binary)], input="", capture_output=True,
                                text=True, timeout=10, env={"PATH": "/usr/bin:/bin"})
        self.assertEqual(result.returncode, 0)
        self.assertEqual(result.stdout, "")


class Launcher(unittest.TestCase):

    def copy(self, scratch):
        copy = pathlib.Path(scratch) / "meetings"
        (copy / ".build").mkdir(parents=True)
        for name in ("run", "meetings.swift", "manifest.json"):
            shutil.copy2(HERE / name, copy / name)
        return copy

    def test_without_swiftc_it_fails_with_a_reason_and_prints_nothing(self):
        # A copy with no build in it, and a PATH with nothing on it, so the
        # launcher has to build and can't. The supervisor marks it broken; what
        # matters here is that stdout stays empty, since the host would read
        # anything there as a protocol line.
        with tempfile.TemporaryDirectory() as scratch:
            copy = self.copy(scratch)
            (copy / ".build").rmdir()
            empty = pathlib.Path(scratch) / "empty-path"
            empty.mkdir()
            result = subprocess.run(["/bin/bash", str(copy / "run")], cwd=copy,
                                    capture_output=True, text=True, timeout=10,
                                    env={"PATH": str(empty)})
            self.assertNotEqual(result.returncode, 0)
            self.assertEqual(result.stdout, "")
            self.assertIn("swiftc", result.stderr)
            self.assertFalse((copy / ".build" / "meetings").exists())

    def test_it_clears_a_build_a_killed_start_left_behind(self):
        # A start the host killed mid-compile leaves .build/meetings.<pid>. The
        # next start removes those whose process is gone, and leaves alone
        # one still being written by a start that's running.
        with tempfile.TemporaryDirectory() as scratch:
            copy = self.copy(scratch)
            gone = subprocess.Popen(["/bin/sh", "-c", "exit 0"])
            gone.wait()
            (copy / ".build" / ("meetings.%d" % gone.pid)).write_text("partial")
            (copy / ".build" / ("meetings.%d" % os.getpid())).write_text("in progress")
            # /bin has rm but no swiftc, so it clears up and then can't build.
            subprocess.run(["/bin/bash", str(copy / "run")], cwd=copy,
                           capture_output=True, text=True, timeout=10,
                           env={"PATH": "/bin"})
            self.assertFalse((copy / ".build" / ("meetings.%d" % gone.pid)).exists())
            self.assertTrue((copy / ".build" / ("meetings.%d" % os.getpid())).exists())


class Manifest(unittest.TestCase):

    def setUp(self):
        with open(HERE / "manifest.json") as fh:
            self.manifest = json.load(fh)
        self.config = {entry["key"]: entry for entry in self.manifest["config"]}

    def test_it_is_a_service_asking_only_for_what_it_uses(self):
        # The calendar, and the feed its reminders are posted to.
        self.assertEqual(self.manifest["schema"], 2)
        self.assertEqual(self.manifest["mode"], "service")
        self.assertEqual(sorted(self.manifest["capabilities"]), ["calendar", "feed"])

    def test_it_asks_for_a_handshake_long_enough_to_compile(self):
        # A cold swiftc -O took 15 s on an Apple Silicon Mac; the host's usual
        # 10 s would kill every fresh install's first start.
        self.assertGreaterEqual(self.manifest["handshakeSeconds"], 60)
        self.assertLessEqual(self.manifest["handshakeSeconds"], 120)

    def test_it_has_a_today_tab(self):
        self.assertEqual(self.manifest["tab"]["label"], "Today")
        self.assertNotIn("surfaces", self.manifest)

    def test_its_config_keys_are_the_ones_the_program_reads(self):
        source = (HERE / "meetings.swift").read_text()
        for key in self.config:
            self.assertRegex(key, r"^STACKNUDGE_EXT_MEETINGS_[A-Z_]+$")
            self.assertIn('"%s"' % key, source)
        self.assertEqual(len(self.config), 7)

    def test_every_picker_default_is_one_of_its_options(self):
        # The host refuses a manifest whose default isn't among the options.
        for key, entry in self.config.items():
            kind = entry.get("type", "text")
            if kind == "choice":
                self.assertIn(entry["default"], [o["value"] for o in entry["options"]], key)
            if kind == "number":
                self.assertIn(entry["default"], entry["options"], key)
            if kind == "toggle":
                self.assertIsInstance(entry["default"], bool, key)
            self.assertTrue(entry["label"] and entry["help"], key)

    def test_the_offered_values_are_the_ones_the_program_accepts(self):
        lead = self.config["STACKNUDGE_EXT_MEETINGS_LEAD"]
        self.assertEqual([o["value"] for o in lead["options"]], ["5", "10", "15"])
        self.assertEqual(lead["default"], "10")
        time = self.config["STACKNUDGE_EXT_MEETINGS_SUMMARY_TIME"]
        self.assertEqual([o["value"] for o in time["options"]],
                         ["08:00", "08:30", "09:00", "09:30", "10:00"])
        self.assertEqual(time["default"], "09:00")
        defaults = {key: entry.get("default") for key, entry in self.config.items()}
        self.assertIs(defaults["STACKNUDGE_EXT_MEETINGS_SUMMARY"], True)
        self.assertIs(defaults["STACKNUDGE_EXT_MEETINGS_WEEKDAYS_ONLY"], True)
        self.assertIs(defaults["STACKNUDGE_EXT_MEETINGS_SUMMARY_EMPTY"], False)
        self.assertIs(defaults["STACKNUDGE_EXT_MEETINGS_JOIN"], True)

    def test_calendars_are_picked_from_a_list_the_program_offers(self):
        entry = self.config["STACKNUDGE_EXT_MEETINGS_CALENDARS"]
        self.assertEqual(entry["type"], "dynamic")
        self.assertIs(entry["multiple"], True)
        self.assertEqual(entry.get("placeholder"), "All")
        self.assertNotIn("default", entry)

    # The program answers these ids (MeetingDiff.previewNotice, covered by its self-test).
    def test_the_debug_menu_offers_the_reminder_previews(self):
        self.assertEqual([e["id"] for e in self.manifest["debug"]],
                         ["preview:soon:10", "preview:soon:5", "preview:start"])

    def test_its_tier_is_recorded_for_review(self):
        # Meetings reads the calendar, a hardware-class capability only
        # `trusted` may hold. The tier lives in the reviewer-owned
        # extensions/tiers.json rather than here, so it can't promote itself.
        tiers_path = HERE.parent / "tiers.json"
        if not tiers_path.exists():
            self.skipTest("not in a checkout of the extensions repository")
        with open(tiers_path) as fh:
            self.assertEqual(json.load(fh).get("meetings"), "trusted")


if __name__ == "__main__":
    unittest.main()
