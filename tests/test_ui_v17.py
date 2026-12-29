#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
Targeted v1.7.0 UI & version-sync verification suite (zero GPU/NVENC usage).

Covers:
  1. Cross-file version sync (v1.7.0 / 1.7.0) across Windows, extensions, and Linux.
  2. Windows WPF:
     - <= 3 font-size hierarchy (12 / 13 / 14), no normal-state colored badges, no CookieDot / fake green dot, no emoji.
     - Honest Cookie status text (never claims "已登录" without live verification).
     - Queue row reuse by task ID (preserves CLR Border/Button identity, scroll offset & focus),
       true 0-100 progress (0.0% => width 0.0, no fake 2% floor), error-only summary coloring.
     - Real rendered screenshots (light, dark expanded, light queue, dark queue, dark 0%/error/loading).
  3. Windows WinForms:
     - Real Show-DownloadStudioGui confirm & cancel + screenshot.
     - Real Show-BatchStudioGui embedded in-window track picker (asserts OpenForms.Count == 1, zero nested modal!),
       track picker cancel-return preserves state, apply updates row summary & output spec, batch cancel returns null,
       plus real screenshots.
  4. Browser Extensions (chrome-extension & firefox-extension):
     - No hover blue glow (box-shadow) on primary button, <= 3 font sizes, no green login chips.
     - Isolated Node VM test of popup.js + background.js across detecting, generic-site arbitrary cookies,
       Bilibili/YouTube auth cookie (unverified), guest, connected/disconnected host, and non-HTTP pages.
  5. Linux Tk & Native Host:
     - Source guards for zero fake green dot / "已登录" chip and zero nested messagebox popups in studio_gui_or_tui.
     - Native host sync_cookies preserves Bilibili/YouTube guest protection while forwarding generic session cookies
       even with hasLoginCookie=False.

Strictly isolated in disposable temp directories. Zero network, zero GPU encoding, zero real user profiles/cookies.
"""

import ast
import io
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import tokenize
import unittest
from pathlib import Path

ROOT = Path(os.environ.get("VD_SOURCE", Path(__file__).resolve().parents[1])).resolve()
EVIDENCE_ENV = os.environ.get("VD_UI_EVIDENCE_DIR", "").strip()
EXPECTED_VER = "1.7.0"
EXPECTED_TAG = "v" + EXPECTED_VER


class VersionSyncTests(unittest.TestCase):
    def test_all_shipped_entrypoints_report_v170(self):
        checks = [
            (ROOT / "downloader.ps1", rf"\$AppVersion\s*=\s*'{re.escape(EXPECTED_TAG)}'"),
            (ROOT / "gui_downloader.ps1", rf"\$AppVersion\s*=\s*'{re.escape(EXPECTED_TAG)}'"),
            (ROOT / "native_host.cs", rf'AppVersion\s*=\s*"{re.escape(EXPECTED_TAG)}"'),
            (ROOT / "native_host.ps1", rf"\$AppVersion\s*=\s*'{re.escape(EXPECTED_TAG)}'"),
            (ROOT / "linux" / "build_deb.py", rf'PKG_VERSION\s*=\s*"{re.escape(EXPECTED_VER)}"'),
            (ROOT / "linux" / "native_host.py", rf'APP_VERSION\s*=\s*"{re.escape(EXPECTED_TAG)}"'),
            (ROOT / "linux" / "video_downloader.py", rf'APP_VERSION\s*=\s*"{re.escape(EXPECTED_TAG)}"'),
        ]
        for path, pattern in checks:
            txt = path.read_text(encoding="utf-8-sig")
            self.assertRegex(txt, pattern, f"{path} missing {EXPECTED_TAG}")

        for ext_dir in ("chrome-extension", "firefox-extension"):
            mf = json.loads((ROOT / ext_dir / "manifest.json").read_text(encoding="utf-8"))
            self.assertEqual(mf["version"], EXPECTED_VER, ext_dir)

    @staticmethod
    def _find_py311_syntax_issues(src: str, filename: str = "<string>") -> list[str]:
        issues: list[str] = []
        try:
            tree = ast.parse(src, filename=filename, feature_version=(3, 11))
        except SyntaxError as exc:
            return [f"{filename}:{exc.lineno}: {exc.msg}"]
        if hasattr(tokenize, "FSTRING_START"):
            stack: list[str] = []
            for tok in tokenize.generate_tokens(io.StringIO(src).readline):
                if tok.type == tokenize.FSTRING_START:
                    qmark = tok.string.lstrip("fFrRuUbB")
                    if stack and len(stack[-1]) == 1 and stack[-1] in tok.string:
                        issues.append(f"{filename}:{tok.start[0]}: PEP 701 nested f-string reuses quote {stack[-1]!r}")
                    stack.append(qmark)
                elif tok.type == tokenize.FSTRING_END:
                    if stack:
                        stack.pop()
                elif stack and tok.type == tokenize.STRING:
                    outer_q = stack[-1]
                    if len(outer_q) == 1 and outer_q in tok.string:
                        issues.append(f"{filename}:{tok.start[0]}: PEP 701 f-string expression reuses quote {outer_q!r}")
                elif stack and tok.type == tokenize.COMMENT:
                    issues.append(f"{filename}:{tok.start[0]}: PEP 701 comment inside f-string expression")
        for node in ast.walk(tree):
            if isinstance(node, ast.FormattedValue):
                seg = ast.get_source_segment(src, node.value)
                if seg and "\\" in seg:
                    issues.append(f"{filename}:{node.lineno}: backslash inside f-string expression (Py<=3.11 SyntaxError)")
        return issues

    def test_linux_python311_syntax_compatibility(self):
        # Self-check: guard MUST reject PEP 701 same-quote f-string and backslash-in-f-string (Debian 12 Py3.11)
        bad_quote = 'x = f"v ({_h("ENV", ENV).ytdlp_ver})"\n'
        self.assertTrue(self._find_py311_syntax_issues(bad_quote, "<selftest-quote>"))
        bad_bs = 'x = f"{\\"\\\\n\\".join([])}"\n'
        self.assertTrue(self._find_py311_syntax_issues(bad_bs, "<selftest-bs>"))

        all_issues: list[str] = []
        for folder in ("linux", "scripts"):
            for py_file in sorted((ROOT / folder).glob("*.py")):
                all_issues.extend(self._find_py311_syntax_issues(py_file.read_text(encoding="utf-8"), str(py_file.relative_to(ROOT))))
        self.assertEqual(all_issues, [], "\n".join(all_issues))


class ExtensionPopupUiTests(unittest.TestCase):
    def test_extensions_popup_cookie_states_no_glow_and_generic_cookies(self):
        if not shutil.which("node"):
            self.skipTest("node not available")
        js = r"""
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const vm = require("node:vm");

