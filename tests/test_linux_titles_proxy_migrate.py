"""Regression tests for Linux CJK filename config, desktop proxy detection, YouTube RD mix, and download dir migration."""

import os
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

ROOT = Path(os.environ.get("VD_SOURCE", Path(__file__).resolve().parents[1]))
LINUX = ROOT / "linux"
sys.path.insert(0, str(LINUX))
import video_downloader as app  # noqa: E402


class LinuxTitleProxyMigrateTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.cfg_dir = self.root / "config"
        self.bin_dir = self.root / "data" / "bin"
        self.dl_old = self.root / "downloads_old"
        self.dl_new = self.root / "downloads_new"
        for d in (self.cfg_dir, self.bin_dir, self.dl_old):
            d.mkdir(parents=True, exist_ok=True)
        self.state = dict(app.default_state(), DownloadDir=str(self.dl_old))
        for p in (
            patch.object(app, "CONFIG_DIR", self.cfg_dir),
            patch.object(app, "DATA_DIR", self.root / "data"),
            patch.object(app, "BIN_DIR", self.bin_dir),
            patch.object(app, "STATE_FILE", self.cfg_dir / "launcher.json"),
            patch.object(app, "LOCAL_CONF", self.cfg_dir / "yt-dlp.conf"),
        ):
            p.start()
            self.addCleanup(p.stop)

    def test_shipped_linux_conf_preserves_cjk_titles(self):
        conf_text = (LINUX / "yt-dlp.conf").read_text(encoding="utf-8")
        self.assertNotIn("--restrict-filenames", conf_text)
        self.assertIn("--windows-filenames", conf_text)
        self.assertIn("--trim-filenames", conf_text)

    def test_migrate_legacy_local_conf_removes_restrict_filenames_keeps_custom(self):
        conf = self.cfg_dir / "yt-dlp.conf"
        conf.write_text(
            '-o "%(title)s [%(id)s].%(ext)s"\n'
            "--restrict-filenames\n"
            "--write-subs\n",
            encoding="utf-8",
        )
        self.assertTrue(app.migrate_legacy_local_conf(conf))
        migrated = conf.read_text(encoding="utf-8")
        self.assertNotIn("--restrict-filenames", migrated)
        self.assertIn("--windows-filenames", migrated)
        self.assertIn("--trim-filenames 200", migrated)
        self.assertIn("--write-subs", migrated)
        # Idempotent on second call
        self.assertFalse(app.migrate_legacy_local_conf(conf))

    def test_gnome_desktop_proxy_auto_detected_and_passed_to_ytdlp(self):
        def fake_run_capture(cmd, timeout=8):
            key = " ".join(cmd[-2:])
            mapping = {
                "org.gnome.system.proxy mode": (0, "'manual'"),
                "org.gnome.system.proxy.https host": (0, "'127.0.0.1'"),
                "org.gnome.system.proxy.https port": (0, "7890"),
            }
            return mapping.get(key, (1, ""))

        clean_env = {k: v for k, v in os.environ.items() if k.lower() not in ("http_proxy", "https_proxy", "all_proxy")}
        with (
            patch.dict(os.environ, clean_env, clear=True),
            patch("shutil.which", side_effect=lambda name: "/usr/bin/gsettings" if name == "gsettings" else None),
            patch.object(app, "run_capture", side_effect=fake_run_capture),
        ):
            self.assertEqual(app.get_system_proxy(), "http://127.0.0.1:7890")
            ctx = app.build_ytdlp_context("YouTube", self.state, "https://www.youtube.com/watch?v=-zHVW7Zy_vg")
            try:
                idx = ctx["args"].index("--proxy")
                self.assertEqual(ctx["args"][idx + 1], "http://127.0.0.1:7890")
            finally:
                app.dispose_context(ctx)

    def test_youtube_radio_mix_detection(self):
        self.assertTrue(app.is_youtube_radio_mix_url("https://www.youtube.com/watch?v=-zHVW7Zy_vg&list=RD-zHVW7Zy_vg&start_radio=1"))
        self.assertFalse(app.is_youtube_radio_mix_url("https://www.youtube.com/watch?v=-zHVW7Zy_vg&list=PLabcdef12345"))
        self.assertFalse(app.is_youtube_radio_mix_url("https://www.bilibili.com/video/BV1khCRzQE3E/"))

    def test_change_download_dir_migrates_cjk_files_handles_conflict_and_nested_target(self):
        bili = self.dl_old / "Bilibili"
        bili.mkdir(parents=True)
        vid = bili / "挑战和夜师傅深情对视 [BV1khCRzQE3E].mp4"
        vid.write_bytes(b"video-data-1")
        lnk = bili / "挑战和夜师傅深情对视 [BV1khCRzQE3E].desktop"
        lnk.write_text("[Desktop Entry]\nURL=https://www.bilibili.com/video/BV1khCRzQE3E/\n", encoding="utf-8")

        # Pre-create a conflicting file in destination to verify zero-overwrite!
        dst_bili = self.dl_new / "Bilibili"
        dst_bili.mkdir(parents=True)
        existing = dst_bili / "挑战和夜师傅深情对视 [BV1khCRzQE3E].mp4"
        existing.write_bytes(b"existing-keep")

        ok = app.change_download_dir(self.state, str(self.dl_new), interactive=False)
        self.assertTrue(ok)
        self.assertEqual(Path(self.state["DownloadDir"]).resolve(), self.dl_new.resolve())
        self.assertEqual(existing.read_bytes(), b"existing-keep")
        migrated_renamed = dst_bili / "挑战和夜师傅深情对视 [BV1khCRzQE3E] (migrated_1).mp4"
        self.assertTrue(migrated_renamed.is_file())
        self.assertEqual(migrated_renamed.read_bytes(), b"video-data-1")
        self.assertTrue((dst_bili / "挑战和夜师傅深情对视 [BV1khCRzQE3E].desktop").is_file())
        self.assertFalse(bili.exists())

        # Nested move: move dl_new -> dl_new/sub without recursion or data loss!
        nested = self.dl_new / "nested_sub"
        ok2 = app.change_download_dir(self.state, str(nested), interactive=False)
        self.assertTrue(ok2)
        self.assertTrue((nested / "Bilibili" / "挑战和夜师傅深情对视 [BV1khCRzQE3E].mp4").is_file())
        self.assertTrue((nested / "Bilibili" / "挑战和夜师傅深情对视 [BV1khCRzQE3E] (migrated_1).mp4").is_file())

    def test_protected_dir_does_not_bulk_move(self):
        self.state["DownloadDir"] = str(self.cfg_dir)
        marker = self.cfg_dir / "keep_me.txt"
        marker.write_text("do-not-move", encoding="utf-8")
        ok = app.change_download_dir(self.state, str(self.dl_new), interactive=False)
        self.assertTrue(ok)
        self.assertTrue(marker.exists())
        self.assertFalse((self.dl_new / "keep_me.txt").exists())


if __name__ == "__main__":
    unittest.main()
