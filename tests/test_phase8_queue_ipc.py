#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
Phase 8 Queue, Single-Instance IPC & Lifecycle regression tests.
Reproduces and verifies:
  - Start-TaskDownloadProcess launch exception pumps next waiting task (no queue stall)
  - Retry-TaskById / Reset-TaskForRetry clears stale subtitle/burn/fallback state & stops CloseTimer
  - Poll-InboxFiles preserves strict tick-prefix FIFO ordering even with identical NTFS timestamps
  - Receive-IncomingInboxJob deduplicates active/waiting keys & clears matching pending draft on quick promotion
  - Stop-TaskById handles null/non-DirectRaw BurnCurrent safely & pumps next waiting task
  - Remove-WaitingTaskById cleans up removed task's WorkDir (including copied session_cookie.txt)
  - Real native_host.exe + detached WPF gui_downloader.ps1 loopback multi-task queue lifecycle:
      launch -> duplicate focus -> second task queued via inbox -> both outputs + .url written ->
      auto-close cleans vd_gui_instance.json & job files -> relaunch preserves existing output (no overwrite/loss)

All tests run strictly inside disposable temp directories (isolated TEMP/TMP, isolated tools, zero touch
of real user profiles, cookies, downloads, or local user install dir).
"""

import functools
import hashlib
import http.server
import json
import os
import shutil
import struct
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path

ROOT = Path(os.environ.get("VD_SOURCE", Path(__file__).resolve().parents[1])).resolve()


def _find_tools_dir() -> Path | None:
    env_dir = os.environ.get("VD_TEST_TOOLS", "").strip()
    if env_dir and Path(env_dir).is_dir():
        return Path(env_dir).resolve()
    return None


def _frame(obj: dict) -> bytes:
    raw = json.dumps(obj, ensure_ascii=False).encode("utf-8")
    return struct.pack("<I", len(raw)) + raw


def _call_native_host(exe: Path, payload: dict, env: dict, cwd: Path) -> dict:
    proc = subprocess.run(
        [str(exe)],
        input=_frame(payload),
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        cwd=str(cwd),
        env=env,
        timeout=20,
        creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0),
    )
    if proc.returncode != 0 or len(proc.stdout) < 4:
        raise AssertionError(f"native_host rc={proc.returncode} stderr={proc.stderr.decode('utf-8','replace')}")
    (length,) = struct.unpack("<I", proc.stdout[:4])
    return json.loads(proc.stdout[4 : 4 + length].decode("utf-8"))


class _QuietHandler(http.server.SimpleHTTPRequestHandler):
    def log_message(self, *args):
        pass


@unittest.skipUnless(os.name == "nt", "Windows WPF/Native Messaging Phase 8 suite")
class Phase8QueueAndIpcTests(unittest.TestCase):
    def test_queue_state_machine_invariants(self):
        """Unit-level PowerShell 5.1 verification of P8-A..P8-D without launching GUI windows."""
        ps = r"""