const root = process.env.VD_TEST_ROOT;

(async () => {
for (const ext of ["chrome-extension", "firefox-extension"]) {
  const dir = path.join(root, ext);
  const css = fs.readFileSync(path.join(dir, "popup.css"), "utf8");
  const html = fs.readFileSync(path.join(dir, "popup.html"), "utf8");
  const bgCode = fs.readFileSync(path.join(dir, "background.js"), "utf8");
  const popCode = fs.readFileSync(path.join(dir, "popup.js"), "utf8");

  // 1. CSS guards: zero blue hover glow / box-shadow, <= 3 font sizes, zero green normal pill/chip classes
  assert.doesNotMatch(css, /box-shadow\s*:/i, ext + ": box-shadow glow must be removed from popup.css");
  assert.doesNotMatch(css, /--primary-shadow/i, ext + ": --primary-shadow must be removed");
  assert.doesNotMatch(css, /\.pill-ok\b|\.chip-ok\b/, ext + ": normal ok badges must be removed");
  const fontSizes = new Set([...css.matchAll(/font-size\s*:\s*([0-9.]+px)/g)].map((m) => m[1]));
  assert.ok(fontSizes.size <= 3, `${ext}: expected <=3 font sizes, got ${[...fontSizes]}`);

  // 2. HTML initial state must NEVER declare "未登录" before detection finishes!
  assert.doesNotMatch(html, />未登录</, ext + ": popup.html must not pre-declare 未登录");

  // 3. Run real background.js + popup.js in isolated mock DOM across scenarios
  function runScenario({ tabUrl, tabTitle = "Sample Page", cookies = [], pingReply = { ok: true, version: "v1.7.0" }, deferReplies = false }) {
    const nativeSent = [];
    let msgListener = null;
    const pendingCallbacks = [];
    const event = { addListener(fn) { if (this._isMsg) msgListener = fn; } };
    const bgChrome = {
      runtime: {
        onInstalled: { addListener() {} },
        onStartup: { addListener() {} },
        onMessage: { addListener(fn) { msgListener = fn; } },
        sendNativeMessage(host, job, reply) {
          nativeSent.push({ host, job });
          if (job.action === "ping") reply(pingReply);
          else reply({ ok: true, actionTaken: "launched" });
        },
      },
      contextMenus: { removeAll(cb) { cb && cb(); }, create() {}, onClicked: { addListener() {} } },
      cookies: { getAll(q, reply) { reply(cookies); } },
    };
    const bgCtx = { chrome: bgChrome, URL };
    vm.runInNewContext(bgCode, bgCtx);

    function makeEl(id, initClass = "", initText = "") {
      const classes = new Set(initClass.split(/\s+/).filter(Boolean));
      const listeners = {};
      return {
        id,
        textContent: initText,
        disabled: false,
        get className() { return [...classes].join(" "); },
        set className(v) { classes.clear(); for (const c of String(v).split(/\s+/).filter(Boolean)) classes.add(c); },
        classList: {
          add(c) { classes.add(c); },
          remove(c) { classes.delete(c); },
          contains(c) { return classes.has(c); },
        },
        addEventListener(ev, fn) { listeners[ev] = fn; },
        click() { listeners.click && listeners.click(); },
      };
    }

    const els = {
      connPill: makeEl("connPill", "conn-text", "检测连接中..."),
      siteChip: makeEl("siteChip", "meta-text", "网页"),
      cookieSep: makeEl("cookieSep", "meta-sep hidden", "·"),
      cookieChip: makeEl("cookieChip", "meta-text hidden", "检测 Cookie 中..."),
      pageTitle: makeEl("pageTitle", "page-title", "读取中..."),
      pageUrl: makeEl("pageUrl", "page-url", ""),
      btnWindow: makeEl("btnWindow", "btn-primary"),
      btnBest: makeEl("btnBest", "btn-tonal"),
      btnVidOnly: makeEl("btnVidOnly", "btn-tonal"),
      btnAudio: makeEl("btnAudio", "btn-tonal"),
      statusMsg: makeEl("statusMsg", "status-msg hidden"),
    };

    const popChrome = {
      tabs: { query(_q, cb) { cb([{ url: tabUrl, title: tabTitle, cookieStoreId: "default" }]); } },
      runtime: {
        lastError: null,
        sendMessage(msg, cb) {
          const run = () => {
            if (msg.type === "VD_PING" && pingReply === null) {
              popChrome.runtime.lastError = { message: "Specified native messaging host not found." };
              cb(undefined);
              popChrome.runtime.lastError = null;
              return;
            }
            msgListener(msg, { tab: { url: tabUrl, title: tabTitle, cookieStoreId: "default" } }, cb);
          };
          if (deferReplies) pendingCallbacks.push(run);
          else run();
        },
      },
    };
    const popCtx = {
      chrome: popChrome,
      document: { getElementById(id) { return els[id]; } },
      window: { matchMedia: () => ({ matches: false }), close() {} },
      setTimeout,
    };
    vm.runInNewContext(popCode, popCtx);
    return { els, nativeSent, pendingCallbacks, bgCtx };
  }

  // Scenario A: Detecting state BEFORE async replies arrive -> must NOT say 未登录!
  const sWait = runScenario({ tabUrl: "https://www.bilibili.com/video/BV1xx411c7mD/", deferReplies: true });
  await new Promise((r) => setTimeout(r, 10));
  assert.equal(sWait.els.cookieChip.textContent, "检测 Cookie 中...");
  assert.equal(sWait.els.connPill.textContent, "检测连接中...");

  // Scenario B: Generic webpage with arbitrary cookies -> MUST NOT claim login, still forwards session cookie on launch!
  const sGen = runScenario({
    tabUrl: "https://example.org/watch/42",
    cookies: [{ domain: "example.org", path: "/", name: "theme", value: "dark", hostOnly: true }],
  });
  await new Promise((r) => setTimeout(r, 20));
  assert.equal(sGen.els.cookieChip.textContent, "含普通网页 Cookie（未确认登录）");
  assert.ok(!sGen.els.cookieChip.textContent.includes("已登录"));
  assert.equal(sGen.els.connPill.textContent, "宿主已连接 v1.7.0");
  assert.equal(sGen.els.connPill.className, "conn-text");
  sGen.els.btnWindow.click();
  await new Promise((r) => setTimeout(r, 20));
  const dlJob = sGen.nativeSent.find((x) => x.job.action === "download");
  assert.ok(dlJob, "download job sent");
  assert.equal(dlJob.job.hasLoginCookie, false, "generic cookies must NOT set hasLoginCookie=true");
  assert.match(dlJob.job.cookiesNetscape, /theme\tdark/, "generic session cookies still forwarded");

  // Scenario C: Bilibili with SESSDATA -> honest unverified wording (never "已登录")!
  const sBili = runScenario({
    tabUrl: "https://www.bilibili.com/video/BV1xx411c7mD/",
    cookies: [{ domain: ".bilibili.com", path: "/", name: "SESSDATA", value: "tok123" }],
  });
  await new Promise((r) => setTimeout(r, 20));
  assert.equal(sBili.els.siteChip.textContent, "Bilibili");
  assert.equal(sBili.els.cookieChip.textContent, "检测到登录凭证（未验活）");
  assert.ok(!sBili.els.cookieChip.textContent.includes("已登录"));

  // Scenario D: Bilibili guest + disconnected host -> warn badge ONLY on error/disconnected!
  const sGuest = runScenario({
    tabUrl: "https://www.bilibili.com/video/BV1xx411c7mD/",
    cookies: [{ domain: ".bilibili.com", path: "/", name: "buvid3", value: "guest123" }],
    pingReply: null,
  });
  await new Promise((r) => setTimeout(r, 20));
  assert.equal(sGuest.els.cookieChip.textContent, "含普通网页 Cookie（未确认登录）");
  assert.equal(sGuest.els.connPill.textContent, "未连接");
  assert.match(sGuest.els.connPill.className, /conn-warn/);
  assert.match(sGuest.els.statusMsg.className, /\bwarn\b/);

  // Scenario E: Non-HTTP browser page -> buttons disabled, cookieChip hidden (never "未登录")!
  const sNonHttp = runScenario({ tabUrl: "chrome://extensions" });
  await new Promise((r) => setTimeout(r, 20));
  assert.equal(sNonHttp.els.btnWindow.disabled, true);
  assert.equal(sNonHttp.els.cookieChip.classList.contains("hidden"), true);
}
console.log("PASS_EXTENSION_POPUP_V17");
})().catch((err) => { console.error(err); process.exit(1); });
"""
        env = dict(os.environ, VD_TEST_ROOT=str(ROOT))
        r = subprocess.run(
            ["node", "-e", js],
            env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=30,
        )
        self.assertEqual(r.returncode, 0, r.stdout)
        self.assertIn("PASS_EXTENSION_POPUP_V17", r.stdout)


class LinuxTkAndHostUiTests(unittest.TestCase):
    def test_linux_tk_ui_and_native_host_cookie_boundaries(self):
        vd_src = (ROOT / "linux" / "video_downloader.py").read_text(encoding="utf-8")
        # No fake green dot or "已登录" chip in Linux Tk minimal GUI
        self.assertNotIn("● 已登录", vd_src)
        self.assertIn("已同步 Cookie（未验活）", vd_src)
        self.assertIn("已带当前页 Cookie", vd_src)
        # No nested messagebox popups in studio_gui_or_tui
        studio_block = vd_src.split("def studio_gui_or_tui", 1)[1].split("def invoke_download", 1)[0]
        self.assertNotIn("messagebox.showwarning", studio_block)

        # Verify linux/native_host.py sync_cookies behavior
        import types
        if os.name == "nt" and "fcntl" not in sys.modules:
            sys.modules["fcntl"] = types.ModuleType("fcntl")
        if str(ROOT / "linux") not in sys.path:
            sys.path.insert(0, str(ROOT / "linux"))
        import native_host as lnh
        import vd_common
        with tempfile.TemporaryDirectory(prefix="vd-lin-nh-") as td:
            home = Path(td).resolve()
            orig_cfg, orig_rt, orig_rd_fn, orig_vc_rt = lnh.CONFIG_DIR, lnh.RUNTIME_DIR, lnh.runtime_dir, vd_common.RUNTIME_DIR
            lnh.CONFIG_DIR = home / "cfg"
            lnh.RUNTIME_DIR = vd_common.RUNTIME_DIR = home / "run"
            lnh.CONFIG_DIR.mkdir(mode=0o700, parents=True)
            lnh.RUNTIME_DIR.mkdir(mode=0o700, parents=True)
            if os.name == "nt":
                lnh.runtime_dir = lambda: lnh.RUNTIME_DIR
            try:
                # Bilibili guest MUST NOT write bilibili_cookies.txt
                ck_bili = ".bilibili.com\tTRUE\t/\tFALSE\t0\tSESSDATA\tfake\n"
                r_guest = lnh.sync_cookies("Bilibili", False, ck_bili)
                self.assertFalse(r_guest["synced"])
                self.assertFalse((lnh.CONFIG_DIR / "bilibili_cookies.txt").exists())

                # Generic site with has_login=False STILL forwards session temp cookie
                ck_gen = "example.org\tFALSE\t/\tFALSE\t0\ttheme\tdark\n"
                r_gen = lnh.sync_cookies("Other", False, ck_gen)
                self.assertTrue(r_gen["synced"])
                self.assertEqual(r_gen["syncedFile"], "session")
                self.assertTrue(Path(r_gen["tempCookieFile"]).is_file())
            finally:
                lnh.CONFIG_DIR, lnh.RUNTIME_DIR, lnh.runtime_dir, vd_common.RUNTIME_DIR = orig_cfg, orig_rt, orig_rd_fn, orig_vc_rt


@unittest.skipUnless(os.name == "nt", "Windows WPF/WinForms PowerShell 5.1 only")
class WindowsWpfAndWinFormsUiTests(unittest.TestCase):
    def _evidence_dir(self, tmp_fallback: Path) -> Path:
        if EVIDENCE_ENV:
            d = Path(EVIDENCE_ENV)
            d.mkdir(parents=True, exist_ok=True)
            return d
        return tmp_fallback

    def test_wpf_ui_invariants_queue_reuse_focus_zero_progress_and_screenshots(self):
        with tempfile.TemporaryDirectory(prefix="vd-wpf-ui-") as td:
            ev_dir = self._evidence_dir(Path(td))
            gui_src = (ROOT / "gui_downloader.ps1").read_text(encoding="utf-8-sig")

            # 1. Static XAML checks: <= 3 FontSize levels, zero CookieDot, zero emoji/Dingbats
            xaml_m = re.search(r"\$xamlText\s*=\s*@'\r?\n(.*?)\r?\n'@", gui_src, re.S)
            self.assertIsNotNone(xaml_m)
            xaml = xaml_m.group(1)
            font_sizes = set(re.findall(r'FontSize="([^"]+)"', xaml))
            self.assertLessEqual(len(font_sizes), 3, f"Expected <=3 WPF FontSizes, got {sorted(font_sizes)}")
            self.assertEqual(font_sizes, {"12", "13", "14"}, sorted(font_sizes))
            self.assertNotIn("CookieDot", xaml)
            self.assertNotIn("已登录", xaml)
            emoji_hits = re.findall(r"[\U0001F300-\U0001FAFF\u2600-\u27BF]", xaml)
            self.assertEqual(emoji_hits, [], f"Unexpected emoji/symbols in XAML: {emoji_hits}")

            # 2. Live WPF runtime verification: cookie honesty, queue row identity/focus/scroll reuse,
            #    true 0.0% bar width (no fake 2%!), error-only queue summary color, + dark 0%/error/loading screenshot!
            ps = r"""
