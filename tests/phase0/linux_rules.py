"""Run as a separate process. No Linux OS emulation or installed user state."""
import json
import os
import sys
import tempfile
import types
import unittest
from pathlib import Path
from unittest.mock import patch

HERE = Path(__file__).resolve().parent
ROOT = Path(os.environ.get("VD_SOURCE", HERE.parents[1])).resolve()
CASES = json.loads((HERE / "cases.json").read_text(encoding="utf8"))


class Rules(unittest.TestCase):
    def test_config(self):
        state = app.load_state()
        for k, v in CASES["defaults"].items():
            self.assertEqual(state[k], v, k)
        self.assertTrue(state["AutoUpdate"])
        self.assertEqual(Path(state["DownloadDir"]), home / "Videos" / "VideoDownloader")
        custom = home / "中文 空格"
        app.STATE_FILE.write_text(json.dumps(dict(CASES["legacy"], DownloadDir=str(custom))), encoding="utf8")
        self.addCleanup(app.STATE_FILE.unlink)
        result = app.load_state()
        self.assertEqual(result["CookieMode"], "file")
        for k, v in CASES["legacy"].items():
            if k != "CookieMode":
                self.assertEqual(result[k], v, k)
        self.assertEqual(result["DownloadDir"], str(custom))

    def test_routes_and_download_policy(self):
        state = dict(app.default_state(), DownloadDir=str(home / "out"))
        with patch.object(app, "find_tool", return_value="fixture"), patch.object(app, "get_system_proxy", return_value=""):
            for r in CASES["routes"]:
                url = r["url"]
                with self.subTest(url=url):
                    site = app.detect_site(url)
                    self.assertEqual(site, r["site"])
                    self.assertEqual(app.is_youtube_radio_mix_url(url), r.get("radio", False))
                    if "key" in r:
                        self.assertEqual(host.canonical_video_key(url), r["key"])
                    ctx = app.build_ytdlp_context(site, state, url)
                    self.assertEqual(ctx["out_dir"], home / "out" / r.get("folder", site))
                    args = ctx["args"]
                    self.assertNotIn("--cookies", args)
                    self.assertNotIn("--cookies-from-browser", args)
                    for key, value in {**CASES["options"], "-P": str(ctx["out_dir"])}.items():
                        self.assertEqual(args.count(key), 1)
                        self.assertEqual(args[args.index(key) + 1], value)
                    n = r["connections"]
                    self.assertEqual(ctx["aria2_active"], bool(n))
                    self.assertEqual(args.count("--downloader"), 2 if n else 0)
                    if n:
                        opts = args[args.index("--downloader-args") + 1]
                        self.assertIn(f"-x {n} -s {n} ", opts)
                        self.assertIn("--check-certificate=true", opts)
            for extra in ({"Proxy": "socks5://127.0.0.1:9"}, {"UseAria2": False}):
                ctx = app.build_ytdlp_context("Bilibili", dict(state, **extra))
                self.assertNotIn("--downloader", ctx["args"])
        for url in CASES["invalid"]:
            self.assertFalse(app.web_host(url))

    def test_quick_dispatch(self):
        state = dict(app.default_state(), DownloadDir=str(home / "out"))
        with patch.object(app, "cprint"), patch.object(app, "sync_background_maintenance"), \
                patch.object(app, "get_system_proxy", return_value=""), \
                patch.object(app, "find_tool", return_value=None), \
                patch.object(app, "run_ytdlp_with_progress", return_value=1) as download:
            for r in CASES["routes"]:
                if "watch?" not in r["url"]:
                    continue
                url = r["url"]
                prefix = app.build_ytdlp_context("YouTube", state, url)["args"]
                for mode, options in CASES["quick"].items():
                    download.reset_mock()
                    with patch("builtins.input", return_value=mode):
                        self.assertEqual(app.invoke_download(url, state), 1)
                    download.assert_called_once()
                    args = download.call_args[0][0]
                    radio = ["--no-playlist"] if r.get("radio") and mode != "5" else []
                    self.assertEqual(args[:-2], prefix + radio + options +
                                     ["--print-to-file", "after_move:[%(filepath|null)j,%(webpage_url|null)j]"])
                    self.assertEqual(args[-1], url)

    def test_ranges_and_tracks(self):
        for case in CASES["ranges"]:
            self.assertEqual(app.parse_range_expression(case["text"], case["max"]), case["out"])
        videos, audios = app.parse_media_formats({"formats": CASES["formats"]})
        self.assertEqual([(v["id"], v["has_audio"]) for v in videos], [("v", False), ("mux", True)])
        self.assertEqual([a["id"] for a in audios], ["a"])

    def test_records_and_shortcut(self):
        clip = home / "中文 [1]@@URL@@.mp4"
        clip.write_bytes(b"synthetic")
        url = CASES["routes"][0]["url"]
        rec = home / "out.jsonl"
        rec.write_text(json.dumps([str(clip), url]) + "\n", encoding="utf8")
        self.assertEqual(app.read_downloaded_entries(rec), [(str(clip), url)])
        app.write_url_shortcut_for_media(str(clip), url, {"SaveUrlShortcut": False})
        link = clip.with_suffix(".desktop")
        self.assertFalse(link.exists())
        app.write_url_shortcut_for_media(str(clip), url, {})
        self.assertIn("URL=" + url, link.read_text(encoding="utf8").splitlines())
        if sys.platform == "linux":
            self.assertEqual(link.stat().st_mode & 0o777, 0o600)

    def test_tui_choices(self):
        videos, audios = app.parse_media_formats({"formats": CASES["formats"]})
        with patch.dict(os.environ, DISPLAY="", WAYLAND_DISPLAY=""), patch.object(app, "cprint"), \
                patch.object(app, "get_available_encoders", return_value=["fixture"]), \
                patch("builtins.input", side_effect=["1", "0", "3-1,5", "0", "1", "0", "0"]):
            video = app.studio_gui_or_tui("fixture", videos, audios, [], 6)
            self.assertEqual(video["eps"], [1, 2, 3, 5])
            self.assertEqual(video["video"]["id"], "v")
            self.assertIsNone(video["audio"])
            audio = app.studio_gui_or_tui("fixture", videos, audios, [], 1)
            self.assertTrue(audio["audio_mp3"])
            self.assertEqual(audio["audio"]["id"], "a")
            self.assertIsNone(app.studio_gui_or_tui("fixture", videos, audios, [], 1))


