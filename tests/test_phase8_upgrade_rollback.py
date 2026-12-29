#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
Isolated old public v1.6.3 (659632c) U->6 single-file upgrade, real BAT restart in mixed directory,
real loopback download, and U->7 rollback + real BAT restart verification.

Strictly disposable: uses isolated TEMP/HOME/AppDir, never touches local user install dir or real user files.
"""

import functools
import hashlib
import http.server
import io
import json
import os
import shutil
import subprocess
import sys
import tempfile
import threading
import unittest
import zipfile
from pathlib import Path

ROOT = Path(os.environ.get("VD_SOURCE", Path(__file__).resolve().parents[1])).resolve()
OLD_PUBLIC_V163 = "659632c662b1c655d5edcd9c64b6a10fcfd68a40"
WIN_FILES = (
    "启动下载器.bat",
    "downloader.ps1",
    "gui_downloader.ps1",
    "native_host.cs",
    "native_host.cmd",
    "native_host.ps1",
    "yt-dlp.conf",
    "app.ico",
)


def _git(*args: str) -> bytes:
    return subprocess.check_output(["git", "-c", "core.autocrlf=false", *args], cwd=ROOT)


def _extract_commit_files(ref: str, names: tuple[str, ...], dest: Path) -> None:
    raw = _git("archive", "--format=zip", ref, "--", *names)
    with zipfile.ZipFile(io.BytesIO(raw)) as z:
        for name in names:
            out = dest / name
            out.parent.mkdir(parents=True, exist_ok=True)
            data = z.read(name)
            if name.endswith((".ps1", ".bat", ".cmd")):
                txt = data.decode("utf-8-sig").replace("\r\n", "\n").replace("\n", "\r\n")
                data = txt.encode("utf-8-sig" if name.endswith(".ps1") else "utf-8")
            out.write_bytes(data)


def _sha256(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


class _QuietHandler(http.server.SimpleHTTPRequestHandler):
    def log_message(self, *args):
        pass


@unittest.skipUnless(os.name == "nt", "Windows BAT/PowerShell 5.1 only")
class OldV163UpgradeRollbackTests(unittest.TestCase):
    def test_old_v163_u6_updates_only_downloader_restarts_and_u7_rolls_back(self):
        tools_env = os.environ.get("VD_TEST_TOOLS", "").strip()
        if not tools_env or not Path(tools_env).is_dir():
            self.skipTest("VD_TEST_TOOLS not set")
        tools = Path(tools_env).resolve()

        with tempfile.TemporaryDirectory(prefix="vd-u67-") as td:
            work = Path(td).resolve()
            app_dir = work / "old_v163"
            cand_dir = work / "candidate"
            web_dir = work / "web"
            iso_tmp = work / "tmp"
            for d in (app_dir, cand_dir, web_dir, iso_tmp):
                d.mkdir(parents=True)

            # 1. Stage old public v1.6.3 (659632c) + approved tools
            _extract_commit_files(OLD_PUBLIC_V163, WIN_FILES, app_dir)
            _extract_commit_files("HEAD", ("downloader.ps1",), cand_dir)
            for exe in ("yt-dlp.exe", "ffmpeg.exe", "ffprobe.exe", "aria2c.exe", "deno.exe"):
                shutil.copy2(tools / exe, app_dir / exe)
            (app_dir / "yt-dlp.conf").write_text(
                "--ignore-config\n--no-cache-dir\n" + (app_dir / "yt-dlp.conf").read_text(encoding="utf-8"),
                encoding="utf-8",
            )
            cfg = {
                "DownloadDir": str(app_dir / "Downloads"),
                "AutoUpdate": False,
                "UseAria2": False,
                "GuideShown": True,
                "CookieMode": "file",
                "PreferredEncoder": "libx264",
                "DenoLastCheck": "2099-01-01",
                "FfmpegLastCheck": "2099-01-01",
                "Aria2LastCheck": "2099-01-01",
                "LauncherLastCheck": "2099-01-01",
            }
            (app_dir / "launcher.json").write_text(json.dumps(cfg), encoding="utf-8")

            old_hashes = {name: _sha256(app_dir / name) for name in WIN_FILES}
            cand_dl_hash = _sha256(cand_dir / "downloader.ps1")
            self.assertNotEqual(old_hashes["downloader.ps1"], cand_dl_hash)

            # 2. Run REAL old 659632c U->6 updater code in app_dir with simulated local transport
            ps_u6 = r"""
$ErrorActionPreference = 'Stop'
$BaseDir = $env:VD_U_APPDIR
$current = Join-Path $BaseDir 'downloader.ps1'
$payload = $env:VD_U_PAYLOAD
$StateFile = Join-Path $BaseDir 'launcher.json'
$DefaultDownloadDir = Join-Path $BaseDir 'Downloads'
$AppVersion = 'v1.6.3'
$AppRepo = 'steamwood/video-downloader'
$ast = [Management.Automation.Language.Parser]::ParseFile($current, [ref]$null, [ref]$null)
$allowed = 'Show-UpdateManager','Invoke-LauncherSelfUpdate','Load-LauncherState',
    'Save-LauncherState','New-CurlArgs','Test-RemoteVersionNewer','Read-YesNoPrompt','Format-CompactDate'