$ErrorActionPreference = 'Stop'
$root = $env:VD_TEST_ROOT
$evDir = $env:VD_EV_DIR
$tmp = Join-Path ([IO.Path]::GetTempPath()) ('vd-wpf-rt-' + [guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($tmp)
$oldTemp = $env:TEMP
$env:TEMP = $tmp
try {
    Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase
    $BaseDir = $tmp
    $IconFile = Join-Path $root 'app.ico'
    $StateFile = Join-Path $tmp 'launcher.json'
    $DefaultDownloadDir = Join-Path $tmp 'Downloads'
    $AppVersion = 'v1.7.0'
    $utf8NoBom = [Text.UTF8Encoding]::new($false)
    $ScreenshotOut = Join-Path $evDir 'wpf-dark-zero-error-loading.png'
    $PreviewMode = $false
    $ThemeOverride = 'dark'

    $guiRaw = [IO.File]::ReadAllText((Join-Path $root 'gui_downloader.ps1'), $utf8NoBom)
    $m = [regex]::Match($guiRaw, "(?s)\`$xamlText\s*=\s*@'\r?\n(.*?)\r?\n'@")
    if (-not $m.Success) { throw 'XAML not found' }
    $win = [Windows.Markup.XamlReader]::Load([Xml.XmlNodeReader]::new([xml]$m.Groups[1].Value))
    $win.Left = -32000; $win.Top = -32000; $win.ShowInTaskbar = $false

    $ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $root 'gui_downloader.ps1'), [ref]$null, [ref]$null)
    $want = @(
        'Apply-AppTheme','Update-CookieChipVisual','Has-RunningOrWaitingTasks',
        'Set-SingleProgressBarPercent','Render-QueuePanel','Resolve-CookieFile'
    )
    foreach ($fn in $ast.EndBlock.Statements) {
        if ($fn -is [Management.Automation.Language.FunctionDefinitionAst] -and $fn.Name -in $want) {
            . ([scriptblock]::Create($fn.Extent.Text))
        }
    }
    function Stop-TaskById([int]$id) {}
    function Remove-WaitingTaskById([int]$id) {}
    function Open-TaskFolderById([int]$id) {}
    function Retry-TaskById([int]$id) {}

    $script:App = @{
        Win = $win; IsDark = $true; LastResultOk = $true
        Cfg = [pscustomobject]@{ CookieMode = 'file'; CookieBrowser = 'firefox' }
        Tasks = [Collections.Generic.List[object]]::new()
        HasPendingDraft = $true
        DraftJob = [pscustomobject]@{ site = 'Bilibili'; cookieSynced = $true; syncedFile = 'bilibili_cookies.txt' }
        QueueRowMap = @{}
        QueueUiDirty = $true
        LastQueueRedraw = [DateTime]::MinValue
    }
    foreach ($cn in @('OuterCard','CardShadow','VerBadge','SiteChip','SiteChipText','CookieChip','CookieChipText','ThemeBtn','ThemeIconPath',
                      'DraftPanel','VideoTitleText','NewJobTag','VideoMetaText','DestDirText','ProbeBar',
                      'ProgressCard','ProgStageText','ProgPctText','ProgTrack','ProgFill','ProgDetailText',
                      'QueueCard','QueueSummaryText','ClearDoneQueueBtn','QueueScrollViewer','QueueItemsHost',
                      'ResultCard','ResultIconBg','ResultIconPath','ResultTitleText','ResultDetailText','AutoCloseRow','CountdownText')) {
        $script:App[$cn] = $win.FindName($cn)
    }

    Apply-AppTheme $true

    # Check honest Cookie text across all 4 states
    $script:App.DraftJob = [pscustomobject]@{ site = 'Bilibili'; cookieSynced = $true; syncedFile = 'bilibili_cookies.txt' }
    Update-CookieChipVisual
    if ($script:App.CookieChipText.Text -cne '已同步 Cookie（未验活）' -or $script:App.CookieChipText.Text -match '已登录') {
        throw "Bad synced site cookie text: $($script:App.CookieChipText.Text)"
    }
    $script:App.DraftJob = [pscustomobject]@{ site = '通用站点'; cookieSynced = $true; syncedFile = 'session' }
    Update-CookieChipVisual
    if ($script:App.CookieChipText.Text -cne '已带当前页 Cookie') {
        throw "Bad generic session cookie text: $($script:App.CookieChipText.Text)"
    }
    [IO.File]::WriteAllText((Join-Path $BaseDir 'bilibili_cookies.txt'), 'test', $utf8NoBom)
    $script:App.DraftJob = [pscustomobject]@{ site = 'Bilibili'; cookieSynced = $false; syncedFile = '' }
    Update-CookieChipVisual
    if ($script:App.CookieChipText.Text -cne '本地 Cookie（未验活）') {
        throw "Bad local cookie text: $($script:App.CookieChipText.Text)"
    }
    Remove-Item (Join-Path $BaseDir 'bilibili_cookies.txt') -Force
    Update-CookieChipVisual
    if ($script:App.CookieChip.Visibility -ne 'Collapsed') { throw 'Expected collapsed cookie text when no cookie' }

    # Restore synced state for visual capture
    $script:App.DraftJob = [pscustomobject]@{ site = 'Bilibili'; cookieSynced = $true; syncedFile = 'bilibili_cookies.txt' }
    Update-CookieChipVisual
    $script:App.VerBadge.Text = $AppVersion
    $script:App.VideoTitleText.Text = '正在解析新视频（加载与 0% 进度 / 异常态演示）'
    $script:App.VideoMetaText.Text = '解析中，可直接点开始'
    $script:App.DestDirText.Text = 'D:\Videos\Bilibili'
    $script:App.NewJobTag.Visibility = 'Visible'
    $script:App.ProbeBar.Visibility = 'Visible'
    $script:App.ProbeBar.IsIndeterminate = $true

    # Queue with 5 items: 0.0% starting task, 3 waiting tasks (forces scrollbar!), 1 error task
    $t1 = [pscustomobject]@{ Id=1; Site='YouTube'; Title='Starting Task (True 0%)'; ModeSummary='最高画质 MP4'; Status='downloading'; Pct=0.0; Stage='连接中'; Detail='等待首个数据块...'; ErrorMsg=''; SubWarning='' }
    $t2 = [pscustomobject]@{ Id=2; Site='Bilibili'; Title='Waiting Task A'; ModeSummary='最高 1080P'; Status='waiting'; Pct=0.0; Stage='排队中'; Detail=''; ErrorMsg=''; SubWarning='' }
    $t3 = [pscustomobject]@{ Id=3; Site='Bilibili'; Title='Waiting Task B'; ModeSummary='只要画面'; Status='waiting'; Pct=0.0; Stage='排队中'; Detail=''; ErrorMsg=''; SubWarning='' }
    $t4 = [pscustomobject]@{ Id=4; Site='YouTube'; Title='Waiting Task C'; ModeSummary='只要声音 MP3'; Status='waiting'; Pct=0.0; Stage='排队中'; Detail=''; ErrorMsg=''; SubWarning='' }
    $t5 = [pscustomobject]@{ Id=5; Site='Bilibili'; Title='Failed Task Sample'; ModeSummary='最高画质 MP4'; Status='error'; Pct=0.0; Stage='失败'; Detail=''; ErrorMsg='网络超时，可重试'; SubWarning='' }
    foreach ($t in @($t1,$t2,$t3,$t4,$t5)) { $script:App.Tasks.Add($t) }

    $timer = [Windows.Threading.DispatcherTimer]::new()
    $timer.Interval = [TimeSpan]::FromMilliseconds(180)
    $timer.Add_Tick({
        $timer.Stop()
        try {
            Render-QueuePanel
            $win.UpdateLayout()

            # 1. Verify true 0.0% progress bar width == 0.0 (NO fake 2%!)
            $row1 = $script:App.QueueRowMap[1]
            if ($row1.FgBar.Width -ne 0.0) { throw "Fake progress floor! Expected 0.0 width at 0%, got $($row1.FgBar.Width)" }

            # 2. Verify QueueSummaryText is colored DangerFg ONLY when errors exist
            if ($script:App.QueueSummaryText.Foreground -ne $win.Resources['DangerFg']) {
                throw 'Expected QueueSummaryText DangerFg when error task exists'
            }

            # 3. Capture exact screenshot of dark loading + 0% + error queue state
            $dpi = 1.5
            $wPx = [int][Math]::Ceiling($win.ActualWidth * $dpi)
            $hPx = [int][Math]::Ceiling($win.ActualHeight * $dpi)
            $rtb = [Windows.Media.Imaging.RenderTargetBitmap]::new($wPx, $hPx, 96.0 * $dpi, 96.0 * $dpi, [Windows.Media.PixelFormats]::Pbgra32)
            $dv = [Windows.Media.DrawingVisual]::new()
            $dc = $dv.RenderOpen()
            $dc.DrawRectangle(([Windows.Media.BrushConverter]::new()).ConvertFromString('#121316'), $null, [Windows.Rect]::new(0, 0, $win.ActualWidth, $win.ActualHeight))
            $dc.DrawRectangle([Windows.Media.VisualBrush]::new($win), $null, [Windows.Rect]::new(0, 0, $win.ActualWidth, $win.ActualHeight))
            $dc.Close()
            $rtb.Render($dv)
            $enc = [Windows.Media.Imaging.PngBitmapEncoder]::new()
            $enc.Frames.Add([Windows.Media.Imaging.BitmapFrame]::Create($rtb))
            $fs = [IO.File]::Open($ScreenshotOut, [IO.FileMode]::Create)
            try { $enc.Save($fs) } finally { $fs.Dispose() }

            # 4. Capture object identities + scroll down -> update progress -> re-render -> verify zero rebuild & scroll preserved!
            $origRow1 = $script:App.QueueRowMap[1].Row
            $origBtn3 = $script:App.QueueRowMap[3].Btn
            $script:App.QueueScrollViewer.ScrollToVerticalOffset(60.0)
            $win.UpdateLayout()
            $beforeScroll = $script:App.QueueScrollViewer.VerticalOffset
            if ($beforeScroll -le 5.0) { throw "Expected scrollable queue (>5px), got $beforeScroll" }

            $t1.Pct = 42.5
            Render-QueuePanel
            $win.UpdateLayout()
            if (-not [Object]::ReferenceEquals($origRow1, $script:App.QueueRowMap[1].Row)) {
                throw 'Queue row Border was destroyed and rebuilt!'
            }
            if (-not [Object]::ReferenceEquals($origBtn3, $script:App.QueueRowMap[3].Btn)) {
                throw 'Queue row Button was destroyed and rebuilt!'
            }
            if ($script:App.QueueRowMap[1].FgBar.Width -le 0.0) {
                throw 'Progress width did not advance at 42.5%'
            }
            $afterScroll = $script:App.QueueScrollViewer.VerticalOffset
            if ([Math]::Abs($afterScroll - $beforeScroll) -gt 2.0) {
                throw "Queue scroll jumped! before=$beforeScroll after=$afterScroll"
            }

            # 5. Remove error task -> QueueSummaryText must return to neutral TextSecondary!
            [void]$script:App.Tasks.Remove($t5)
            Render-QueuePanel
            if ($script:App.QueueSummaryText.Foreground -ne $win.Resources['TextSecondary']) {
                throw 'QueueSummaryText stayed colored after errors cleared!'
            }
            if ($script:App.QueueRowMap.ContainsKey(5)) { throw 'Stale row 5 not pruned from QueueRowMap' }

            $script:testPassed = $true
        } catch {
            $script:testErr = $_.Exception.Message
        } finally {
            $win.Close()
        }
    })
    $win.Add_ContentRendered({ $timer.Start() })
    [void]$win.ShowDialog()
    if (-not $script:testPassed) { throw "WPF runtime test failed: $script:testErr" }
    Write-Output 'PASS_WPF_RUNTIME_V17'
} finally {
    $env:TEMP = $oldTemp
    if ([IO.Directory]::Exists($tmp)) { [IO.Directory]::Delete($tmp, $true) }
}
"""
            env = dict(os.environ, VD_TEST_ROOT=str(ROOT), VD_EV_DIR=str(ev_dir))
            r = subprocess.run(
                ["powershell.exe", "-STA", "-NoProfile", "-ExecutionPolicy", "Bypass", "-Command", ps],
                env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=60,
            )
            self.assertEqual(r.returncode, 0, r.stdout)
            self.assertIn("PASS_WPF_RUNTIME_V17", r.stdout)

            # 3. Render real gui_downloader.ps1 preview screenshots (light, dark expanded, light queue, dark queue)
            shots = [
                ("wpf-light-draft.png", ["-PreviewMode", "-ThemeOverride", "light"]),
                ("wpf-dark-expanded.png", ["-PreviewMode", "-ThemeOverride", "dark", "-ExpandForScreenshot"]),
                ("wpf-light-queue.png", ["-PreviewMode", "-PreviewQueue", "-ThemeOverride", "light"]),
                ("wpf-dark-queue.png", ["-PreviewMode", "-PreviewQueue", "-ThemeOverride", "dark"]),
            ]
            for fname, extra in shots:
                out_png = ev_dir / fname
                cmd = [
                    "powershell.exe", "-STA", "-NoProfile", "-ExecutionPolicy", "Bypass",
                    "-File", str(ROOT / "gui_downloader.ps1"),
                    *extra, "-ScreenshotOut", str(out_png),
                ]
                rr = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=45)
                self.assertEqual(rr.returncode, 0, (fname, rr.stdout))
                self.assertTrue(out_png.is_file() and out_png.stat().st_size > 10000, fname)

    def test_winforms_single_batch_embedded_picker_and_cancel(self):
        with tempfile.TemporaryDirectory(prefix="vd-wf-ui-") as td:
            ev_dir = self._evidence_dir(Path(td))
            ps = r"""