def isolate(folder):
    global app, host, home
    home = Path(folder).resolve()
    for key in ("HOME", "USERPROFILE", "XDG_CONFIG_HOME", "XDG_DATA_HOME", "XDG_RUNTIME_DIR",
                "TMP", "TEMP", "TMPDIR"):
        path = home if key in ("HOME", "USERPROFILE") else home / key
        path.mkdir(exist_ok=True)
        os.environ[key] = str(path)
    tempfile.tempdir = os.environ["TMPDIR"]
    sys.path.insert(0, str(ROOT / "linux"))
    if os.name == "nt":
        # Empty on purpose. Any attempted flock must fail instead of silently passing.
        sys.modules["fcntl"] = types.ModuleType("fcntl")
        print("Windows adapter: Linux Python rules only, no POSIX/locking coverage", flush=True)
    import video_downloader as app
    import native_host as host
    for mod in (app, host):
        if Path(mod.__file__).resolve().parent != ROOT / "linux":
            raise RuntimeError("unexpected source")
    for path in (app.CONFIG_DIR, app.DATA_DIR, app.BIN_DIR, app.RUNTIME_DIR, app.STATE_FILE, app.LOCAL_CONF):
        path.resolve().relative_to(home)
    app.SYSTEM_CONF = ROOT / "linux" / "yt-dlp.conf"


def load_tests(loader, tests, pattern):
    if os.name != "nt":
        return tests  # Native Linux replay runs the entire existing suite separately.
    sys.path.insert(0, str(ROOT / "tests"))
    names = ["test_boundaries.Boundaries.test_" + case for case in (
        "sites", "folder", "external_file_survives", "noninteractive_cleanup", "guest_preserves_login",
        "stale_subtitle", "ranges", "configuration", "record_with_separator", "disabled_updates",
        "native_headless", "single_probe")]
    names.extend(["test_linux_ytdlp.LinuxYtdlpCoreTests.test_parse_apt_simulate_remove_single_and_reverse_deps",
                  "test_linux_ytdlp.LinuxYtdlpCoreTests.test_inspect_apt_removal_blocks_reverse_deps_and_never_uses_autoremove",
                  "test_linux_titles_proxy_migrate"])
    tests.addTests(loader.loadTestsFromNames(names))
    return tests


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="vd-rules-") as folder:
        isolate(folder)
        unittest.main(verbosity=2)