foreach ($fn in $ast.EndBlock.Statements) {
    if ($fn -is [Management.Automation.Language.FunctionDefinitionAst] -and $fn.Name -in $allowed) {
        . ([scriptblock]::Create($fn.Extent.Text))
    }
}
function Sync-BackgroundMaintenance($state,$WaitMs) {}
function Get-SystemProxyAddress { return '' }
function curl.exe { return 'https://example.invalid/releases/tag/v99.0.0' }
function Read-Host { return $answers.Dequeue() }
function Invoke-GitHubDownload($state, $url, $dest, $timeout) {
    if ($dest -ne "$current.new") { throw "unexpected dest $dest" }
    Copy-Item -LiteralPath $payload -Destination $dest -Force
    return $true
}
$state = Load-LauncherState
$answers = [Collections.Generic.Queue[string]]::new()
foreach ($v in $env:VD_U_CHOICE,'y','0') { $answers.Enqueue($v) }
Show-UpdateManager $state 6>$null
if ($answers.Count -ne 0) { throw 'unconsumed answers' }
"""
            env = {k: os.environ[k] for k in ("SystemRoot", "WINDIR", "COMSPEC", "PATHEXT", "PATH", "ProgramFiles", "ProgramFiles(x86)", "SystemDrive") if k in os.environ}
            env.update(
                TEMP=str(iso_tmp),
                TMP=str(iso_tmp),
                USERPROFILE=str(work),
                NO_PROXY="127.0.0.1,localhost",
                POWERSHELL_TELEMETRY_OPTOUT="1",
                DENO_NO_UPDATE_CHECK="1",
                VD_U_APPDIR=str(app_dir),
                VD_U_PAYLOAD=str(cand_dir / "downloader.ps1"),
                VD_U_CHOICE="6",
            )
            ps = str(Path(env["SystemRoot"]) / "System32/WindowsPowerShell/v1.0/powershell.exe")
            subprocess.run([ps, "-NoProfile", "-ExecutionPolicy", "Bypass", "-Command", ps_u6], env=env, check=True, timeout=30)

            # Verify ONLY downloader.ps1 updated; gui_downloader.ps1 & native_host.* untouched!
            self.assertEqual(_sha256(app_dir / "downloader.ps1"), cand_dl_hash)
            self.assertEqual(_sha256(app_dir / "downloader.ps1.bak"), old_hashes["downloader.ps1"])
            for untouched in ("gui_downloader.ps1", "native_host.cs", "native_host.cmd", "native_host.ps1", "启动下载器.bat"):
                self.assertEqual(_sha256(app_dir / untouched), old_hashes[untouched], f"{untouched} unexpectedly modified")

            # 3. Real BAT restart & loopback download inside upgraded mixed old-v1.6.3 directory!
            clip = web_dir / "sample.mp4"
            subprocess.run(
                [str(app_dir / "ffmpeg.exe"), "-v", "error", "-y",
                 "-f", "lavfi", "-i", "testsrc2=size=160x90:rate=10",
                 "-f", "lavfi", "-i", "anullsrc=r=44100:cl=mono",
                 "-t", "0.8", "-c:v", "libx264", "-threads", "1", "-c:a", "aac", str(clip)],
                check=True,
            )
            server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), functools.partial(_QuietHandler, directory=str(web_dir)))
            threading.Thread(target=server.serve_forever, daemon=True).start()
            self.addCleanup(server.shutdown)
            self.addCleanup(server.server_close)
            url = f"http://127.0.0.1:{server.server_port}/sample.mp4"

            bat = [str(Path(env["SystemRoot"]) / "System32/cmd.exe"), "/d", "/c", "启动下载器.bat"]
            run_up = subprocess.run(
                bat,
                cwd=str(app_dir),
                env=env,
                input=(f"{url}\r\n1\r\n\r\nq\r\n").encode("utf-8"),
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                timeout=60,
                creationflags=subprocess.CREATE_NO_WINDOW,
            )
            out_up = run_up.stdout.decode("utf-8", "replace")
            self.assertEqual(run_up.returncode, 0, out_up + run_up.stderr.decode("utf-8", "replace"))
            self.assertIn("[完成] 已保存到:", out_up)
            self.assertNotIn("[失败]", out_up)
            dl_mp4s = list((app_dir / "Downloads/127.0.0.1").glob("*.mp4"))
            self.assertEqual(len(dl_mp4s), 1)
            self.assertEqual(dl_mp4s[0].with_suffix(".url").read_bytes(), f"[InternetShortcut]\r\nURL={url}\r\n".encode())

            # 4. Run REAL U->7 rollback -> verify ONLY downloader.ps1 restored to old 659632c
            env["VD_U_CHOICE"] = "7"
            subprocess.run([ps, "-NoProfile", "-ExecutionPolicy", "Bypass", "-Command", ps_u6], env=env, check=True, timeout=30)
            self.assertEqual(_sha256(app_dir / "downloader.ps1"), old_hashes["downloader.ps1"])
            for untouched in ("gui_downloader.ps1", "native_host.cs", "native_host.cmd", "native_host.ps1", "启动下载器.bat"):
                self.assertEqual(_sha256(app_dir / untouched), old_hashes[untouched])

            # 5. Real BAT restart after rollback -> verify old 659632c boots cleanly to menu [Q]!
            run_rb = subprocess.run(
                bat,
                cwd=str(app_dir),
                env=env,
                input=b"q\r\n",
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                timeout=30,
                creationflags=subprocess.CREATE_NO_WINDOW,
            )
            out_rb = run_rb.stdout.decode("utf-8", "replace")
            self.assertEqual(run_rb.returncode, 0, out_rb + run_rb.stderr.decode("utf-8", "replace"))
            for key in "HBKSODLPUACQ":
                self.assertIn(f"[{key}]", out_rb)


if __name__ == "__main__":
    unittest.main(verbosity=2)