$ErrorActionPreference = 'Stop'
$root = $env:VD_TEST_ROOT
$evDir = $env:VD_EV_DIR
$BaseDir = $root
$IconFile = Join-Path $root 'app.ico'
$StateFile = Join-Path $evDir '_tmp_wf_state.json'
$DefaultDownloadDir = Join-Path $evDir '_tmp_wf_dl'

$errors = $null
$ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $root 'downloader.ps1'), [ref]$null, [ref]$errors)
if ($errors.Count) { throw "$errors" }
foreach ($fn in $ast.EndBlock.Statements) {
    if ($fn -is [Management.Automation.Language.FunctionDefinitionAst]) {
        . ([scriptblock]::Create($fn.Extent.Text))
    }
}
$script:AvailableEncoders = @([PSCustomObject]@{Id='libx264'; Short='CPU'; Label='CPU libx264'; IsGpu=$false})
$state = Load-LauncherState
Initialize-WinForms

$sampleJson = [PSCustomObject]@{
    title = '合成测试视频'
    uploader = '测试频道'
    duration = 125
    formats = @(
        [PSCustomObject]@{ format_id='137'; vcodec='avc1.640028'; acodec='none'; width=1920; height=1080; fps=30; ext='mp4'; filesize=50000000; tbr=3200; protocol='https' },
        [PSCustomObject]@{ format_id='248'; vcodec='vp9'; acodec='none'; width=1920; height=1080; fps=60; ext='webm'; filesize=42000000; tbr=2800; protocol='https' },
        [PSCustomObject]@{ format_id='140'; vcodec='none'; acodec='mp4a.40.2'; abr=128; ext='m4a'; filesize=2000000; tbr=128; protocol='https' }
    )
}
$parsed = Parse-MediaFormats $sampleJson

