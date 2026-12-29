#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
Targeted offline regression tests for Phase 5-7 modularization:
  - Windows shared yt-dlp transport/proxy/aria2/PCDN forceNative fallback policy
  - Windows YouTube 429 ASR sentence-level bilingual fallback track selection & trigger
  - Windows multi-P / batch format specs, bilingual soft MKV + hard MP4 burn, and non-overwrite protection
  - Linux vd_download & vd_transcode context routing, cookie cleanup, audio strip, soft MKV burn & non-overwrite

Uses ONLY isolated temp directories and synthetic FFmpeg media (no network, no accounts, no real user dirs).
"""

import json
import os
import shutil
import subprocess
import sys
import tempfile
import types
import unittest
from pathlib import Path
from unittest.mock import patch

ROOT = Path(os.environ.get("VD_SOURCE", Path(__file__).resolve().parents[1])).resolve()
LINUX = ROOT / "linux"
if str(LINUX) not in sys.path:
    sys.path.insert(0, str(LINUX))


def _ensure_linux_app():
    if os.name == "nt" and "fcntl" not in sys.modules:
        sys.modules["fcntl"] = types.ModuleType("fcntl")
    import video_downloader as app
    return app


def _find_tool_exe(name: str) -> str:
    found = shutil.which(name)
    if found:
        return found
    tools_dir = os.environ.get("VD_TEST_TOOLS", "")
    if tools_dir:
        cand = Path(tools_dir) / (name + (".exe" if os.name == "nt" else ""))
        if cand.is_file():
            return str(cand)
    return ""


class Phase5To7LinuxFlows(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="vd-p57-lin-")
        self.addCleanup(self.tmp.cleanup)
        self.dir = Path(self.tmp.name)
        self.app = _ensure_linux_app()
        self.state = dict(self.app.default_state(), DownloadDir=str(self.dir / "dl"))
        for attr, val in (
            ("CONFIG_DIR", self.dir / "cfg"),
            ("DATA_DIR", self.dir / "data"),
            ("BIN_DIR", self.dir / "data" / "bin"),
            ("STATE_FILE", self.dir / "cfg" / "launcher.json"),
            ("LOCAL_CONF", self.dir / "cfg" / "yt-dlp.conf"),
        ):
            p = patch.object(self.app, attr, val)
            p.start()
            self.addCleanup(p.stop)
        (self.dir / "cfg").mkdir(parents=True, exist_ok=True)
        (self.dir / "cfg" / "yt-dlp.conf").write_text("# test\n", encoding="utf-8")

    def test_download_context_routing_and_cookie_cleanup(self):
        app = self.app
        (self.dir / "cfg" / "bilibili_cookies.txt").write_text("# Netscape HTTP Cookie File\n", encoding="utf-8")
        with patch.object(app, "find_tool", return_value="/usr/bin/aria2c"), patch.object(app, "get_system_proxy", return_value=""):
            # Bilibili -> 4 connections + check-certificate=true + runtime cookie copy
            ctx_b = app.build_ytdlp_context("Bilibili", self.state, "https://www.bilibili.com/video/BV1xx411c7mD?p=2")
            try:
                self.assertTrue(ctx_b["aria2_active"])
                self.assertIn("--downloader", ctx_b["args"])
                a_opts = ctx_b["args"][ctx_b["args"].index("--downloader-args") + 1]
                self.assertIn("-x 4 -s 4 ", a_opts)
                self.assertIn("--check-certificate=true", a_opts)
                self.assertIsNotNone(ctx_b["temp_cookie"])
                self.assertTrue(ctx_b["temp_cookie"].is_file())
            finally:
                app.dispose_context(ctx_b)
            self.assertFalse(ctx_b["temp_cookie"].exists())

            # YouTube -> native 10M chunks (no aria2c)
            ctx_y = app.build_ytdlp_context("YouTube", self.state, "https://www.youtube.com/watch?v=ExAmple1234")
            try:
                self.assertFalse(ctx_y["aria2_active"])
                self.assertNotIn("--downloader", ctx_y["args"])
                self.assertEqual(ctx_y["args"][ctx_y["args"].index("--http-chunk-size") + 1], "10M")
            finally:
                app.dispose_context(ctx_y)

            # SOCKS proxy -> native fallback even for Bilibili
            ctx_s = app.build_ytdlp_context("Bilibili", dict(self.state, Proxy="socks5://127.0.0.1:1080"))
            try:
                self.assertFalse(ctx_s["aria2_active"])
                self.assertNotIn("--downloader", ctx_s["args"])
            finally:
                app.dispose_context(ctx_s)

    def test_transcode_probe_strip_and_soft_burn_non_overwrite(self):
        ffmpeg = _find_tool_exe("ffmpeg")
        ffprobe = _find_tool_exe("ffprobe")
        if not ffmpeg or not ffprobe:
            self.skipTest("ffmpeg/ffprobe unavailable")
        app = self.app
        clip = self.dir / "sample [BV1xx411c7mD].mp4"
        subprocess.run(
            [
                ffmpeg, "-v", "error", "-y",
                "-f", "lavfi", "-i", "color=blue:s=160x90:r=10",
                "-f", "lavfi", "-i", "anullsrc=r=44100:cl=mono",
                "-t", "0.7", "-c:v", "libx264", "-c:a", "aac", str(clip),
            ],
            check=True,
        )
        pri = self.dir / "pri.srt"
        sec = self.dir / "sec.srt"
        pri.write_text("1\n00:00:00,000 --> 00:00:00,500\n主字幕测试\n", encoding="utf-8")
        sec.write_text("1\n00:00:00,200 --> 00:00:00,600\nSecondary subtitle\n", encoding="utf-8")

        def fake_find_tool(name):
            return ffmpeg if name == "ffmpeg" else (ffprobe if name == "ffprobe" else None)

        url = "https://www.bilibili.com/video/BV1xx411c7mD/"
        work = self.dir / "sub_work"
        work.mkdir()
        with patch.object(app, "find_tool", side_effect=fake_find_tool), patch.object(app, "cprint"):
            w, h, dur, ac = app.probe_video_info(str(clip))
            self.assertEqual((w, h, ac), (160, 90, "aac"))
            self.assertGreater(dur, 0.3)

            # Soft bilingual MKV burn preserves raw clip and creates .desktop shortcut
            ok = app.burn_subtitles_on_video(
                str(clip), str(pri), str(sec), False,
                {"id": "libx264", "label": "CPU", "short": "CPU"},
                0, 1.0, False, True, url, self.state, work,
            )
            self.assertTrue(ok)
            out_mkv = clip.with_name("sample [BV1xx411c7mD] [双语字幕].mkv")
            self.assertTrue(out_mkv.is_file())
            self.assertTrue(clip.is_file())
            self.assertIn(f"URL={url}", out_mkv.with_suffix(".desktop").read_text(encoding="utf-8"))
            events = [ln for ln in (work / "merged.ass").read_text(encoding="utf-8").splitlines() if ln.startswith("Dialogue:")]
            self.assertEqual(len(events), 3)

            # Non-overwrite protection: existing output refuses overwrite and keeps sentinel intact
            sentinel = b"KEEP_EXISTING_OUTPUT"
            out_mkv.write_bytes(sentinel)
            ok2 = app.burn_subtitles_on_video(
                str(clip), str(pri), str(sec), False,
                {"id": "libx264", "label": "CPU", "short": "CPU"},
                0, 1.0, False, False, url, self.state, work,
            )
            self.assertFalse(ok2)
            self.assertEqual(out_mkv.read_bytes(), sentinel)
            self.assertTrue(clip.is_file())

            # Pure video lossless audio strip (idempotent)
            app.strip_audio_if_present(str(clip))
            self.assertEqual(app.probe_video_info(str(clip))[3], "")
            app.strip_audio_if_present(str(clip))
            self.assertEqual(app.probe_video_info(str(clip))[3], "")


@unittest.skipUnless(os.name == "nt", "Windows PowerShell 5.1 only")
class Phase5To7WindowsFlows(unittest.TestCase):
    def test_windows_policy_429_fallback_and_burn_safety(self):
        ffmpeg = _find_tool_exe("ffmpeg")
        ffprobe = _find_tool_exe("ffprobe")
        if not ffmpeg or not ffprobe:
            self.skipTest("ffmpeg/ffprobe unavailable")
        ps_script = r"""
