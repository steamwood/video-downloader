#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
Counterexample & regression verification suite for Astra Final Review P1-1, P1-2, and P1-3.

Covers:
  - P1-1 (Windows): target tamper & target move blocked by whole-family kernel no-write/no-delete locks during cleanup;
                    source name swap rejected; untrusted target reported as failed (never switches DownloadDir);
                    clean 4-member family + fresh restart inspect-family.
  - P1-1 (Linux)  : safe copy-keep mode (removes verified .part aliases, keeps user sources intact, never emits false
                    'cleaned', returns 'copied_sources_retained'); target tamper after .part unlink fails closed and
                    refuses to switch DownloadDir; restart inspect-family verifies target SHA-256.
  - P1-2 (Windows): RecoveryFiles-protected raw stream survives error -> retry (while another task runs) ->
                    retry same-name isolation -> remove waiting -> window close; session cookie/logs cleaned;
                    unprotected waiting task WorkDir still deleted; real WPF QueueItemsHost Retry/Remove button click test.
  - P1-3 (Linux)  : parse_bili_nav_json & inspect_cookie_auth fallback on empty / HTML / bad JSON / login / logout
                    across valid, expired, and empty synthetic cookie files, triggered via K menu, header, and download entry.

Strictly isolated in disposable temp directories. Zero network, zero real cookies/profiles/installations.
"""

import atexit
import contextlib
import hashlib
import io
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time
import types
import unittest
from pathlib import Path
from unittest.mock import patch

ROOT = Path(os.environ.get("VD_SOURCE", Path(__file__).resolve().parents[1])).resolve()
LINUX = ROOT / "linux"
PHASE0 = ROOT / "tests" / "phase0"
MIGRATION = ROOT / "tests" / "migration"
for _p in (str(LINUX), str(PHASE0), str(MIGRATION)):
    if _p not in sys.path:
        sys.path.insert(0, _p)


@contextlib.contextmanager
def _isolated_linux_app(home: Path):
    if os.name == "nt" and "fcntl" not in sys.modules:
        sys.modules["fcntl"] = types.ModuleType("fcntl")
    import vd_common
    import video_downloader as app

    saved_tempdir = tempfile.tempdir
    env_keys = ("HOME", "USERPROFILE", "XDG_CONFIG_HOME", "XDG_DATA_HOME", "XDG_RUNTIME_DIR", "TMP", "TEMP", "TMPDIR")
    saved_env = {k: os.environ.get(k) for k in env_keys}
    saved_app = {
        k: getattr(app, k)
        for k in ("CONFIG_DIR", "DATA_DIR", "BIN_DIR", "RUNTIME_DIR", "STATE_FILE", "LOCAL_CONF")
    }
    saved_common = {
        k: getattr(vd_common, k)
        for k in ("CONFIG_DIR", "DATA_DIR", "BIN_DIR", "RUNTIME_DIR")
    }
    saved_bili_account = app.ENV.bili_account
    saved_bg_result = app.ENV._bg_result
    saved_bg_done = app.ENV._bg_done.is_set()
    try:
        cfg = home / "cfg"
        data = home / "data"
        bin_dir = data / "bin"
        run = home / "run"
        app.CONFIG_DIR = vd_common.CONFIG_DIR = cfg
        app.DATA_DIR = vd_common.DATA_DIR = data
        app.BIN_DIR = vd_common.BIN_DIR = bin_dir
        app.RUNTIME_DIR = vd_common.RUNTIME_DIR = run
        app.STATE_FILE = cfg / "launcher.json"
        app.LOCAL_CONF = cfg / "yt-dlp.conf"
        for d in (cfg, data, bin_dir, run):
            d.mkdir(mode=0o700, parents=True, exist_ok=True)
        yield app
    finally:
        for k, v in saved_app.items():
            setattr(app, k, v)
        for k, v in saved_common.items():
            setattr(vd_common, k, v)
        app.ENV.bili_account = saved_bili_account
        app.ENV._bg_result = saved_bg_result
        if saved_bg_done:
            app.ENV._bg_done.set()
        else:
            app.ENV._bg_done.clear()
        tempfile.tempdir = saved_tempdir
        for k, v in saved_env.items():
            if v is None:
                os.environ.pop(k, None)
            else:
                os.environ[k] = v


class P1_3_LinuxBiliNavFallbackTests(unittest.TestCase):
    def _write_cookie(self, path: Path, exp: int | None):
        if exp is None:
            path.write_text("", encoding="utf-8")
        else:
            path.write_text(
                f"# Netscape HTTP Cookie File\n.bilibili.com\tTRUE\t/\tFALSE\t{exp}\tSESSDATA\tfake_token_123\n",
                encoding="utf-8",
            )

    def test_parse_bili_nav_json_all_responses_and_cookie_states(self):
        with tempfile.TemporaryDirectory(prefix="vd-p13-") as td:
            home = Path(td).resolve()
            with _isolated_linux_app(home) as app:
                import vd_media
                # Must exist in vd_media AND be re-exported on video_downloader
                self.assertTrue(hasattr(vd_media, "inspect_cookie_auth"))
                self.assertIs(app.inspect_cookie_auth, vd_media.inspect_cookie_auth)

                future_exp = int(time.time()) + 86400 * 30
                past_exp = int(time.time()) - 86400
                valid_ck = home / "bilibili_valid.txt"
                expired_ck = home / "bilibili_expired.txt"
                empty_ck = home / "bilibili_empty.txt"
                self._write_cookie(valid_ck, future_exp)
                self._write_cookie(expired_ck, past_exp)
                self._write_cookie(empty_ck, None)

                # Empty / HTML / bad JSON fallback across valid, expired, and empty cookie files
                for raw in ("", "<html>502 Bad Gateway</html>", "{broken json"):
                    res_v = app.parse_bili_nav_json(raw, valid_ck)
                    self.assertTrue(res_v["is_login"], (raw, res_v))
                    self.assertIn("本地 SESSDATA 有效", res_v["summary"])

                    res_e = app.parse_bili_nav_json(raw, expired_ck)
                    self.assertFalse(res_e["is_login"], (raw, res_e))
                    self.assertIn("缺少有效 SESSDATA", res_e["summary"])

                    res_0 = app.parse_bili_nav_json(raw, empty_ck)
                    self.assertFalse(res_0["is_login"], (raw, res_0))

                # Valid login JSON (normal + annual VIP) & unauthenticated JSON
                vip_json = json.dumps({"code": 0, "data": {"isLogin": True, "uname": "测试号", "vipStatus": 1, "vipType": 2}})
                r_vip = app.parse_bili_nav_json(vip_json, valid_ck)
                self.assertTrue(r_vip["is_login"])
                self.assertIn("年度大会员", r_vip["summary"])

                norm_json = json.dumps({"code": 0, "data": {"isLogin": True, "uname": "普通号", "vipStatus": 0}})
                r_norm = app.parse_bili_nav_json(norm_json, valid_ck)
                self.assertTrue(r_norm["is_login"])
                self.assertIn("普通账号", r_norm["summary"])

                logout_json = json.dumps({"code": -101, "data": {"isLogin": False}})
                r_out = app.parse_bili_nav_json(logout_json, valid_ck)
                self.assertFalse(r_out["is_login"])
                self.assertIn("已失效", r_out["summary"])

    def test_k_menu_header_and_single_download_trigger_bg_sync_without_nameerror(self):
        with tempfile.TemporaryDirectory(prefix="vd-p13-menu-") as td:
            home = Path(td).resolve()
            with _isolated_linux_app(home) as app:
                state = dict(app.default_state(), DownloadDir=str(home / "dl"), AutoUpdate=False)
                future_exp = int(time.time()) + 86400 * 30
                ck = home / "bilibili_cookies.txt"
                self._write_cookie(ck, future_exp)

                for raw in ("", "<html>blocked</html>", "{not-json"):
                    app.ENV.bili_account = None
                    app.ENV._bg_result = {"bili_cf": ck, "bili_raw": raw}
                    app.ENV._bg_done.set()
                    buf = io.StringIO()
                    with patch("builtins.input", return_value="0"), contextlib.redirect_stdout(buf):
                        app.show_cookie_menu(state)
                    self.assertIsNotNone(app.ENV.bili_account)
                    self.assertTrue(app.ENV.bili_account["is_login"], (raw, app.ENV.bili_account))

                    # Also exercise show_header (main menu entry) and invoke_download (single entry)
                    app.ENV.bili_account = None
                    app.ENV._bg_result = {"bili_cf": ck, "bili_raw": raw}
                    app.ENV._bg_done.set()
                    with patch.object(app, "clear_screen"), contextlib.redirect_stdout(io.StringIO()):
                        app.show_header(state)
                    self.assertTrue(app.ENV.bili_account["is_login"])

                    app.ENV.bili_account = None
                    app.ENV._bg_result = {"bili_cf": ck, "bili_raw": raw}
                    app.ENV._bg_done.set()
                    with patch.object(app, "cprint"), patch.object(app, "get_system_proxy", return_value=""), \
                            patch.object(app, "find_tool", return_value=None), \
                            patch.object(app, "run_ytdlp_with_progress", return_value=1), \
                            patch("builtins.input", return_value="1"):
                        app.invoke_download("https://www.bilibili.com/video/BV1xx411c7mD/", state)
                    self.assertTrue(app.ENV.bili_account["is_login"])


class P1_1_LinuxMigrationCopyKeepTests(unittest.TestCase):
    def test_linux_copy_keep_retains_sources_and_detects_target_tamper(self):
        import family as fam_mod
        with tempfile.TemporaryDirectory(prefix="vd-p11-lin-") as td:
            home = Path(td).resolve()
            with _isolated_linux_app(home) as app:
                orig_priv = app._private_migration_store
                if os.name == "nt":
                    app._private_migration_store = lambda *_: None
                try:
                    # 1. Normal 4-member family on Linux: safe copy-keep (never deletes sources, never emits false 'cleaned')
                    base = home / "normal"
                    before = fam_mod.prepare_case(base, windows=False, case="complete")
                    old, new, logs, vault = [base / n for n in ("old", "new", "logs", "vault")]
                    plan = app.plan_download_migration(old, new)
                    ready = app.prepare_migration_directories(app.confirm_migration_snapshot(app.migration_snapshot(plan), approve=True))
                    task = app.migration_task(logs, vault, "begin", ticket=ready)
                    pub = app.migration_task(logs, vault, "commit-family", task=task, ticket=ready, group=0)
                    self.assertEqual(pub["status"], "committed")
                    cln = app.migration_task(logs, vault, "cleanup-family", task=task, ticket=ready, group=0)
                    self.assertEqual(cln["status"], "copied_sources_retained", cln)
                    self.assertEqual(cln["retained_parts"], [])
                    self.assertEqual(len(cln["retained_sources"]), 4)
                    # All 4 sources MUST still exist intact; all 4 targets exist with nlink=1 and zero .part
                    self.assertEqual(fam_mod.snapshot(old), before)
                    sub_new = new / "Bilibili" / "合集"
                    self.assertEqual(len(list(sub_new.glob("*.part"))), 0)
                    self.assertEqual(len(list(sub_new.iterdir())), 4)
                    # Fresh inspect-family confirms copied_sources_retained
                    insp = app.migration_task(logs, vault, "inspect-family", task=task, group=0)
                    self.assertEqual(insp["status"], "copied_sources_retained", insp)

                    # 2. Target tampered with SAME ID & SAME LENGTH right after .part removal -> MUST fail closed, never return cleaned/copied!
                    base2 = home / "tamper"
                    before2 = fam_mod.prepare_case(base2, windows=False, case="complete")
                    old2, new2, logs2, vault2 = [base2 / n for n in ("old", "new", "logs", "vault")]
                    plan2 = app.plan_download_migration(old2, new2)
                    ready2 = app.prepare_migration_directories(app.confirm_migration_snapshot(app.migration_snapshot(plan2), approve=True))
                    task2 = app.migration_task(logs2, vault2, "begin", ticket=ready2)
                    app.migration_task(logs2, vault2, "commit-family", task=task2, ticket=ready2, group=0)

                    orig_unlink = app._unlink_migration_verified
                    calls = [0]
                    target_mp4 = new2 / "Bilibili" / "合集" / fam_mod.MEDIA

                    def tamper_during_cleanup(*args, **kwargs):
                        calls[0] += 1
                        res = orig_unlink(*args, **kwargs)
                        if calls[0] == 4:
                            # Flip 1 byte in-place keeping EXACT same inode/ID and length!
                            with open(target_mp4, "r+b") as fh:
                                b0 = fh.read(1)
                                fh.seek(0)
                                fh.write(bytes([b0[0] ^ 0x21 or 0x21]))
                        return res

                    with patch.object(app, "_unlink_migration_verified", tamper_during_cleanup):
                        with self.assertRaises((ValueError, OSError)):
                            app.migration_task(logs2, vault2, "cleanup-family", task=task2, ticket=ready2, group=0)

                    # Sources MUST all survive untouched!
                    self.assertEqual(fam_mod.snapshot(old2), before2)
                    # Restart inspect-family MUST fail closed because target digest is tampered!
                    with self.assertRaises((ValueError, OSError)):
                        app.migration_task(logs2, vault2, "inspect-family", task=task2, group=0)

                    # 3. End-to-end change_download_dir when target becomes untrusted -> MUST NOT switch DownloadDir and MUST print error!
                    base3 = home / "menu_tamper"
                    fam_mod.prepare_case(base3, windows=False, case="complete")
                    old3, new3 = base3 / "old", base3 / "new"
                    state3 = dict(app.default_state(), DownloadDir=str(old3), AutoUpdate=False)
                    app.STATE_FILE = base3 / "launcher.json"
                    app.STATE_FILE.write_text(json.dumps(state3), encoding="utf-8")
                    target_mp4_3 = new3 / "Bilibili" / "合集" / fam_mod.MEDIA
                    calls3 = [0]

                    def tamper3(*args, **kwargs):
                        calls3[0] += 1
                        res = orig_unlink(*args, **kwargs)
                        if calls3[0] == 4:
                            with open(target_mp4_3, "r+b") as fh:
                                fh.seek(0)
                                fh.write(b"!")
                        return res

                    buf3 = io.StringIO()
                    with patch.object(app, "_unlink_migration_verified", tamper3), \
                            patch("builtins.input", side_effect=["2", "y"]), \
                            contextlib.redirect_stdout(buf3):
                        changed = app.change_download_dir(state3, str(new3), interactive=True)
                    self.assertFalse(changed, buf3.getvalue())
                    self.assertEqual(Path(state3["DownloadDir"]), old3)
                    self.assertIn("目标", buf3.getvalue())

                    # Replacing the final name before the first alias removal leaves a one-link
                    # .part, so cleanup returns early without the final target digest check.
                    base_swap = home / "menu_replaced"
                    before_swap = fam_mod.prepare_case(base_swap, windows=False, case="complete")
                    old_swap, new_swap = base_swap / "old", base_swap / "new"
                    target = new_swap / "Bilibili" / "合集" / fam_mod.MEDIA
                    rival = base_swap / "replacement.mp4"
                    rival.write_bytes(b"unrelated")
                    state_swap = dict(state3, DownloadDir=str(old_swap))
                    app.STATE_FILE = base_swap / "launcher.json"
                    config_before = json.dumps(state_swap).encode()
                    app.STATE_FILE.write_bytes(config_before)
                    app.DATA_DIR = base_swap / "data"

                    def replace_before_unlink(*args, **kwargs):
                        if rival.exists():
                            os.replace(rival, target)
                        return orig_unlink(*args, **kwargs)

                    output = io.StringIO()
                    with patch.object(app, "_unlink_migration_verified", replace_before_unlink), \
                            patch("builtins.input", side_effect=["2", "y"]), contextlib.redirect_stdout(output):
                        changed = app.change_download_dir(state_swap, str(new_swap), interactive=True)
                    self.assertEqual(target.read_bytes(), b"unrelated")
                    self.assertEqual(fam_mod.snapshot(old_swap), before_swap)
                    part, = target.parent.glob("*.part")
                    self.assertEqual(part.read_bytes(), (old_swap / target.relative_to(new_swap)).read_bytes())
                    logs_swap = app.DATA_DIR / "migration" / "logs"
                    self.assertEqual(len(list(logs_swap.glob("*.cleanup"))), 1)
                    self.assertFalse(list(logs_swap.glob("*.copied")) + list(logs_swap.glob("*.cleaned")))
                    self.assertFalse(changed, output.getvalue())
                    self.assertEqual(Path(state_swap["DownloadDir"]), old_swap)
                    self.assertEqual(app.STATE_FILE.read_bytes(), config_before)
                    self.assertIn("目标文件未完成复核", output.getvalue())
                    self.assertIn("失败 1 组", output.getvalue())
                    self.assertNotRegex(output.getvalue(), "已改为|已安全复制|全部 1 组已写入目标")

                    # 4. Backward compatibility: legacy .cleaned journal is still authenticated & inspected (and fails closed if target tampered!)
                    base4 = home / "legacy_cleaned"
                    fam_mod.prepare_case(base4, windows=False, case="complete")
                    old4, new4, logs4, vault4 = [base4 / n for n in ("old", "new", "logs", "vault")]
                    plan4 = app.plan_download_migration(old4, new4)
                    ready4 = app.prepare_migration_directories(app.confirm_migration_snapshot(app.migration_snapshot(plan4), approve=True))
                    task4 = app.migration_task(logs4, vault4, "begin", ticket=ready4)
                    app.migration_task(logs4, vault4, "commit-family", task=task4, ticket=ready4, group=0)
                    app.migration_task(logs4, vault4, "cleanup-family", task=task4, ticket=ready4, group=0)
                    # Convert .copied -> legacy .cleaned + remove sources to simulate pre-P1-1 completed log
                    import hmac as _hmac
                    key4 = (vault4 / f"{task4}.key").read_bytes()
                    cln_raw = (logs4 / f"{task4}.0.cleanup").read_bytes().split(b"\n", 1)[1]
                    cln_sig = _hmac.new(key4, cln_raw, hashlib.sha256).hexdigest().encode("ascii")
                    done_body = f"VDJ2|{task4}.0|cleaned|".encode("ascii") + cln_sig
                    done_sig = _hmac.new(key4, done_body, hashlib.sha256).hexdigest().encode("ascii")
                    (logs4 / f"{task4}.0.copied").unlink()
                    cleaned_file = logs4 / f"{task4}.0.cleaned"
                    cleaned_file.write_bytes(done_sig + b"\n" + done_body)
                    if os.name == "posix":
                        os.chmod(cleaned_file, 0o600)
                    for m in plan4.families[0].files:
                        (old4 / m.source).unlink()
                    insp4 = app.migration_task(logs4, vault4, "inspect-family", task=task4, group=0)
                    self.assertEqual(insp4["status"], "cleaned", insp4)
                    self.assertEqual((old4 / "personal.doc").read_bytes(), b"keep-personal")
                finally:
                    app._private_migration_store = orig_priv


@unittest.skipUnless(os.name == "nt", "Windows PowerShell 5.1 only")
class P1_1_WindowsMigrationTargetLockTests(unittest.TestCase):
    def test_win_target_tamper_move_swap_and_menu_untrusted_handling(self):
        ps = r"""