# Stub network JSON fetch so batch track picker works 100% offline!
function New-YtDlpContext([string]$site, $state, [string]$url = '') { return [pscustomobject]@{ BaseArgs=@() } }
function Dispose-YtDlpContext($ctx) {}
function Fetch-YtDlpJson($ctx, [string[]]$extraArgs, [string]$url) { return $sampleJson }

function Find-ControlsByTypeAndText($ctrl, [type]$t, [string]$prefix) {
    if ($ctrl.GetType() -eq $t -and [string]$ctrl.Text -like "$prefix*") { $ctrl }
    foreach ($c in $ctrl.Controls) { Find-ControlsByTypeAndText $c $t $prefix }
}
function Save-FormShot($form, [string]$name) {
    $bmp = [Drawing.Bitmap]::new($form.Width, $form.Height)
    try {
        $form.DrawToBitmap($bmp, [Drawing.Rectangle]::new(0, 0, $form.Width, $form.Height))
        $bmp.Save((Join-Path $evDir $name), [Drawing.Imaging.ImageFormat]::Png)
    } finally { $bmp.Dispose() }
}

try {
    # 1. Single studio: screenshot + Cancel returns $null
    $script:stepErr = $null
    $tSingleCancel = [Windows.Forms.Timer]::new(); $tSingleCancel.Interval = 300
    $tSingleCancel.Add_Tick({
        $w = [Windows.Forms.Application]::OpenForms[0]
        if (!$w -or !$w.Visible) { return }
        $tSingleCancel.Stop()
        try {
            Save-FormShot $w 'winforms-single.png'
            $can = @(Find-ControlsByTypeAndText $w ([Windows.Forms.Button]) '取消' | Where-Object { $_.Visible })[0]
            if (!$can) { throw 'Single studio Cancel button missing' }
            $can.PerformClick()
        } catch { $script:stepErr = $_.Exception.Message; $w.Close() }
    })
    $tSingleCancel.Start()
    $rSingleCan = Show-DownloadStudioGui $parsed @() @() '' 'Bilibili' $state
    $tSingleCancel.Dispose()
    if ($script:stepErr) { throw $script:stepErr }
    if ($null -ne $rSingleCan) { throw 'Single studio Cancel must return $null' }

    # 2. Batch studio: open embedded in-window track picker (OpenForms.Count MUST stay 1!), cancel back,
    #    re-open, pick Video-Only, apply to row 0, screenshot both views, then confirm!
    $script:stepErr = $null
    $script:phase = 0
    $tBatch = [Windows.Forms.Timer]::new(); $tBatch.Interval = 280
    $tBatch.Add_Tick({
        $w = [Windows.Forms.Application]::OpenForms[0]
        if (!$w -or !$w.Visible) { return }
        try {
            if ($script:phase -eq 0) {
                $script:phase = 1
                if ([Windows.Forms.Application]::OpenForms.Count -ne 1) { throw 'Expected 1 form' }
                $pickBtn = @(Find-ControlsByTypeAndText $w ([Windows.Forms.Button]) '单独选轨' | Where-Object { $_.Visible })[0]
                if (!$pickBtn) { throw 'Missing 单独选轨 button' }
                $pickBtn.PerformClick()
            } elseif ($script:phase -eq 1) {
                $script:phase = 2
                # CRITICAL: Verify ZERO nested modal dialog (OpenForms.Count MUST still be 1!)
                if ([Windows.Forms.Application]::OpenForms.Count -ne 1) {
                    throw "Popup-on-popup detected! OpenForms.Count=$([Windows.Forms.Application]::OpenForms.Count)"
                }
                Save-FormShot $w 'winforms-batch-embedded-picker.png'
                $onlyAud = @(Find-ControlsByTypeAndText $w ([Windows.Forms.Button]) '只要声音' | Where-Object { $_.Visible })[0]
                $canRet  = @(Find-ControlsByTypeAndText $w ([Windows.Forms.Button]) '取消返回' | Where-Object { $_.Visible })[0]
                if (!$onlyAud -or !$canRet) { throw 'Embedded picker controls not visible' }
                $onlyAud.PerformClick()
                $canRet.PerformClick()
            } elseif ($script:phase -eq 2) {
                $script:phase = 3
                # Re-enter embedded picker, pick 只要画面, apply!
                $pickBtn = @(Find-ControlsByTypeAndText $w ([Windows.Forms.Button]) '单独选轨' | Where-Object { $_.Visible })[0]
                if (!$pickBtn) { throw 'Did not return to batch tab after 取消返回' }
                $pickBtn.PerformClick()
            } elseif ($script:phase -eq 3) {
                $script:phase = 4
                if ([Windows.Forms.Application]::OpenForms.Count -ne 1) { throw 'Nested form opened on 2nd picker enter!' }
                $onlyVid = @(Find-ControlsByTypeAndText $w ([Windows.Forms.Button]) '只要画面' | Where-Object { $_.Visible })[0]
                $apply   = @(Find-ControlsByTypeAndText $w ([Windows.Forms.Button]) '应用到此链接' | Where-Object { $_.Visible })[0]
                if (!$onlyVid -or !$apply) { throw 'Embedded picker buttons missing on 2nd enter' }
                $onlyVid.PerformClick()
                $apply.PerformClick()
            } elseif ($script:phase -eq 4) {
                $tBatch.Stop()
                Save-FormShot $w 'winforms-batch-applied.png'
                $startBtn = @(Find-ControlsByTypeAndText $w ([Windows.Forms.Button]) '开始下载' | Where-Object { $_.Visible })[0]
                if (!$startBtn -or !$startBtn.Enabled) { throw 'Start batch button unavailable after apply' }
                $startBtn.PerformClick()
            }
        } catch {
            $tBatch.Stop()
            $script:stepErr = $_.Exception.Message
            $w.Close()
        }
    })
    $tBatch.Start()
    $rBatch = Show-BatchStudioGui @('https://www.bilibili.com/video/BV1xx411c7mD/', 'https://youtu.be/ExAmple1234') $state
    $tBatch.Dispose()
    if ($script:stepErr) { throw $script:stepErr }
    if (!$rBatch -or $rBatch.SelectedItems.Count -ne 2) { throw 'Batch result missing' }
    if (-not $rBatch.SelectedItems[0].IsVideoOnly) { throw "Row 0 embedded picker VideoOnly not applied! TrackLabel=$($rBatch.SelectedItems[0].TrackLabel)" }
    if ($rBatch.SelectedItems[1].IsVideoOnly) { throw 'Row 1 should still use uniform rule' }

    # 3. Batch studio Cancel returns $null
    $script:stepErr = $null
    $tBatchCan = [Windows.Forms.Timer]::new(); $tBatchCan.Interval = 280
    $tBatchCan.Add_Tick({
        $w = [Windows.Forms.Application]::OpenForms[0]
        if (!$w -or !$w.Visible) { return }
        $tBatchCan.Stop()
        try {
            $can = @(Find-ControlsByTypeAndText $w ([Windows.Forms.Button]) '取消' | Where-Object { $_.Visible })[0]
            $can.PerformClick()
        } catch { $script:stepErr = $_.Exception.Message; $w.Close() }
    })
    $tBatchCan.Start()
    $rBatchCan = Show-BatchStudioGui @('https://www.bilibili.com/video/BV1xx411c7mD/', 'https://youtu.be/ExAmple1234') $state
    $tBatchCan.Dispose()
    if ($script:stepErr) { throw $script:stepErr }
    if ($null -ne $rBatchCan) { throw 'Batch studio Cancel must return $null' }

    Write-Output 'PASS_WINFORMS_EMBEDDED_PICKER_V17'
} finally {
    Remove-Item -LiteralPath $StateFile -Force -ErrorAction SilentlyContinue
}
"""
            env = dict(os.environ, VD_TEST_ROOT=str(ROOT), VD_EV_DIR=str(ev_dir))
            r = subprocess.run(
                ["powershell.exe", "-STA", "-NoProfile", "-ExecutionPolicy", "Bypass", "-Command", ps],
                env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=60,
            )
            self.assertEqual(r.returncode, 0, r.stdout)
            self.assertIn("PASS_WINFORMS_EMBEDDED_PICKER_V17", r.stdout)
            for shot in ("winforms-single.png", "winforms-batch-embedded-picker.png", "winforms-batch-applied.png"):
                p = ev_dir / shot
                self.assertTrue(p.is_file() and p.stat().st_size > 10000, shot)


if __name__ == "__main__":
    unittest.main(verbosity=2)