$ErrorActionPreference = 'Stop'
$root = $env:VD_TEST_ROOT
$FfmpegExe = $env:VD_TEST_FFMPEG
$FfprobeExe = $env:VD_TEST_FFPROBE
$tmp = Join-Path ([IO.Path]::GetTempPath()) ('vd-p57-win-' + [guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($tmp)
try {
    # 1. Test shared New-YtDlpCoreArgs + CLI New-YtDlpContext + GUI Build-YtDlpBaseArgs parity
    $BaseDir = $tmp
    $DefaultDownloadDir = Join-Path $tmp 'Downloads'
    $Aria2Exe = Join-Path $tmp 'aria2c.exe'
    [IO.File]::WriteAllText($Aria2Exe, 'stub')
    $utf8NoBom = [Text.UTF8Encoding]::new($false)

    $astD = [Management.Automation.Language.Parser]::ParseFile((Join-Path $root 'downloader.ps1'), [ref]$null, [ref]$null)
    $wantD = @(
        'Get-SystemProxyAddress','Test-WebUrl','Detect-Site','Get-SiteFolderName','Get-EffectiveDownloadDir',
        'Resolve-CookieFile','Write-UrlShortcutForMedia','New-YtDlpCoreArgs','New-YtDlpContext','Dispose-YtDlpContext',
        'Format-Duration','Format-WinArgList','Stop-ProcessTree','Read-SharedTextTail','Get-AudioCodecName',
        'Get-VideoDimensions','Test-ValidVideoOutput','Invoke-ExeFirstLine','Convert-SrtTimeToMs','Format-AssTime',
        'Parse-SrtFile','Normalize-SubtitleTrackCues','Build-MergedAssFile','Get-VideoDurationSeconds',
        'Get-AudioArgsForVideo','Get-FfmpegMetadataArgs','Get-AvailableEncoders','Get-EncoderFfmpegArgs',
        'Test-HasDualNvenc','Test-SupportsDualSegmentBurn','Invoke-FfmpegWithProgress','Start-ManagedProcess',
        'Read-FfmpegProgressFile','Enter-CancelCapture','Exit-CancelCapture','Test-CancelKeyPressed',
        'Set-TerminalProgressState','Get-ConsoleDisplayWidth','Limit-ConsoleDisplayText','Write-InlineProgressBar',
        'Clear-InlineProgressLine','Invoke-BurnSubtitleOnVideo','Build-BatchFormatSpec'
    )
    foreach ($fn in $astD.EndBlock.Statements) {
        if ($fn -is [Management.Automation.Language.FunctionDefinitionAst] -and $fn.Name -in $wantD) {
            . ([scriptblock]::Create($fn.Extent.Text))
        }
    }
    function Get-SystemProxyAddress { return '' }

    $state = [pscustomobject]@{
        Proxy = ''; DownloadDir = $DefaultDownloadDir; CookieMode = 'file'; CookieBrowser = 'firefox'
        SiteSubfolder = $true; SaveUrlShortcut = $true; UseAria2 = $true
    }
    # Bilibili 4-conn + check-certificate=true
    $ctxB = New-YtDlpContext 'Bilibili' $state -url 'https://www.bilibili.com/video/BV1xx411c7mD?p=2'
    if (-not $ctxB.Aria2Active -or $ctxB.Aria2Connections -ne 4) { throw 'CLI Bilibili aria2 conn mismatch' }
    $optsB = $ctxB.BaseArgs[$ctxB.BaseArgs.IndexOf('--downloader-args') + 1]
    if (-not $optsB.Contains('--check-certificate=true')) { throw 'Missing TLS check-certificate=true' }

    # YouTube native 10M
    $ctxY = New-YtDlpContext 'YouTube' $state -url 'https://www.youtube.com/watch?v=ExAmple1234'
    if ($ctxY.Aria2Active -or $ctxY.BaseArgs.Contains('--downloader')) { throw 'YouTube must stay native' }

    # PCDN forceNative fallback via shared New-YtDlpCoreArgs
    $coreNative = New-YtDlpCoreArgs -site 'Bilibili' -effectiveDir $DefaultDownloadDir -cfg $state -forceNative $true
    if ($coreNative.Aria2Active -or $coreNative.BaseArgs.Contains('--downloader')) { throw 'forceNative fallback broken' }

    # SOCKS proxy safe fallback
    $socksState = [pscustomobject]@{ Proxy = 'socks5://127.0.0.1:1080'; DownloadDir = $DefaultDownloadDir; UseAria2 = $true }
    $coreSocks = New-YtDlpCoreArgs -site 'Bilibili' -effectiveDir $DefaultDownloadDir -cfg $socksState -forceNative $false
    if ($coreSocks.Aria2Active -or $coreSocks.FallbackKey -ne 'socks') { throw 'SOCKS fallback broken' }

    # Batch format spec (1080P pure video, pure audio, 1080P H.264+AAC fallback)
    $fVo = Build-BatchFormatSpec 3 0 4
    if ($fVo -notmatch 'height<=1080' -or $fVo -notmatch 'acodec=none') { throw "Unexpected video-only spec: $fVo" }
    $fAo = Build-BatchFormatSpec 5 0 0
    if ($fAo -ne 'ba') { throw "Unexpected audio-only spec: $fAo" }
    $fAv = Build-BatchFormatSpec 3 1 1
    if ($fAv -notmatch 'vcodec\^=avc1' -or $fAv -notmatch 'acodec\^=mp4a' -or $fAv -notmatch 'bv\*\+ba/b$') { throw "Unexpected AV spec: $fAv" }

    # Synthetic clip + soft MKV + hard MP4 CPU bilingual burn + non-overwrite guard
    $clip = Join-Path $tmp 'clip [BV1xx411c7mD].mp4'
    & $FfmpegExe -v error -y -f lavfi -i 'color=blue:s=160x90:r=10' -f lavfi -i 'anullsrc=r=44100:cl=mono' -t 0.7 -c:v libx264 -c:a aac $clip
    if ($LASTEXITCODE -ne 0) { throw 'ffmpeg fixture failed' }
    $dims = Get-VideoDimensions $clip
    if ($dims.Width -ne 160 -or $dims.Height -ne 90) { throw "Unexpected dims: $($dims.Width)x$($dims.Height)" }

    $priSrt = Join-Path $tmp 'pri.srt'
    $secSrt = Join-Path $tmp 'sec.srt'
    [IO.File]::WriteAllText($priSrt, "1`r`n00:00:00,000 --> 00:00:00,500`r`n主字幕`r`n", $utf8NoBom)
    [IO.File]::WriteAllText($secSrt, "1`r`n00:00:00,200 --> 00:00:00,600`r`nEnglish sub`r`n", $utf8NoBom)
    $work = Join-Path $tmp 'burn_work'
    [void][IO.Directory]::CreateDirectory($work)
    $script:CancelRequested = $false
    $script:LastBarLen = 0
    $cpuEnc = [pscustomobject]@{ Id = 'libx264'; IsGpu = $false; Label = 'CPU'; Short = 'CPU' }
    $url = 'https://www.bilibili.com/video/BV1xx411c7mD/'

    $okSoft = Invoke-BurnSubtitleOnVideo -videoPath $clip -priSrt $priSrt -secSrt $secSrt `
        -choice ([pscustomobject]@{ HardBurn = $false; EncoderObj = $cpuEnc; QualityTier = 0; FontScale = 1.0; KeepAss = $true; DeleteRaw = $false }) `
        -workDir $work -SplitDecision 'no' -SourceUrl $url -State $state
    if (-not $okSoft) { throw 'Soft MKV burn failed' }
    $outMkv = Join-Path $tmp 'clip [BV1xx411c7mD] [双语字幕].mkv'
    if (-not (Test-Path -LiteralPath $outMkv) -or -not (Test-Path -LiteralPath ([IO.Path]::ChangeExtension($outMkv, '.url')))) { throw 'Missing soft MKV or .url' }

    # Non-overwrite guard on existing MKV
    [IO.File]::WriteAllText($outMkv, 'KEEP_ME', $utf8NoBom)
    $okDup = Invoke-BurnSubtitleOnVideo -videoPath $clip -priSrt $priSrt -secSrt $secSrt `
        -choice ([pscustomobject]@{ HardBurn = $false; EncoderObj = $cpuEnc; QualityTier = 0; FontScale = 1.0; KeepAss = $false; DeleteRaw = $false }) `
        -workDir $work -SplitDecision 'no' -SourceUrl $url -State $state
    if ($okDup -or [IO.File]::ReadAllText($outMkv) -ne 'KEEP_ME' -or -not (Test-Path -LiteralPath $clip)) { throw 'Non-overwrite guard failed' }

    # Hard MP4 CPU burn
    $okHard = Invoke-BurnSubtitleOnVideo -videoPath $clip -priSrt $priSrt -secSrt $secSrt `
        -choice ([pscustomobject]@{ HardBurn = $true; EncoderObj = $cpuEnc; QualityTier = 0; FontScale = 1.0; KeepAss = $false; DeleteRaw = $false }) `
        -workDir $work -SplitDecision 'no' -SourceUrl $url -State $state
    if (-not $okHard) { throw 'Hard MP4 burn failed' }
    $outMp4 = Join-Path $tmp 'clip [BV1xx411c7mD] [双语字幕].mp4'
    if (-not (Test-ValidVideoOutput $outMp4) -or -not (Test-Path -LiteralPath $clip)) { throw 'Invalid hard MP4 or raw lost' }

    # 2. Test GUI YouTube 429 ASR sentence-level bilingual fallback triggers cleanly
    $astG = [Management.Automation.Language.Parser]::ParseFile((Join-Path $root 'gui_downloader.ps1'), [ref]$null, [ref]$null)
    $wantG = @('Find-OriginalSpeechTrack','Complete-SubtitleFetchStep','Find-OrConvertFetchedSrt')
    foreach ($fn in $astG.EndBlock.Statements) {
        if ($fn -is [Management.Automation.Language.FunctionDefinitionAst] -and $fn.Name -in $wantG) {
            . ([scriptblock]::Create($fn.Extent.Text))
        }
    }
    $tracks = @(
        [pscustomobject]@{ Code = 'zh-Hans'; Source = 'auto'; DirectUrl = 'https://www.youtube.com/api/timedtext?v=abc&tlang=zh-Hans' }
        [pscustomobject]@{ Code = 'en';      Source = 'auto'; DirectUrl = 'https://www.youtube.com/api/timedtext?v=abc&lang=en' }
    )
    $orig = Find-OriginalSpeechTrack -tracks $tracks -excludeTrack $tracks[0]
    if ($null -eq $orig -or $orig.Code -ne 'en') { throw 'Find-OriginalSpeechTrack failed to pick native non-tlang track' }

    # Simulate bilingual 429: pri fails with 429, sec succeeds -> must invoke Start-AsyncSubtitleTranslate(sec, zh-Hans)
    $subDir = Join-Path $tmp 'gui_sub'
    [void][IO.Directory]::CreateDirectory($subDir)
    $errLog = Join-Path $subDir 'pri_err.txt'
    [IO.File]::WriteAllText($errLog, 'curl: (22) The requested URL returned error: 429', $utf8NoBom)
    $secFile = Join-Path $subDir 'sec_1.en.srt'
    [IO.File]::WriteAllText($secFile, "1`r`n00:00:00,000 --> 00:00:01,000`r`nHello`r`n", $utf8NoBom)

    $script:fetched = [Collections.Generic.List[string]]::new()
    $script:translated = $null
    function Start-AsyncSubtitleFetch($task, $track, $prefix, $nextStatus, $forceYtDlp = $false) {
        $script:fetched.Add("$nextStatus`:$($track.Code)")
    }
    function Start-AsyncSubtitleTranslate($task, [string]$sourceSrt, [string]$targetCode) {
        $script:translated = "$sourceSrt=>$targetCode"
        return $true
    }
    $task = [pscustomobject]@{
        SubDir = $subDir; SubPrefix = 'pri_1'; SubErrLog = $errLog; SubUsedCurl = $true; SubRetriedYt = $false
        PriSrtPath = ''; SecSrtPath = ''; PriHit429 = $false; SubWarning = ''; SubSrcTrack = $null
        BurnCurrent = [pscustomobject]@{ FilePath = $clip; SourceUrl = $url }
        Plan = [pscustomobject]@{ PriTrack = $tracks[0]; SecTrack = $tracks[1]; AllSubTracks = $tracks }
    }
    Complete-SubtitleFetchStep -task $task -track $tracks[0] -stepStatus 'sub_pri'
    if (-not $task.PriHit429 -or $script:fetched.Count -ne 1 -or $script:fetched[0] -ne 'sub_sec:en') {
        throw "Unexpected 429 pri step: PriHit429=$($task.PriHit429) fetched=$($script:fetched -join ',')"
    }
    $task.SubPrefix = 'sec_1'
    Complete-SubtitleFetchStep -task $task -track $tracks[1] -stepStatus 'sub_sec'
    if ($script:translated -ne "$secFile=>zh-Hans") {
        throw "Expected bilingual 429 translate trigger, got: $($script:translated)"
    }
    Write-Output 'PASS_WINDOWS_PHASE5_7'
} finally {
    if ([IO.Directory]::Exists($tmp)) { [IO.Directory]::Delete($tmp, $true) }
}
"""
        env = dict(os.environ, VD_TEST_ROOT=str(ROOT), VD_TEST_FFMPEG=ffmpeg, VD_TEST_FFPROBE=ffprobe)
        r = subprocess.run(
            ["powershell.exe", "-STA", "-NoProfile", "-ExecutionPolicy", "Bypass", "-Command", ps_script],
            env=env,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            timeout=60,
        )
        self.assertEqual(r.returncode, 0, r.stdout)
        self.assertIn("PASS_WINDOWS_PHASE5_7", r.stdout)


if __name__ == "__main__":
    unittest.main(verbosity=2)
