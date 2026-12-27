"""Exercise actual Windows host framing, without launching WPF or reading browser data."""
import os
import shutil
import subprocess
import tempfile
import unittest
import json
import struct
from pathlib import Path

from test_boundaries import ROOT, frame


class WindowsHosts(unittest.TestCase):
    def exercise(self, command):
        with tempfile.TemporaryDirectory() as d:
            env = dict(os.environ, TEMP=d, TMPDIR=d, HOME=d, POWERSHELL_TELEMETRY_OPTOUT="1")
            data = (frame(dict(action="ping")) + frame(dict(action="download", url="https://example.org/x\ny"))
                    + frame(dict(action="download", url="file:///test")) + frame(dict(action="ping")))
            raw = subprocess.check_output(command, input=data, env=env, timeout=15)
            for ok in [True, False, False, True]:
                n, = struct.unpack("<I", raw[:4])
                obj = json.loads(raw[4:4+n])
                self.assertEqual(obj["ok"], ok, obj)
                if not ok:
                    self.assertIn("无效", obj["error"])
                raw = raw[4+n:]
            self.assertFalse(raw)

    @unittest.skipUnless(shutil.which("pwsh"), "requires PowerShell")
    def test_powershell(self):
        self.exercise(["pwsh", "-NoProfile", "-File", str(ROOT / "native_host.ps1")])

    @unittest.skipUnless(shutil.which("mono") and shutil.which("mcs"), "requires Mono")
    def test_csharp(self):
        with tempfile.TemporaryDirectory() as d:
            exe = Path(d) / "native_host.exe"
            subprocess.run(["mcs", "-r:System.Web.Extensions.dll", "-out:" + str(exe), str(ROOT / "native_host.cs")], check=True)
            self.exercise(["mono", str(exe)])
