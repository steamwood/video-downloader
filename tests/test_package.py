import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from test_boundaries import ROOT, frame
import build_deb


@unittest.skipUnless(shutil.which("dpkg-deb"), "requires dpkg-deb")
class Package(unittest.TestCase):
    def test_build_and_extract(self):
        with tempfile.TemporaryDirectory() as d, patch.dict(os.environ, SOURCE_DATE_EPOCH="1700000000", HOME=d):
            tmp = Path(d)
            source = tmp / "source"
            for name in ["chrome-extension", "firefox-extension", "linux"]:
                shutil.copytree(ROOT / name, source / name)
            for name in ["app.ico", "LICENSE"]:
                shutil.copy(ROOT / name, source)
            (source / "chrome-extension" / "local.json").write_text("{}")
            first = build_deb.build_deb(source, tmp / "a.deb")
            second = build_deb.build_deb(source, tmp / "b.deb")
            self.assertEqual(first.read_bytes(), second.read_bytes())
            build_deb.verify_deb(first)
            dest = tmp / "pkg"
            subprocess.run(["dpkg-deb", "-R", str(first), str(dest)], check=True)
            self.assertFalse(list(dest.rglob("local.json")))
            for script in ["postinst", "prerm", "postrm"]:
                subprocess.run(["sh", "-n", str(dest / "DEBIAN" / script)], check=True)
            app = dest / "usr/share/video-downloader"
            subprocess.run(["sh", "-n", str(dest / "usr/bin/video-downloader")], check=True)
            out = subprocess.check_output(
                [sys.executable, str(app / "video_downloader.py"), "--version"], timeout=15
            )
            self.assertIn(build_deb.PKG_VERSION.encode(), out)
            configs = list(dest.rglob(build_deb.NATIVE_HOST_NAME + ".json"))
            self.assertEqual(len(configs), 5)
            for path in configs:
                self.assertEqual(dest / json.loads(path.read_text())["path"].lstrip("/"), app / "native_host.py")
            raw = subprocess.check_output(
                [str(app / "native_host.py")], input=frame({"action": "ping"}), timeout=5
            )
            self.assertTrue(json.loads(raw[4:])["ok"])