$ErrorActionPreference = 'Stop'
$root = $env:VD_TEST_ROOT
$tmp = Join-Path ([IO.Path]::GetTempPath()) ('vd-p11-win-' + [guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($tmp)
$oldTemp = $env:TEMP; $oldLocal = $env:LOCALAPPDATA
$env:TEMP = $tmp; $env:LOCALAPPDATA = $tmp
try {
    $BaseDir = $tmp
    $DefaultDownloadDir = Join-Path $tmp 'Downloads'
    $StateFile = Join-Path $tmp 'launcher.json'
    $utf8NoBom = [Text.UTF8Encoding]::new($false)

    $ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $root 'downloader.ps1'), [ref]$null, [ref]$null)
    foreach ($fn in $ast.EndBlock.Statements) {
        if ($fn -is [Management.Automation.Language.FunctionDefinitionAst]) {
            . ([scriptblock]::Create($fn.Extent.Text))
        }
    }

    function New-TestFamily([string]$dirName) {
        $b = Join-Path $tmp $dirName
        $old = Join-Path $b 'old'
        $new = Join-Path $b 'new'
        $logs = Join-Path $b 'logs'
        $vault = Join-Path $b 'vault'
        $subOld = Join-Path $old 'Bilibili\合集'
        foreach ($d in $subOld, $logs, $vault) { [void][IO.Directory]::CreateDirectory($d) }
        $stem = '整组测试 [BV1khCRzQE3E]'
        $url = 'https://www.bilibili.com/video/BV1khCRzQE3E/'
        $mp4Bytes = [byte[]](0..8191 | ForEach-Object { [byte](($_ * 37 + 11) % 251) })
        [IO.File]::WriteAllBytes((Join-Path $subOld "$stem.mp4"), $mp4Bytes)
        [IO.File]::WriteAllText((Join-Path $subOld "$stem.zh-Hans.srt"), "1`r`n00:00:01,000 --> 00:00:02,000`r`nhello`r`n", $utf8NoBom)
        [IO.File]::WriteAllText((Join-Path $subOld "$stem.danmaku.xml"), '<i><d p="0">hi</d></i>', $utf8NoBom)
        [IO.File]::WriteAllText((Join-Path $subOld "$stem.url"), "[InternetShortcut]`r`nURL=$url`r`n", $utf8NoBom)
        [IO.File]::WriteAllText((Join-Path $old 'personal.doc'), 'keep-personal', $utf8NoBom)
        return [pscustomobject]@{ Base=$b; Old=$old; New=$new; Logs=$logs; Vault=$vault; SubOld=$subOld; SubNew=(Join-Path $new 'Bilibili\合集'); Stem=$stem; Mp4Bytes=$mp4Bytes }
    }

    # --- Case 1: Target tamper injection (1-byte in-place overwrite, same ID & length) during source cleanup ---
    # With whole-family pinned FILE_SHARE_READ target locks, external write MUST fail with sharing violation,
    # target bytes stay 100% intact, and cleanup succeeds safely without losing data!
    $c1 = New-TestFamily 'c1_tamper'
    $plan1 = New-DownloadMigrationPlan $c1.Old $c1.New
    $ready1 = Initialize-MigrationDirectories (Confirm-MigrationSnapshot (New-MigrationSnapshot $plan1) -Approve)
    $task1 = Invoke-MigrationTask $c1.Logs $c1.Vault 'begin' -Ticket $ready1
    [void](Invoke-MigrationTask $c1.Logs $c1.Vault 'commit-family' -Task $task1 -Ticket $ready1 -Group 0)

    $origRemove = (Get-Item Function:\Remove-MigrationVerifiedFile).ScriptBlock
    $script:tamperBlocked = $false
    $script:moveBlocked = $false
    $script:targetMp4 = Join-Path $c1.SubNew "$($c1.Stem).mp4"
    $script:movedTarget = Join-Path $c1.SubNew 'moved_away.mp4'
    $script:removeCount = 0
    function Remove-MigrationVerifiedFile([string]$path, [string]$expectedId, [long]$size, [long]$ticks, [uint32]$links, [string]$expectedDigest = '') {
        $script:removeCount++
        if ($script:removeCount -eq 5) {
            # Attempt real in-place 1-byte tamper on target MP4 (Astra P1-1 exact counterexample!)
            try {
                $fs = [IO.File]::Open($script:targetMp4, [IO.FileMode]::Open, [IO.FileAccess]::ReadWrite, [IO.FileShare]::ReadWrite)
                try { $fs.WriteByte(0x21) } finally { $fs.Dispose() }
                throw 'EXTERNAL_WRITE_SUCCEEDED'
            } catch [IO.IOException] {
                $script:tamperBlocked = $true
            }
            # Attempt real rename/move of target MP4 during source cleanup!
            try {
                [IO.File]::Move($script:targetMp4, $script:movedTarget)
                throw 'EXTERNAL_MOVE_SUCCEEDED'
            } catch [IO.IOException] {
                $script:moveBlocked = $true
            }
        }
        & $origRemove $path $expectedId $size $ticks $links $expectedDigest
    }
    $cln1 = Invoke-MigrationTask $c1.Logs $c1.Vault 'cleanup-family' -Task $task1 -Ticket $ready1 -Group 0
    Set-Item Function:\Remove-MigrationVerifiedFile -Value $origRemove
    if (-not $script:tamperBlocked) { throw 'P1-1 fail: external write to target MP4 was NOT blocked during cleanup!' }
    if (-not $script:moveBlocked) { throw 'P1-1 fail: external move of target MP4 was NOT blocked during cleanup!' }
    if ($cln1.Status -cne 'cleaned') { throw "Expected cleaned after blocked tamper/move, got $($cln1.Status)" }
    $actualBytes = [IO.File]::ReadAllBytes($script:targetMp4)
    if ([Convert]::ToBase64String($actualBytes) -cne [Convert]::ToBase64String($c1.Mp4Bytes)) { throw 'Target MP4 bytes corrupted!' }
    $insp1 = Invoke-MigrationTask $c1.Logs $c1.Vault 'inspect-family' -Task $task1 -Group 0
    if ($insp1.Status -cne 'cleaned') { throw "Restart inspect-family expected cleaned, got $($insp1.Status)" }

    # --- Case 2: Source name swapped right before source unlink -> MUST reject swap, retain swapped file, return cleanup_incomplete ---
    $c2 = New-TestFamily 'c2_swap'
    $plan2 = New-DownloadMigrationPlan $c2.Old $c2.New
    $ready2 = Initialize-MigrationDirectories (Confirm-MigrationSnapshot (New-MigrationSnapshot $plan2) -Approve)
    $task2 = Invoke-MigrationTask $c2.Logs $c2.Vault 'begin' -Ticket $ready2
    [void](Invoke-MigrationTask $c2.Logs $c2.Vault 'commit-family' -Task $task2 -Ticket $ready2 -Group 0)
    $script:swapCount = 0
    $script:didSwap = $false
    $script:srcMp4 = Join-Path $c2.SubOld "$($c2.Stem).mp4"
    $script:altPath = Join-Path $c2.Base 'moved_orig.mp4'
    function Remove-MigrationVerifiedFile([string]$path, [string]$expectedId, [long]$size, [long]$ticks, [uint32]$links, [string]$expectedDigest = '') {
        $script:swapCount++
        if ($script:swapCount -ge 5 -and -not $script:didSwap -and $path -ieq $script:srcMp4) {
            $script:didSwap = $true
            [IO.File]::Move($script:srcMp4, $script:altPath)
            [IO.File]::WriteAllText($script:srcMp4, 'BRAND_NEW_USER_FILE', $utf8NoBom)
        }
        & $origRemove $path $expectedId $size $ticks $links $expectedDigest
    }
    $cln2 = Invoke-MigrationTask $c2.Logs $c2.Vault 'cleanup-family' -Task $task2 -Ticket $ready2 -Group 0
    Set-Item Function:\Remove-MigrationVerifiedFile -Value $origRemove
    if (-not $script:didSwap) { throw 'Test setup error: swap hook never fired!' }
    if ($cln2.Status -cne 'cleanup_incomplete') { throw "P1-1 swap fail: expected cleanup_incomplete, got $($cln2.Status)" }
    if ([IO.File]::ReadAllText($script:srcMp4, $utf8NoBom) -cne 'BRAND_NEW_USER_FILE') { throw 'Swapped user file was deleted!' }
    $insp2 = Invoke-MigrationTask $c2.Logs $c2.Vault 'inspect-family' -Task $task2 -Group 0
    if ($insp2.Status -cne 'cleanup_incomplete') { throw "Restart inspect-family expected cleanup_incomplete, got $($insp2.Status)" }

    # --- Case 3: Target tampered BEFORE Phase B lock (between .part unlink & Phase B) -> cleanup-family MUST throw,
    #             all sources survive, Invoke-ConfirmedDownloadMigration counts Failed=1 (NOT Incomplete),
    #             and Set-DownloadDirectoryWithMigration MUST NOT switch DownloadDir and MUST surface error! ---
    $c3 = New-TestFamily 'c3_untrusted'
    $state3 = Load-LauncherState
    $state3.DownloadDir = $c3.Old
    Save-LauncherState $state3
    $script:c3TargetMp4 = Join-Path $c3.SubNew "$($c3.Stem).mp4"
    $script:c3RemoveCnt = 0
    function Remove-MigrationVerifiedFile([string]$path, [string]$expectedId, [long]$size, [long]$ticks, [uint32]$links, [string]$expectedDigest = '') {
        $script:c3RemoveCnt++
        & $origRemove $path $expectedId $size $ticks $links $expectedDigest
        if ($script:c3RemoveCnt -eq 4) {
            # Tamper target right after the 4th .part unlink (before Phase B opens locks)
            $fs = [IO.File]::Open($script:c3TargetMp4, [IO.FileMode]::Open, [IO.FileAccess]::ReadWrite, [IO.FileShare]::ReadWrite)
            try { $fs.WriteByte(0x21) } finally { $fs.Dispose() }
        }
    }
    $script:answers = [Collections.Generic.Queue[string]]::new()
    $script:answers.Enqueue('2'); $script:answers.Enqueue('y')
    function Read-Host { param($Prompt) return $script:answers.Dequeue() }
    $script:logsOut = [Collections.Generic.List[string]]::new()
    function Write-Host { param($Object, $ForegroundColor) $script:logsOut.Add([string]$Object) }

    $changed3 = Set-DownloadDirectoryWithMigration $state3 $c3.New $true
    Set-Item Function:\Remove-MigrationVerifiedFile -Value $origRemove
    if ($changed3) { throw 'P1-1 menu fail: DownloadDir switched even though target became untrusted!' }
    if ($state3.DownloadDir -ine $c3.Old) { throw "State DownloadDir mutated to $($state3.DownloadDir)" }
    if (-not (Test-Path -LiteralPath (Join-Path $c3.SubOld "$($c3.Stem).mp4"))) { throw 'Source MP4 lost when target untrusted!' }
    $joinedLog = $script:logsOut -join "`n"
    if ($joinedLog -notmatch '目标') { throw "Untrusted target error hidden from menu output: $joinedLog" }

    # Same menu path, but replace the final name BEFORE the first .part removal.
    # Also guard the distinct case where only source cleanup is blocked after verification.
    foreach ($mode in 'replace_target','source_busy') {
        $case = New-TestFamily $mode
        $env:LOCALAPPDATA = $case.Base
        $state = Load-LauncherState
        $state.DownloadDir = $case.Old
        Save-LauncherState $state
        $configBefore = [IO.File]::ReadAllText($StateFile)
        $script:target = Join-Path $case.SubNew "$($case.Stem).mp4"
        $script:original = Join-Path $case.SubOld "$($case.Stem).mp4"
        $script:rival = Join-Path $case.Base 'replacement.mp4'
        $script:testMode = $mode
        $before = @{}
        foreach ($file in [IO.Directory]::GetFiles($case.SubOld)) {
            $before[$file] = [Convert]::ToBase64String([IO.File]::ReadAllBytes($file))
        }
        [IO.File]::WriteAllText($script:rival,'unrelated',$utf8NoBom)
        function Remove-MigrationVerifiedFile([string]$path, [string]$expectedId, [long]$size, [long]$ticks, [uint32]$links, [string]$expectedDigest = '') {
            if ($script:testMode -eq 'replace_target' -and [IO.File]::Exists($script:rival)) {
                [IO.File]::Replace($script:rival,$script:target,[NullString]::Value)
            }
            if ($script:testMode -eq 'source_busy' -and $path -eq $script:original) { throw 'simulated busy source' }
            & $origRemove $path $expectedId $size $ticks $links $expectedDigest
        }
        $script:logsOut.Clear()
        $script:answers.Enqueue('2'); $script:answers.Enqueue('y')
        $changed = Set-DownloadDirectoryWithMigration $state $case.New $true
        Set-Item Function:\Remove-MigrationVerifiedFile -Value $origRemove
        $msg = $script:logsOut -join [Environment]::NewLine
        $logDir = (Get-MigrationPrivateDirs).Logs
        if ([IO.Directory]::GetFiles($logDir,'*.cleanup').Length -ne 1 -or
            [IO.Directory]::GetFiles($logDir,'*.cleaned').Length -ne 0) { throw 'Unexpected cleanup receipts' }
        if ($mode -eq 'source_busy') {
            if (!$changed -or (Load-LauncherState).DownloadDir -ne $case.New -or $msg -notmatch '人工核对') { throw $msg }
            foreach ($file in $script:target,$script:original) {
                if ([Convert]::ToBase64String([IO.File]::ReadAllBytes($file)) -cne $before[$script:original]) { throw 'Source or target changed' }
            }
            continue
        }
        if ([IO.File]::ReadAllText($script:target) -cne 'unrelated') { throw 'Replacement lost' }
        foreach ($file in $before.Keys) {
            if ([Convert]::ToBase64String([IO.File]::ReadAllBytes($file)) -cne $before[$file]) { throw 'Source changed' }
        }
        $parts = [IO.Directory]::GetFiles($case.SubNew,'*.part')
        if ($parts.Length -ne 1 -or [Convert]::ToBase64String([IO.File]::ReadAllBytes($parts[0])) -cne $before[$script:original]) { throw 'Part lost' }
        if ($changed -or $state.DownloadDir -ne $case.Old -or [IO.File]::ReadAllText($StateFile) -cne $configBefore) { throw "Wrong directory change: $msg" }
        if ($msg -notmatch '目标文件未完成复核' -or $msg -notmatch '失败 1 组' -or $msg -match '已改为|已迁移|全部 1 组已写入目标') { throw $msg }
    }
    Write-Output 'PASS_P1_1_WINDOWS'
} finally {
    $env:TEMP = $oldTemp; $env:LOCALAPPDATA = $oldLocal
    if ([IO.Directory]::Exists($tmp)) { [IO.Directory]::Delete($tmp, $true) }
}
"""
        env = dict(os.environ, VD_TEST_ROOT=str(ROOT))
        r = subprocess.run(
            ["powershell.exe", "-NoProfile", "-ExecutionPolicy", "Bypass", "-Command", ps],
            env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=90,
        )
        self.assertEqual(r.returncode, 0, r.stdout)
        self.assertIn("PASS_P1_1_WINDOWS", r.stdout)


@unittest.skipUnless(os.name == "nt", "Windows WPF PowerShell 5.1 only")
class P1_2_WpfRecoveryFilesTests(unittest.TestCase):
    def test_wpf_recovery_protected_across_retry_remove_and_real_buttons(self):
        ps = r"""
