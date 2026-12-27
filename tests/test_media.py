"""Integration tests. No site accounts, outbound media or system installs."""

import functools
import http.server
import json
import os
import shutil
import struct
import subprocess
import sys
import tempfile
import threading
import unittest
from pathlib import Path

ROOT = Path(os.environ.get("VD_SOURCE", Path(__file__).resolve().parents[1]))
LINUX = ROOT / "linux"
sys.path.insert(0, str(LINUX))
import video_downloader as app  # noqa: E402


class QuietHandler(http.server.SimpleHTTPRequestHandler):
    def log_message(self, *args):
        pass


@unittest.skipUnless(all(shutil.which(t) for t in ("ffmpeg", "ffprobe", "yt-dlp")), "requires FFmpeg and yt-dlp")
class Media(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        tmp = tempfile.TemporaryDirectory()
        cls.addClassCleanup(tmp.cleanup)
        cls.web = Path(tmp.name)
        cls.clip = cls.web / "clip.mp4"
        subprocess.run(
            [
                "ffmpeg",
                "-v",
                "error",
                "-f",
                "lavfi",
                "-i",
                "color=blue:s=96x64:r=10",
                "-f",
                "lavfi",
                "-i",
                "anullsrc=r=44100:cl=mono",
                "-t",
                "0.7",
                "-c:v",
                "libx264",
                "-c:a",
                "aac",
                str(cls.clip),
            ],
            check=True,
        )
        shutil.copyfile(cls.clip, cls.web / "second.mp4")
        server = http.server.ThreadingHTTPServer(
            ("127.0.0.1", 0), functools.partial(QuietHandler, directory=str(cls.web))
        )
        cls.addClassCleanup(server.server_close)
        cls.addClassCleanup(server.shutdown)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        cls.base = f"http://127.0.0.1:{server.server_port}/"

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.home = Path(tmp.name)
        self.dest = self.home / "测试 videos"
        cfg = self.home / ".config/video-downloader"
        cfg.mkdir(parents=True)
        self.config = cfg / "launcher.json"
        self.config.write_text(
            json.dumps(
                dict(
                    DownloadDir=str(self.dest),
                    AutoUpdate=False,
                    UseAria2=False,
                    LauncherLastCheck="2099-01-01",
                    Aria2LastCheck="2099-01-01",
                    DenoLastCheck="2099-01-01",
                )
            )
        )
        tools = self.home / ".local/share/video-downloader/bin"
        tools.mkdir(parents=True)
        (tools / "yt-dlp").symlink_to(shutil.which("yt-dlp"))
        self.env = dict(
            HOME=str(self.home),
            TMPDIR=str(self.home),
            PATH=os.environ["PATH"],
            LANG="C.UTF-8",
            NO_PROXY="*",
            LD_LIBRARY_PATH=os.getenv("LD_LIBRARY_PATH", ""),
        )
        self.url = self.base + "clip.mp4"

    def cli(self, *args, stdin="", status=0):
        r = subprocess.run(
            [sys.executable, str(LINUX / "video_downloader.py"), *args],
            env=self.env,
            input=stdin,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            cwd=self.home,
            timeout=35,
        )
        self.assertEqual(r.returncode, status, r.stdout)
        self.assertNotIn("Traceback", r.stdout)
        return r.stdout

    def streams(self, path):
        return subprocess.check_output(
            ["ffprobe", "-v", "error", "-show_entries", "stream=codec_type", "-of", "csv=p=0", str(path)],
            text=True,
        ).splitlines()

    def test_diagnostics_menu_and_registration(self):
        self.assertIn(app.APP_VERSION, self.cli("--version"))
        self.assertIn("ffmpeg", self.cli("--check").lower())
        text = self.cli(stdin="b\n1\n\n0\nq\n")
        files = list(self.home.rglob("com.steamwood.videodownloader.json"))
        self.assertEqual(len(files), 5, text)
        for f in files:
            self.assertTrue(os.access(json.loads(f.read_text())["path"], os.X_OK))
        self.assertIn(str(ROOT / "chrome-extension"), text)

    def test_short_video_only(self):
        text = self.cli(self.url, stdin="6\n")
        (media,) = self.dest.rglob("*.mp4")
        self.assertEqual(self.streams(media), ["video"], text)
        self.assertIn(self.url, media.with_suffix(".desktop").read_text())

    def test_batch_and_duplicate(self):
        text = self.cli(self.url, self.url, self.base + "second.mp4", stdin="1\n")
        self.assertIn("成功 2/2", text)
        self.assertIn("去重 1", text)
        files = list(self.dest.rglob("*.mp4"))
        self.assertEqual(len(files), 2)
        for file in files:
            self.assertEqual(self.streams(file), ["video", "audio"])

    def test_mp3(self):
        self.cli(self.url, stdin="4\n")
        (media,) = self.dest.rglob("*.mp3")
        self.assertEqual(self.streams(media), ["audio"])

    def test_invalid_and_failed(self):
        self.cli("invalid", status=2)
        self.cli(self.url, stdin="bad\n", status=2)
        self.cli(self.url, stdin="0\n")
        self.cli(self.base + "missing.mp4", stdin="1\n", status=1)
        self.cli(self.url, self.base + "missing.mp4", stdin="1\n", status=1)

    def test_subtitles(self):
        p, s = self.home / "primary.srt", self.home / "secondary.srt"
        p.write_text("1\n00:00:00,000 --> 00:00:00,500\nFirst\n")
        s.write_text("1\n00:00:00,200 --> 00:00:00,600\nSecond\n")
        for hard in (False, True):
            media = self.home / "sample.mp4"
            shutil.copyfile(self.clip, media)
            self.assertTrue(
                app.burn_subtitles_on_video(
                    str(media),
                    str(p),
                    str(s),
                    hard,
                    dict(id="libx264", label="CPU", short="CPU"),
                    0,
                    1.0,
                    False,
                    True,
                    self.url,
                    {},
                    self.home,
                )
            )
            self.assertTrue(media.exists())
            out = self.home / ("sample [双语字幕]" + (".mp4" if hard else ".mkv"))
            self.assertEqual(self.streams(out), ["video", "audio"] + ([] if hard else ["subtitle"]))
            events = [
                line.split(",")
                for line in (self.home / "merged.ass").read_text().splitlines()
                if line.startswith("Dialogue")
            ]
            self.assertEqual(len(events), 3)
            self.assertTrue(all(a[2] <= b[1] for a, b in zip(events, events[1:])))

    @unittest.skipUnless(os.environ.get("VD_TEST_DISPLAY"), "requires isolated X server")
    def test_native_to_tk(self):
        self.env["DISPLAY"] = os.environ["VD_TEST_DISPLAY"]
        job = json.dumps(
            dict(
                action="download",
                url=self.url,
                mode="video_only",
                site="Other",
                hasLoginCookie=True,
                cookiesNetscape="# Netscape HTTP Cookie File\n127.0.0.1\tFALSE\t/\tFALSE\t0\tfixture\tfake\n",
            )
        ).encode()
        r = subprocess.check_output(
            [sys.executable, str(LINUX / "native_host.py")],
            input=struct.pack("<I", len(job)) + job,
            env=self.env,
            timeout=8,
        )
        self.assertTrue(json.loads(r[4:])["ok"], r)
        import time

        for _ in range(300):
            if list(self.dest.rglob("*.desktop")) and not list(self.home.rglob("vd_cookie*")):
                break
            time.sleep(0.1)
        self.assertFalse(list(self.home.rglob("vd_cookie*")))
        (media,) = self.dest.rglob("*.mp4")
        self.assertEqual(self.streams(media), ["video"])
        self.assertTrue(media.with_suffix(".desktop").exists())

    def test_studio_headless(self):
        text = self.cli(self.url, stdin="2\n1\n0\n")
        self.assertIn("交互式画质", text)
        self.assertIn("[完成]", text)
        (media,) = self.dest.rglob("*.mp4")
        self.assertEqual(self.streams(media), ["video"])

    @unittest.skipUnless(shutil.which("aria2c"), "requires aria2")
    def test_aria2(self):
        config = json.loads(self.config.read_text())
        config["UseAria2"] = True
        self.config.write_text(json.dumps(config))
        text = self.cli(self.url, stdin="5\n")
        self.assertIn("aria2c 多线程", text)
        (media,) = self.dest.rglob("*.mp4")
        self.assertEqual(self.streams(media), ["video", "audio"])

    def test_cancel_and_retry(self):
        import signal
        import time

        # Use a controlled slow process in place of the network downloader.
        script = self.home / "slow"
        script.write_text("#!" + sys.executable + "\nimport time\nopen('started','w').close()\ntime.sleep(30)\n")
        script.chmod(0o700)
        code = """import video_downloader as vd
vd.find_ytdlp=lambda: './slow'
assert vd.run_ytdlp_with_progress([]) == -99
vd.find_ytdlp=lambda: '/bin/true'
assert vd.run_ytdlp_with_progress([]) == 0
"""
        with subprocess.Popen(
            [sys.executable, "-c", code],
            cwd=self.home,
            env=dict(self.env, PYTHONPATH=str(LINUX)),
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            start_new_session=True,
        ) as proc:
            try:
                for _ in range(80):
                    if (self.home / "started").exists():
                        break
                    time.sleep(0.05)
                self.assertTrue((self.home / "started").exists())
                proc.send_signal(signal.SIGINT)
                text, _ = proc.communicate(timeout=5)
                self.assertEqual(proc.returncode, 0, text)
                self.assertIn("已急停", text.decode())
            finally:
                if proc.poll() is None:
                    proc.kill()

    def test_video_only_keeps_previous_download(self):
        # Keep the no-audio stream larger than the old 4096-byte threshold.
        subprocess.run(
            [
                "ffmpeg",
                "-v",
                "error",
                "-f",
                "lavfi",
                "-i",
                "testsrc2=s=192x128:r=10",
                "-f",
                "lavfi",
                "-i",
                "anullsrc=r=44100:cl=mono",
                "-t",
                "1.5",
                "-c:v",
                "libx264",
                "-c:a",
                "aac",
                str(self.web / "motion.mp4"),
            ],
            check=True,
        )
        self.url = self.base + "motion.mp4"
        self.cli(self.url, stdin="1\n")
        (original,) = self.dest.rglob("*.mp4")
        self.assertEqual(self.streams(original), ["video", "audio"])
        before = original.read_bytes()
        self.cli(self.url, stdin="6\n")
        self.assertEqual(self.streams(original), ["video", "audio"])
        self.assertTrue(original.read_bytes() == before)
        (silent,) = [other for other in self.dest.rglob("*.mp4") if other != original]
        self.assertEqual(self.streams(silent), ["video"])
