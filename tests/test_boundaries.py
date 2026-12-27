"""Offline regression tests for CLI/IPC boundaries and metadata handling."""

import io
import json
import os
import struct
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path
from unittest.mock import patch

ROOT = Path(os.environ.get("VD_SOURCE", Path(__file__).resolve().parents[1]))
LINUX = ROOT / "linux"
sys.path.insert(0, str(LINUX))
import native_host as host  # noqa: E402
import video_downloader as app  # noqa: E402


def frame(obj):
    b = json.dumps(obj).encode()
    return struct.pack("<I", len(b)) + b


class Boundaries(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.dir = Path(tmp.name)
        self.state = dict(app.default_state(), DownloadDir=str(self.dir))
        for mod in (app, host):
            p = patch.object(mod, "CONFIG_DIR", self.dir)
            p.start()
            self.addCleanup(p.stop)

    def test_sites(self):
        for mod in (app, host):
            for address in (
                "https://example.org/?next=youtube.com",
                "https://notyoutube.com",
                "https://youtube.com.example.org",
                "https://box.com/",
            ):
                self.assertNotIn(mod.detect_site(address), ("YouTube", "X_Twitter", "X/Twitter"))
            self.assertEqual(mod.detect_site("https://m.YouTube.com:443/"), "YouTube")
        self.assertNotEqual(host.canonical_video_key("https://example.org/youtu.be/abcdefg"), "yt:abcdefg")

    def test_folder(self):
        for site, url in (("../outside", "https://example.org"), ("Other", "https://../path")):
            name = app.get_site_folder_name(site, url)
            self.assertNotIn(name, ("", ".", ".."))
            self.assertEqual(Path(name).name, name)

    def test_external_file_survives(self):
        f = self.dir / "personal.json"
        f.write_text("invalid input")
        self.assertNotEqual(app.run_minimal_gui_job(f, self.state), 0)
        self.assertTrue(f.exists())

    def test_cookie_private(self):
        (self.dir / "cookies.txt").write_text("mock")
        (self.dir / "cookies.txt").chmod(0o644)
        with patch("tempfile.tempdir", str(self.dir)):
            ctx = app.build_ytdlp_context("Other", self.state, "https://example.org")
            try:
                self.assertEqual(ctx["temp_cookie"].stat().st_mode & 0o777, 0o600)
                self.assertNotIn("--check-certificate=false", " ".join(ctx["args"]))
            finally:
                app.dispose_context(ctx)
            self.assertFalse(ctx["temp_cookie"].exists())

    def test_private_state(self):
        with patch.object(app, "STATE_FILE", self.dir / "launcher.json"):
            app.save_state(self.state)
            self.assertEqual(app.STATE_FILE.stat().st_mode & 0o777, 0o600)

    def test_noninteractive_cleanup(self):
        file = self.dir / "unrelated.part"
        file.touch()
        with patch("sys.stdin", io.StringIO()):
            app.clear_partial_files([self.dir], time.time())
        self.assertTrue(file.exists())

    def test_framing(self):
        messages = frame([]) + frame({"action": "ping"}) + struct.pack("<I", 8388609)
        raw = subprocess.check_output([sys.executable, str(LINUX / "native_host.py")], input=messages, timeout=3)
        responses = []
        while raw:
            (length,) = struct.unpack("<I", raw[:4])
            responses.append(json.loads(raw[4 : 4 + length])["ok"])
            raw = raw[4 + length :]
        self.assertEqual(responses, [False, True, False])

    def test_guest_preserves_login(self):
        dest = self.dir / "youtube_cookies.txt"
        dest.write_text("mock")
        for login, cookie in [(False, "invalid"), (True, "guest")]:
            self.assertFalse(host.sync_cookies("YouTube", login, cookie)["synced"])
            self.assertEqual(dest.read_text(), "mock")

    def test_stale_subtitle(self):
        (self.dir / "sub1.en.srt").write_text("previous episode")
        with (
            patch.object(app, "find_ytdlp", return_value="mock"),
            patch("subprocess.run", return_value=subprocess.CompletedProcess([], 1)),
        ):
            self.assertIsNone(
                app.fetch_subtitle_srt(
                    dict(args=[]), dict(source="official", code="en"), self.dir, "sub1", "https://example.org", "2"
                )
            )

    def test_ranges(self):
        self.assertEqual(app.parse_range_expression("4-2,5,2,99", 5), [2, 3, 4, 5])
        self.assertEqual(app.format_compact_index_spec([1, 2, 3, 5]), "1-3,5")

    def test_large_stderr(self):
        # Run in a subprocess to bound a regression to the former pipe deadlock.
        code = """import sys, video_downloader as vd
vd.find_ytdlp = lambda: sys.executable
info = vd.fetch_ytdlp_json({'args': ['-c', 'import sys;sys.stderr.write("x"*1000000);print("{}")']}, [], "https://example.org")
assert info == {}
"""
        subprocess.run([sys.executable, "-c", code], cwd=LINUX, timeout=5, check=True)

    def test_configuration(self):
        conf = self.dir / "yt-dlp.conf"
        conf.write_text("# custom\n")
        with patch.multiple(app, LOCAL_CONF=conf, STATE_FILE=self.dir / "launcher.json", BIN_DIR=self.dir / "bin"):
            app.STATE_FILE.write_text(
                json.dumps(dict(Proxy=42, DownloadDir=[], SiteSubfolder=False, futureKey="keep"))
            )
            st = app.load_state()
            self.assertEqual(st["Proxy"], "")
            self.assertIsInstance(st["DownloadDir"], str)
            self.assertIs(st["SiteSubfolder"], False)
            app.save_state(st)
            self.assertEqual(json.loads(app.STATE_FILE.read_text())["futureKey"], "keep")
            self.assertEqual(conf.read_text(), "# custom\n")

    def test_symlink_and_shortcut(self):
        sub = self.dir / "YouTube"
        sub.symlink_to(self.dir.parent, target_is_directory=True)
        with self.assertRaises(ValueError):
            app.get_effective_download_dir("YouTube", self.state)
        media = self.dir / "test.mp4"
        media.touch()
        target = self.dir / "unchanged"
        target.write_text("keep")
        desktop = media.with_suffix(".desktop")
        desktop.symlink_to(target)
        app.write_url_shortcut_for_media(str(media), "https://example.org/", self.state)
        self.assertEqual(target.read_text(), "keep")
        self.assertFalse(desktop.is_symlink())

    def test_host_failure_and_distinct_jobs(self):
        import vd_common

        ipc = self.dir / "ipc"
        msg = dict(
            url="https://example.org/a",
            site="YouTube",
            hasLoginCookie=True,
            cookiesNetscape="# Netscape HTTP Cookie File\nexample.org\tFALSE\t/\tFALSE\t0\tfixture\tfake\n",
        )
        with (
            patch.object(vd_common, "RUNTIME_DIR", ipc),
            patch.object(host, "INSTANCE_FILE", ipc / "instance.json"),
            patch.object(host, "gui_ready", return_value=True),
            patch.object(host, "launch_minimal_gui") as launch,
            patch.object(host, "read_existing_instance", return_value=dict(canonicalKey="other", pid=42)),
            patch("os.killpg") as signal_group,
        ):
            launch.side_effect = OSError("test")
            with self.assertRaises(OSError):
                host.handle_download(msg)
            self.assertEqual(list(ipc.glob("vd_*")), [])
            launch.side_effect = None
            launch.return_value = 123
            self.assertEqual(host.handle_download(msg)["site"], "Other")
            self.assertEqual(ipc.stat().st_mode & 0o777, 0o700)
            self.assertEqual(len(list(ipc.glob("vd_*"))), 2)
            for path in ipc.glob("vd_*"):
                self.assertEqual(path.stat().st_mode & 0o777, 0o600)
            signal_group.assert_not_called()

    def test_record_with_separator(self):
        filename = self.dir / "name@@URL@@test.mp4"
        filename.touch()
        url = "https://example.org/a"
        record = self.dir / "rec"
        record.write_text(json.dumps([str(filename), url]) + "\n")
        self.assertEqual(app.read_downloaded_entries(record), [(str(filename), url)])

    def test_disabled_updates(self):
        self.state["AutoUpdate"] = False
        with patch("threading.Thread") as thread:
            app.start_background_maintenance(self.state)
            thread.assert_not_called()

    def test_native_headless(self):
        with patch.dict(os.environ, {"DISPLAY": ""}), patch.object(host, "launch_minimal_gui") as launch:
            self.assertFalse(host.handle_download(dict(url="https://example.org/"))["ok"])
            launch.assert_not_called()

    def test_single_probe(self):
        payload = {
            "streams": [
                dict(codec_type="audio", codec_name="aac"),
                dict(codec_type="video", width=320, height=240),
            ],
            "format": {"duration": "3.5"},
        }
        with (
            patch.object(app, "find_tool", return_value="ffprobe"),
            patch.object(app, "run_capture", return_value=(0, json.dumps(payload))) as run,
        ):
            self.assertEqual(app.probe_video_info("fixture"), (320, 240, 3.5, "aac"))
            run.assert_called_once()