$ErrorActionPreference = 'Stop'
$root = $env:VD_TEST_ROOT
$tmp = Join-Path ([IO.Path]::GetTempPath()) ('vd-p12-win-' + [guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($tmp)
$oldTemp = $env:TEMP
$env:TEMP = $tmp
try {
    Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase
    $BaseDir = $tmp
    $DefaultDownloadDir = Join-Path $tmp 'Downloads'
    $YtDlpExe = Join-Path $tmp 'yt-dlp.exe'
    $FfmpegExe = Join-Path $tmp 'ffmpeg.exe'
    $FfprobeExe = Join-Path $tmp 'ffprobe.exe'
    $Aria2Exe = Join-Path $tmp 'aria2c.exe'
    [IO.File]::WriteAllText($YtDlpExe, 'stub')
    $utf8NoBom = [Text.UTF8Encoding]::new($false)
    $sessionCookies = [Collections.Generic.HashSet[string]]::new()
    $script:RecoveryFiles = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)

    $ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $root 'gui_downloader.ps1'), [ref]$null, [ref]$null)
    $want = @(
        'Get-SystemProxyAddress','Test-WebUrl','Detect-Site','Get-SiteFolderName','Get-EffectiveDownloadDir',
        'Resolve-CookieFile','New-YtDlpCoreArgs','Build-YtDlpBaseArgs','Get-CanonicalVideoKey','Test-HostFile',
        'Normalize-IncomingJob','New-DownloadTask','Start-TaskDownloadProcess','Pump-TaskQueue',
        'Reset-TaskForRetry','Remove-WaitingTaskById','Retry-TaskById',
        'Save-RawDirectEntryWithoutBurn','Has-RunningOrWaitingTasks','Render-QueuePanel'
    )
    foreach ($fn in $ast.EndBlock.Statements) {
        if ($fn -is [Management.Automation.Language.FunctionDefinitionAst] -and $fn.Name -in $want) {
            . ([scriptblock]::Create($fn.Extent.Text))
        }
    }
    function Get-SystemProxyAddress { return '' }
    function Stop-ProcessTree($p) {}
    function Sync-ActiveProgressUi($task, [bool]$flushQueueNow = $false) {}
    function Show-CompletionSummary {}
    function Refresh-LayoutVisibility { Render-QueuePanel }
    function Start-HiddenProcess([string]$exePath, [string[]]$argList, [string]$workDir, [string]$stdoutFile, [string]$stderrFile) {
        return [pscustomobject]@{ HasExited = $false; Id = 99999 }
    }

    # Build a minimal real WPF Window with the real QueueItemsHost & resource brushes used by Render-QueuePanel
    $xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Width="520" Height="360" WindowStyle="None" ShowInTaskbar="False" Left="-32000" Top="-32000">
  <Window.Resources>
    <SolidColorBrush x:Key="CardBg" Color="#FFFFFF"/>
    <SolidColorBrush x:Key="SurfaceBorder" Color="#ECEFF1"/>
    <SolidColorBrush x:Key="TextPrimary" Color="#1F1F1F"/>
    <SolidColorBrush x:Key="TextSecondary" Color="#5F6368"/>
    <SolidColorBrush x:Key="ChipOkFg" Color="#137333"/>
    <SolidColorBrush x:Key="DangerFg" Color="#C5221F"/>
    <SolidColorBrush x:Key="ProgTrackBg" Color="#D3E3FD"/>
    <SolidColorBrush x:Key="ProgFillBg" Color="#1A73E8"/>
    <Style x:Key="MiniActionBtn" TargetType="Button"/>
    <Style x:Key="MiniDangerBtn" TargetType="Button"/>
  </Window.Resources>
  <Border x:Name="QueueCard">
    <StackPanel>
      <TextBlock x:Name="QueueSummaryText"/>
      <Button x:Name="ClearDoneQueueBtn"/>
      <StackPanel x:Name="QueueItemsHost"/>
    </StackPanel>
  </Border>