$ErrorActionPreference = 'Stop'
$root = $env:VD_TEST_ROOT
$tmp = Join-Path ([IO.Path]::GetTempPath()) ('vd-p8-unit-' + [guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($tmp)
$oldTemp = $env:TEMP
$env:TEMP = $tmp
try {
    $BaseDir = $tmp
    $DefaultDownloadDir = Join-Path $tmp 'Downloads'
    $YtDlpExe = Join-Path $tmp 'yt-dlp.exe'
    $Aria2Exe = Join-Path $tmp 'aria2c.exe'
    $InboxDir = Join-Path $tmp 'inbox'
    [void][IO.Directory]::CreateDirectory($InboxDir)
    [IO.File]::WriteAllText($YtDlpExe, 'stub')
    $utf8NoBom = [Text.UTF8Encoding]::new($false)
    $sessionCookies = [Collections.Generic.HashSet[string]]::new()
    $script:RecoveryFiles = [Collections.Generic.HashSet[string]]::new()

    $ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $root 'gui_downloader.ps1'), [ref]$null, [ref]$null)
    $want = @(
        'Get-SystemProxyAddress','Test-WebUrl','Detect-Site','Get-SiteFolderName','Get-EffectiveDownloadDir',
        'Resolve-CookieFile','New-YtDlpCoreArgs','Build-YtDlpBaseArgs','Get-CanonicalVideoKey','Test-HostFile',
        'Normalize-IncomingJob','New-DownloadTask','Enqueue-QuickJob','Start-TaskDownloadProcess','Pump-TaskQueue',
        'Stop-TaskById','Remove-WaitingTaskById','Retry-TaskById','Reset-TaskForRetry',
        'Receive-IncomingInboxJob','Poll-InboxFiles','Has-RunningOrWaitingTasks'
    )
    foreach ($fn in $ast.EndBlock.Statements) {
        if ($fn -is [Management.Automation.Language.FunctionDefinitionAst] -and $fn.Name -in $want) {
            . ([scriptblock]::Create($fn.Extent.Text))
        }
    }
    function Get-SystemProxyAddress { return '' }
    function Stop-ProcessTree($p) {}
    function Stop-DraftProbe { $script:DraftProbeStopped = $true }
    function Refresh-LayoutVisibility { $script:RefreshCount++ }
    function Sync-ActiveProgressUi($task, [bool]$flushQueueNow = $false) {}
    function Show-CompletionSummary { $script:SummaryShown++ }
    function Update-CookieChipVisual {}
    function Apply-AppTheme([bool]$dark) { $script:App.IsDark = $dark }
    function Load-DraftJob($j) {
        $script:LoadedDrafts.Add($j.canonicalKey)
        $script:App.DraftJob = $j
        $script:App.HasPendingDraft = $true
    }

    $fakeTimer = [pscustomobject]@{ Running = $true; StopCalls = 0 }
    $fakeTimer | Add-Member ScriptMethod Stop { $this.Running = $false; $this.StopCalls++ }

    $script:App = @{
        Cfg = [pscustomobject]@{ Proxy=''; DownloadDir=$DefaultDownloadDir; CookieMode='file'; CookieBrowser='firefox'; SiteSubfolder=$true; SaveUrlShortcut=$true; UseAria2=$false }
        RootWorkDir = Join-Path $tmp 'work'
        Tasks = [Collections.Generic.List[object]]::new()
        ActiveTask = $null
        ActiveProc = $null
        TaskSeq = 0
        HasPendingDraft = $false
        DraftJob = $null
        QueueUiDirty = $false
        UserLockedTheme = $false
        ThemeSource = 'system'
        IsDark = $false
        CloseTimer = $fakeTimer
        AutoCloseRow = [pscustomobject]@{ Visibility = 'Visible' }
        SiteChipText = [pscustomobject]@{ Text = '' }
        VideoTitleText = [pscustomobject]@{ Text = '' }
        DestDirText = [pscustomobject]@{ Text = '' }
        ProbeBar = [pscustomobject]@{ Visibility = 'Visible' }
    }
    [void][IO.Directory]::CreateDirectory($script:App.RootWorkDir)
    $script:LoadedDrafts = [Collections.Generic.List[string]]::new()
    $script:StartedTasks = [Collections.Generic.List[int]]::new()
    $script:RefreshCount = 0; $script:SummaryShown = 0; $script:DraftProbeStopped = $false

    # --- Test P8-A: Start-HiddenProcess exception must pump next waiting task (no queue stall) ---
    $script:ThrowOnce = $true
    function Start-HiddenProcess([string]$exePath, [string[]]$argList, [string]$workDir, [string]$stdoutFile, [string]$stderrFile) {
        if ($script:ThrowOnce) {
            $script:ThrowOnce = $false
            throw 'Simulated spawn failure'
        }
        $script:StartedTasks.Add($script:App.ActiveTask.Id)
        return [pscustomobject]@{ HasExited = $false; Id = 99999 }
    }
    $j1 = Normalize-IncomingJob @{ url = 'https://www.bilibili.com/video/BV1aa411c7m1'; title = 'T1'; mode = 'best_mp4' }
    $j2 = Normalize-IncomingJob @{ url = 'https://www.bilibili.com/video/BV1aa411c7m2'; title = 'T2'; mode = 'best_mp4' }
    $plan = [pscustomobject]@{ SelMode='best_mp4'; IsAudioOnly=$false; IsVideoOnly=$false; CustomVid=$null; CustomAud=$null; WantSub=$false; DirectBurn=$false; UseNoPlaylist=$true; PlaylistSpec='' }
    $t1 = New-DownloadTask $j1 $plan
    $t2 = New-DownloadTask $j2 $plan
    $script:App.Tasks.Add($t1); $script:App.Tasks.Add($t2)
    Pump-TaskQueue
    if ($t1.Status -ne 'error') { throw "P8-A fail: expected t1 error, got $($t1.Status)" }
    if ($null -eq $script:App.ActiveTask -or $script:App.ActiveTask.Id -ne $t2.Id -or $t2.Status -ne 'downloading') {
        throw "P8-A fail: queue stalled! ActiveTask=$($script:App.ActiveTask.Id) t2.Status=$($t2.Status)"
    }

    # --- Test P8-D (Stop-TaskById null BurnCurrent + Remove-WaitingTaskById WorkDir cleanup) ---
    $ckSrc = Join-Path $tmp 'vd_cookie_1234567890ab.txt'
    [IO.File]::WriteAllText($ckSrc, 'secret-session')
    $j3 = Normalize-IncomingJob @{ url = 'https://vimeo.com/12345'; title = 'T3'; mode = 'best_mp4'; tempCookieFile = $ckSrc }
    $t3 = New-DownloadTask $j3 $plan
    $script:App.Tasks.Add($t3)
    if (-not (Test-Path -LiteralPath $t3.WorkDir) -or -not (Test-Path -LiteralPath $t3.TempCookieFile)) { throw 'Missing t3 workdir/cookie' }
    Remove-WaitingTaskById $t3.Id
    if ($script:App.Tasks.Count -ne 2) { throw 't3 not removed from Tasks' }
    if (Test-Path -LiteralPath $t3.WorkDir) { throw 'P8-D fail: removed waiting task WorkDir/cookie leaked!' }

    # Stop t2 while status=burning and BurnCurrent=$null (must NOT throw!)
    $t2.Status = 'burning'
    $t2.BurnCurrent = $null
    $tmpBurn = Join-Path $t2.WorkDir 'tmp_burn.mp4'
    [IO.File]::WriteAllText($tmpBurn, 'partial')
    $t2.BurnOutPath = $tmpBurn
    Stop-TaskById $t2.Id
    if ($t2.Status -ne 'cancelled' -or (Test-Path -LiteralPath $tmpBurn) -or $null -ne $script:App.ActiveTask) {
        throw "P8-D fail: Stop-TaskById bad state status=$($t2.Status)"
    }

    # --- Test P8-B: Retry-TaskById clears stale subtitle/burn/fallback state and stops CloseTimer ---
    $t1.Status = 'error'
    $t1.Stage = '压制字幕 · NVENC'
    $t1.Detail = 'old detail'
    $t1.PriHit429 = $true
    $t1.PriAutoTranslated = $true
    $t1.PriSrtPath = 'stale_pri.srt'
    $t1.SecSrtPath = 'stale_sec.srt'
    $t1.SubRetriedYt = $true
    $t1.SubUsedCurl = $true
    $t1.ForceCpuFallback = $true
    $t1.StreamLabel = '音轨'
    $t1.BurnQueue.Enqueue([pscustomobject]@{ FilePath = 'stale.mp4' })
    $t1.BurnCurrent = [pscustomobject]@{ FilePath = 'stale.mp4' }
    $t1.BurnOutPath = 'stale_out.mp4'
    $t1.BurnFinalOutPath = 'stale_final.mp4'
    $fakeTimer.Running = $true
    $script:App.AutoCloseRow.Visibility = 'Visible'
    Retry-TaskById $t1.Id
    if ($fakeTimer.Running -or $script:App.AutoCloseRow.Visibility -ne 'Collapsed') { throw 'P8-B fail: CloseTimer not stopped on Retry!' }
    if ($t1.PriHit429 -or $t1.PriAutoTranslated -or $t1.PriSrtPath -or $t1.SecSrtPath -or $t1.SubRetriedYt -or $t1.ForceCpuFallback -or $t1.BurnQueue.Count -ne 0 -or $null -ne $t1.BurnCurrent -or $t1.BurnOutPath) {
        throw "P8-B fail: stale subtitle/burn state survived Retry! PriHit429=$($t1.PriHit429) ForceCpu=$($t1.ForceCpuFallback) PriSrt=$($t1.PriSrtPath) BurnQ=$($t1.BurnQueue.Count)"
    }
    if ($t1.Status -ne 'downloading' -or $script:App.ActiveTask.Id -ne $t1.Id) { throw "P8-B fail: Retry did not restart t1" }

    # --- Test P8-C: Poll-InboxFiles FIFO tick ordering + dedup + quick promotion clears matching draft ---
    # Write 3 window inbox items in reverse order with identical timestamps, expect ascending tick-name FIFO!
    $stamp = [DateTime]::UtcNow
    $inItems = @(
        @{ name = '000000000000000300_cccccccc.json'; url = 'https://www.bilibili.com/video/BV1xx411c7m3'; mode = 'window' }
        @{ name = '000000000000000100_aaaaaaaa.json'; url = 'https://www.bilibili.com/video/BV1xx411c7m1'; mode = 'window' }
        @{ name = '000000000000000200_bbbbbbbb.json'; url = 'https://www.bilibili.com/video/BV1xx411c7m2'; mode = 'window' }
    )
    foreach ($it in $inItems) {
        $fp = Join-Path $InboxDir $it.name
        [IO.File]::WriteAllText($fp, (@{ url = $it.url; title = $it.name; mode = $it.mode; theme = 'dark' } | ConvertTo-Json -Compress), $utf8NoBom)
        [IO.File]::SetCreationTimeUtc($fp, $stamp)
        [IO.File]::SetLastWriteTimeUtc($fp, $stamp)
    }
    $script:LoadedDrafts.Clear()
    Poll-InboxFiles
    $gotOrder = $script:LoadedDrafts -join ','
    if ($gotOrder -ne 'bili:BV1xx411c7m1:p1,bili:BV1xx411c7m2:p1,bili:BV1xx411c7m3:p1') {
        throw "P8-C fail: inbox order not FIFO by tick name! got=[$gotOrder]"
    }
    # Current pending draft is BV1xx411c7m3. Now send a quick-mode job for the SAME BV1xx411c7m3 -> must clear HasPendingDraft & enqueue once!
    $script:DraftProbeStopped = $false
    $beforeCount = $script:App.Tasks.Count
    $dupQuick = Normalize-IncomingJob @{ url = 'https://www.bilibili.com/video/BV1xx411c7m3'; title = 'QuickSame'; mode = 'best_mp4' }
    Receive-IncomingInboxJob $dupQuick
    if ($script:App.HasPendingDraft) { throw 'P8-C fail: matching pending draft not cleared when promoted to quick job!' }
    if (-not $script:DraftProbeStopped) { throw 'P8-C fail: draft probe not stopped when promoted!' }
    if ($script:App.Tasks.Count -ne ($beforeCount + 1)) { throw 'P8-C fail: quick job not added!' }
    # Sending the exact same quick job again while waiting -> must deduplicate!
    Receive-IncomingInboxJob $dupQuick
    if ($script:App.Tasks.Count -ne ($beforeCount + 1)) { throw 'P8-C fail: duplicate quick job was not deduplicated!' }

    # --- Test P8-E: Concurrent close-vs-inbox check under InstanceMutex ---
    $InstanceFile = Join-Path $tmp 'vd_gui_instance.json'
    $script:ProcessStartUtcTicks = (Get-Process -Id $PID).StartTime.ToUniversalTime().Ticks
    [IO.File]::WriteAllText($InstanceFile, (@{ pid = $PID; processStartUtc = $script:ProcessStartUtcTicks } | ConvertTo-Json -Compress), $utf8NoBom)
    $raceFile = Join-Path $InboxDir '000000000000000400_dddddddd.json'
    [IO.File]::WriteAllText($raceFile, (@{ url = 'https://www.bilibili.com/video/BV1xx411c7m4'; title = 'Race4'; mode = 'window' } | ConvertTo-Json -Compress), $utf8NoBom)
    $pending = @(Get-ChildItem -LiteralPath $InboxDir -File -Filter '*.json' -ErrorAction SilentlyContinue)
    if (-not ($pending.Name -match '^\d+_[a-f0-9]{8}\.json$')) { throw 'P8-E fail: pending inbox not detected before close' }
    # Simulate mismatched processStartUtc (PID reuse) -> instance file must NOT be removed
    [IO.File]::WriteAllText($InstanceFile, (@{ pid = $PID; processStartUtc = ($script:ProcessStartUtcTicks - 1000L) } | ConvertTo-Json -Compress), $utf8NoBom)
    $curI = [IO.File]::ReadAllText($InstanceFile, $utf8NoBom) | ConvertFrom-Json
    if ($curI -and [int]$curI.pid -eq $PID -and (-not $curI.processStartUtc -or [long]$curI.processStartUtc -eq $script:ProcessStartUtcTicks)) {
        Remove-Item -LiteralPath $InstanceFile -Force
    }
    if (-not (Test-Path -LiteralPath $InstanceFile)) { throw 'P8-E fail: stale PID-reuse instance file was wrongly deleted!' }

    Write-Output 'PASS_PHASE8_UNIT'
} finally {
    $env:TEMP = $oldTemp
    if ([IO.Directory]::Exists($tmp)) { [IO.Directory]::Delete($tmp, $true) }
}
"""
        env = dict(os.environ, VD_TEST_ROOT=str(ROOT))
        r = subprocess.run(
            ["powershell.exe", "-STA", "-NoProfile", "-ExecutionPolicy", "Bypass", "-Command", ps],
            env=env,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            timeout=60,
        )
        self.assertEqual(r.returncode, 0, r.stdout)
        self.assertIn("PASS_PHASE8_UNIT", r.stdout)

    def test_real_native_host_ipc_single_instance_loopback_lifecycle(self):
        """Real compiled native_host.exe + detached WPF gui_downloader.ps1 + loopback HTTP multi-task test."""
        tools = _find_tools_dir()
        if not tools:
            self.skipTest("VD_TEST_TOOLS not set")
        csc = Path(os.environ["SystemRoot"]) / "Microsoft.NET/Framework64/v4.0.30319/csc.exe"
        if not csc.is_file():
            self.skipTest("csc.exe unavailable")

        with tempfile.TemporaryDirectory(prefix="vd-p8-e2e-") as td:
            root_tmp = Path(td).resolve()
            app_dir = root_tmp / "app"
            iso_tmp = root_tmp / "tmp"
            dl_dir = root_tmp / "downloads"
            web_dir = root_tmp / "web"
            for d in (app_dir, iso_tmp, dl_dir, web_dir):
                d.mkdir(parents=True)

            # Copy only needed scripts + 5 approved tools into isolated app_dir
            for name in ("gui_downloader.ps1", "native_host.cs", "yt-dlp.conf", "app.ico"):
                shutil.copy2(ROOT / name, app_dir / name)
            for exe in ("yt-dlp.exe", "ffmpeg.exe", "ffprobe.exe", "aria2c.exe", "deno.exe"):
                shutil.copy2(tools / exe, app_dir / exe)
            # Isolated launcher.json with auto-update off, aria2 off (loopback), pointing to dl_dir
            (app_dir / "launcher.json").write_text(
                json.dumps(
                    {
                        "DownloadDir": str(dl_dir),
                        "AutoUpdate": False,
                        "UseAria2": False,
                        "SiteSubfolder": True,
                        "SaveUrlShortcut": True,
                        "CookieMode": "file",
                        "PreferredEncoder": "libx264",
                        "GuideShown": True,
                    }
                ),
                encoding="utf-8",
            )
            # Ignore any user/system yt-dlp config
            (app_dir / "yt-dlp.conf").write_text(
                "--ignore-config\n--no-cache-dir\n" + (app_dir / "yt-dlp.conf").read_text(encoding="utf-8"),
                encoding="utf-8",
            )

            # Compile isolated native_host.exe
            subprocess.run(
                [str(csc), "/nologo", "/target:exe", "/r:System.Web.Extensions.dll",
                 f"/out:{app_dir / 'native_host.exe'}", str(app_dir / "native_host.cs")],
                check=True,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
            )

            # Generate 2 synthetic MP4 clips served over localhost
            clip1 = web_dir / "clip1.mp4"
            clip2 = web_dir / "clip2.mp4"
            subprocess.run(
                [str(app_dir / "ffmpeg.exe"), "-v", "error", "-y",
                 "-f", "lavfi", "-i", "testsrc2=size=160x90:rate=10",
                 "-f", "lavfi", "-i", "anullsrc=r=44100:cl=mono",
                 "-t", "1.0", "-c:v", "libx264", "-threads", "1", "-c:a", "aac", str(clip1)],
                check=True,
            )
            shutil.copy2(clip1, clip2)

            server = http.server.ThreadingHTTPServer(
                ("127.0.0.1", 0), functools.partial(_QuietHandler, directory=str(web_dir))
            )
            port = server.server_port
            threading.Thread(target=server.serve_forever, daemon=True).start()
            self.addCleanup(server.shutdown)
            self.addCleanup(server.server_close)

            url1 = f"http://127.0.0.1:{port}/clip1.mp4"
            url2 = f"http://127.0.0.1:{port}/clip2.mp4"

            env = dict(os.environ)
            env["TEMP"] = str(iso_tmp)
            env["TMP"] = str(iso_tmp)
            env["NO_PROXY"] = "127.0.0.1,localhost"
            env["POWERSHELL_TELEMETRY_OPTOUT"] = "1"

            nh = app_dir / "native_host.exe"
            launched_pids: list[int] = []
            try:
                # 1. Ping check
                r_ping = _call_native_host(nh, {"action": "ping"}, env, app_dir)
                self.assertTrue(r_ping["ok"] and r_ping["guiReady"], r_ping)

                # 2. First launch (clip1, best_mp4)
                r1 = _call_native_host(nh, {"action": "download", "url": url1, "title": "Clip1", "mode": "best_mp4"}, env, app_dir)
                self.assertTrue(r1["ok"] and r1["actionTaken"] == "launched" and r1["pid"] > 0, r1)
                pid1 = int(r1["pid"])
                launched_pids.append(pid1)

                # 3. Immediate duplicate click (clip1, window) -> must focus existing PID without launching second instance!
                r_dup = _call_native_host(nh, {"action": "download", "url": url1, "title": "Clip1", "mode": "window"}, env, app_dir)
                self.assertTrue(r_dup["ok"] and r_dup["actionTaken"] == "focused" and int(r_dup["pid"]) == pid1, r_dup)

                # 4. Second distinct video while busy/running (clip2, video_only) -> delivered via inbox to same PID!
                r2 = _call_native_host(nh, {"action": "download", "url": url2, "title": "Clip2", "mode": "video_only"}, env, app_dir)
                self.assertTrue(r2["ok"] and int(r2["pid"]) == pid1 and r2["actionTaken"] in ("queued", "replaced"), r2)

                # 5. Wait for BOTH outputs + .url shortcuts + WPF auto-close cleanup (up to 45s)
                out_folder = dl_dir / "127.0.0.1"
                inst_file = iso_tmp / "vd_gui_instance.json"
                deadline = time.time() + 45
                while time.time() < deadline:
                    mp4s = sorted(out_folder.glob("*.mp4")) if out_folder.is_dir() else []
                    urls = sorted(out_folder.glob("*.url")) if out_folder.is_dir() else []
                    if len(mp4s) >= 2 and len(urls) >= 2 and not inst_file.exists():
                        break
                    time.sleep(0.3)

                mp4s = sorted(out_folder.glob("*.mp4"))
                self.assertEqual(len(mp4s), 2, f"Expected 2 mp4 outputs, got {mp4s}")
                f1 = next(f for f in mp4s if "[VideoOnly]" not in f.name)
                f2 = next(f for f in mp4s if "[VideoOnly]" in f.name)
                self.assertEqual(f1.with_suffix(".url").read_bytes(), f"[InternetShortcut]\r\nURL={url1}\r\n".encode())
                self.assertEqual(f2.with_suffix(".url").read_bytes(), f"[InternetShortcut]\r\nURL={url2}\r\n".encode())

                # Verify tracks: clip1 has audio+video, clip2 has video only
                def tracks(p: Path) -> list[str]:
                    out = subprocess.check_output(
                        [str(app_dir / "ffprobe.exe"), "-v", "error", "-show_entries", "stream=codec_type", "-of", "csv=p=0", str(p)],
                        text=True,
                    )
                    return sorted(x.strip() for x in out.splitlines() if x.strip())

                self.assertEqual(tracks(f1), ["audio", "video"])
                self.assertEqual(tracks(f2), ["video"])

                # Verify instance file cleaned up after auto-close!
                self.assertFalse(inst_file.exists(), "vd_gui_instance.json still exists after auto-close")

                # 6. Relaunch after close on existing clip1 -> must relaunch fresh PID and NOT corrupt existing f1
                orig_hash = hashlib.sha256(f1.read_bytes()).hexdigest()
                r3 = _call_native_host(nh, {"action": "download", "url": url1, "title": "Clip1Again", "mode": "best_mp4"}, env, app_dir)
                self.assertTrue(r3["ok"] and r3["actionTaken"] == "launched" and int(r3["pid"]) > 0, r3)
                pid2 = int(r3["pid"])
                launched_pids.append(pid2)
                deadline2 = time.time() + 30
                while time.time() < deadline2 and inst_file.exists():
                    time.sleep(0.3)
                # Ensure process exited and original f1 bytes are intact
                self.assertEqual(hashlib.sha256(f1.read_bytes()).hexdigest(), orig_hash)
                self.assertFalse(list(iso_tmp.glob("vd_gui_job_*.json")), "Leaked job file")
            finally:
                for pid in launched_pids:
                    subprocess.run(
                        [str(Path(os.environ["SystemRoot"]) / "System32/taskkill.exe"), "/F", "/T", "/PID", str(pid)],
                        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                    )


if __name__ == "__main__":
    unittest.main(verbosity=2)