</Window>
'@
    $win = [Windows.Markup.XamlReader]::Load([Xml.XmlNodeReader]::new([xml]$xaml))
    $script:App = @{
        Win = $win
        Cfg = [pscustomobject]@{ Proxy=''; DownloadDir=$DefaultDownloadDir; CookieMode='file'; CookieBrowser='firefox'; SiteSubfolder=$true; SaveUrlShortcut=$false; UseAria2=$false }
        RootWorkDir = Join-Path $tmp 'work'
        Tasks = [Collections.Generic.List[object]]::new()
        ActiveTask = $null
        ActiveProc = $null
        TaskSeq = 0
        HasPendingDraft = $false
        QueueUiDirty = $true
        LastQueueRedraw = [DateTime]::MinValue
        CloseTimer = $null
        AutoCloseRow = [pscustomobject]@{ Visibility = 'Collapsed' }
        QueueCard = $win.FindName('QueueCard')
        QueueSummaryText = $win.FindName('QueueSummaryText')
        ClearDoneQueueBtn = $win.FindName('ClearDoneQueueBtn')
        QueueItemsHost = $win.FindName('QueueItemsHost')
    }
    [void][IO.Directory]::CreateDirectory($script:App.RootWorkDir)

    $ck1 = Join-Path $tmp 'vd_cookie_aaaa1111bbbb.txt'
    $ck2 = Join-Path $tmp 'vd_cookie_cccc2222dddd.txt'
    [IO.File]::WriteAllText($ck1, 'session-secret-1', $utf8NoBom)
    [IO.File]::WriteAllText($ck2, 'session-secret-2', $utf8NoBom)

    $plan = [pscustomobject]@{ SelMode='best_mp4'; IsAudioOnly=$false; IsVideoOnly=$false; CustomVid=$null; CustomAud=$null; WantSub=$false; DirectBurn=$true; UseNoPlaylist=$true; PlaylistSpec='' }
    $jRun = Normalize-IncomingJob @{ url = 'https://vimeo.com/1001'; title = 'RunningTask'; mode = 'best_mp4' }
    $jErr = Normalize-IncomingJob @{ url = 'https://vimeo.com/1002'; title = 'ProtectedRawTask'; mode = 'best_mp4'; tempCookieFile = $ck1 }
    $jNorm = Normalize-IncomingJob @{ url = 'https://vimeo.com/1003'; title = 'UnprotectedTask'; mode = 'best_mp4'; tempCookieFile = $ck2 }

    $tRun = New-DownloadTask $jRun $plan
    $tRun.Status = 'downloading'
    $script:App.ActiveTask = $tRun
    $tErr = New-DownloadTask $jErr $plan
    $tNorm = New-DownloadTask $jNorm $plan
    $script:App.Tasks.Add($tRun); $script:App.Tasks.Add($tErr); $script:App.Tasks.Add($tNorm)

    # Simulate offline EffDir + synthetic raw stream + log inside $tErr.WorkDir -> Save-RawDirectEntryWithoutBurn -StreamsOnly
    $rawContent = 'PRECIOUS_RAW_VIDEO_STREAM_BYTES_1234567890'
    $rawVid = Join-Path $tErr.WorkDir 'raw_1002_137.mp4'
    [IO.File]::WriteAllText($rawVid, $rawContent, $utf8NoBom)
    [IO.File]::WriteAllText($tErr.DlLogOut, 'some temp log', $utf8NoBom)
    $tErr.EffDir = Join-Path $tmp 'offline_missing_dir'
    $entry = [pscustomobject]@{ IsDirectRaw = $true; FilePath = $rawVid; RawAudioPath = ''; FinalBase = 'Protected'; SourceUrl = $tErr.Url }
    Save-RawDirectEntryWithoutBurn $tErr $entry -StreamsOnly
    if ($tErr.Status -cne 'error' -or -not $script:RecoveryFiles.Contains($rawVid)) {
        throw "Setup fail: raw stream not protected! status=$($tErr.Status)"
    }
    $origWorkDir = $tErr.WorkDir
    $origCookie = $tErr.TempCookieFile

    # Render REAL WPF QueueItemsHost and click the REAL '重试' button for $tErr (while $tRun is still downloading!)
    Render-QueuePanel
    function Find-QueueButton([int]$tid, [string]$expectedLabel) {
        foreach ($row in $script:App.QueueItemsHost.Children) {
            $sp = $row.Child
            $grid = $sp.Children[0]
            foreach ($ch in $grid.Children) {
                if ($ch -is [Windows.Controls.Button] -and [int]$ch.Tag -eq $tid) {
                    if ([string]$ch.Content -cne $expectedLabel) { throw "Expected button [$expectedLabel] for task $tid, got [$($ch.Content)]" }
                    return $ch
                }
            }
        }
        throw "Button [$expectedLabel] not found for task $tid"
    }

    $retryBtn = Find-QueueButton $tErr.Id '重试'
    $retryBtn.RaiseEvent([Windows.RoutedEventArgs]::new([Windows.Controls.Primitives.ButtonBase]::ClickEvent))

    # After Retry: $tErr must be 'waiting' in a FRESH WorkDir so retry cannot overwrite same-name $rawVid;
    # old protected $rawVid MUST still exist intact, while old session cookie & log in $origWorkDir are cleaned!
    if ($tErr.Status -cne 'waiting') { throw "Retry button did not move task to waiting: $($tErr.Status)" }
    if ($tErr.WorkDir -ieq $origWorkDir) { throw 'P1-2 fail: Retry reused protected WorkDir (risk of same-name raw overwrite)!' }
    if ([IO.File]::ReadAllText($rawVid, $utf8NoBom) -cne $rawContent) { throw 'P1-2 fail: protected raw stream modified/lost on Retry!' }
    if (Test-Path -LiteralPath $origCookie) { throw 'P1-2 fail: old session cookie not cleaned from protected WorkDir!' }
    if (Test-Path -LiteralPath (Join-Path $origWorkDir 'dl.out')) { throw 'P1-2 fail: old log not cleaned from protected WorkDir!' }

    # Click the REAL '移除' button for $tErr (now waiting) -> protected $rawVid MUST SURVIVE!
    $retryWorkDir = $tErr.WorkDir
    $removeErrBtn = Find-QueueButton $tErr.Id '移除'
    $removeErrBtn.RaiseEvent([Windows.RoutedEventArgs]::new([Windows.Controls.Primitives.ButtonBase]::ClickEvent))
    if (-not (Test-Path -LiteralPath $rawVid) -or [IO.File]::ReadAllText($rawVid, $utf8NoBom) -cne $rawContent) {
        throw 'P1-2 fail: Remove button deleted RecoveryFiles-protected raw stream!'
    }
    if (Test-Path -LiteralPath $retryWorkDir) { throw 'P1-2 fail: fresh unprotected retry WorkDir not cleaned on Remove!' }
    if ($script:App.ActiveTask.Id -ne $tRun.Id -or $tRun.Status -cne 'downloading') { throw 'Running task affected!' }

    # Also test normal UNPROTECTED waiting task removal via REAL '移除' button -> its WorkDir MUST still be deleted!
    $normDir = $tNorm.WorkDir
    if (-not (Test-Path -LiteralPath $normDir)) { throw 'Missing unprotected task WorkDir' }
    $removeNormBtn = Find-QueueButton $tNorm.Id '移除'
    $removeNormBtn.RaiseEvent([Windows.RoutedEventArgs]::new([Windows.Controls.Primitives.ButtonBase]::ClickEvent))
    if (Test-Path -LiteralPath $normDir) { throw 'Unprotected waiting task WorkDir should still be removed!' }

    # Direct safeguard check: if a protected file ever lives directly inside a waiting task's WorkDir, Clear-TaskWorkDirSafely keeps it!
    $tDirect = New-DownloadTask (Normalize-IncomingJob @{ url = 'https://vimeo.com/1004'; title = 'Direct'; mode = 'best_mp4'; tempCookieFile = $ck2 }) $plan
    $script:App.Tasks.Add($tDirect)
    $rawDirect = Join-Path $tDirect.WorkDir 'raw_direct.mp4'
    [IO.File]::WriteAllText($rawDirect, $rawContent, $utf8NoBom)
    [IO.File]::WriteAllText($tDirect.DlLogOut, 'temp log', $utf8NoBom)
    [void]$script:RecoveryFiles.Add($rawDirect)
    Remove-WaitingTaskById $tDirect.Id
    if (-not (Test-Path -LiteralPath $rawDirect) -or [IO.File]::ReadAllText($rawDirect, $utf8NoBom) -cne $rawContent) {
        throw 'P1-2 fail: direct RecoveryFiles member deleted by Remove-WaitingTaskById!'
    }
    if (Test-Path -LiteralPath $tDirect.TempCookieFile) { throw 'P1-2 fail: session cookie survived Remove-WaitingTaskById!' }
    if (Test-Path -LiteralPath $tDirect.DlLogOut) { throw 'P1-2 fail: log survived Remove-WaitingTaskById!' }

    Write-Output 'PASS_P1_2_WPF_RECOVERY'
} finally {
    $env:TEMP = $oldTemp
    if ([IO.Directory]::Exists($tmp)) { [IO.Directory]::Delete($tmp, $true) }
}
"""
        env = dict(os.environ, VD_TEST_ROOT=str(ROOT))
        r = subprocess.run(
            ["powershell.exe", "-STA", "-NoProfile", "-ExecutionPolicy", "Bypass", "-Command", ps],
            env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=60,
        )
        self.assertEqual(r.returncode, 0, r.stdout)
        self.assertIn("PASS_P1_2_WPF_RECOVERY", r.stdout)


if __name__ == "__main__":
    unittest.main(verbosity=2)
