#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Linux yt-dlp execution, context routing, cancel guard, partial cleanup, and .desktop shortcut helpers."""

import json
import os
import re
import select
import shutil
import signal
import subprocess
import sys
import tempfile
import time
from pathlib import Path
from typing import Any, Dict, List, Optional

from vd_common import CONFIG_DIR, web_host, write_private
from vd_console import C, clear_progress_line, cprint, read_yes_no, render_progress_bar
from vd_media import format_size

try:
    import termios
    import tty
    HAS_TERMIOS = True
except ImportError:
    HAS_TERMIOS = False

LOCAL_CONF = CONFIG_DIR / "yt-dlp.conf"
ENV: Any = None
_HOST: Any = None


def bind_host(mod: Any) -> None:
    global _HOST
    _HOST = mod


def _h(name: str, default: Any) -> Any:
    return getattr(_HOST, name, default) if _HOST is not None else default


def _missing(name: str):
    def _raise(*_a: Any, **_kw: Any) -> Any:
        raise RuntimeError(f"vd_download host not bound: {name}")
    return _raise


find_tool = _missing("find_tool")
find_ytdlp = _missing("find_ytdlp")
get_effective_download_dir = _missing("get_effective_download_dir")
get_effective_proxy = _missing("get_effective_proxy")
get_system_proxy = _missing("get_system_proxy")
is_ytdlp_version_outdated = _missing("is_ytdlp_version_outdated")
resolve_cookie_file = _missing("resolve_cookie_file")


def write_url_shortcut_for_media(media_path: str, source_url: str, state: Dict[str, Any]) -> None:
    if not state.get("SaveUrlShortcut", True):
        return
    if not media_path or not web_host(source_url) or not os.path.isfile(media_path):
        return
    try:
        p = Path(media_path)
        desktop_file = p.with_suffix(".desktop")
        safe_name = p.stem.replace("\n", " ").replace("\r", " ")
        content = (
            "[Desktop Entry]\n"
            "Encoding=UTF-8\n"
            "Type=Link\n"
            f"Name={safe_name}\n"
            f"URL={source_url.strip()}\n"
            "Icon=text-html\n"
        )
        if desktop_file != p:
            write_private(desktop_file, content.encode())
    except OSError:
        pass


def show_failure_hint(site: str, state: Dict[str, Any]) -> None:
    if _h("is_ytdlp_version_outdated", is_ytdlp_version_outdated)(_h("ENV", ENV).ytdlp_ver, 90):
        _h("cprint", cprint)(f"提示：当前 yt-dlp 版本过旧 ({_h('ENV', ENV).ytdlp_ver})，极易导致 B站/YouTube 报 unable to extract play info！请返回主界面按 [U] -> [1] 升级最新版。", C.YELLOW)
    elif site == "Bilibili":
        _h("cprint", cprint)("提示：B站若报 unable to extract play info / 412，常见原因：", C.YELLOW)
        _h("cprint", cprint)("  1) 未登录 Cookie 或 Cookie 已失效 -> 按 [K] 导入最新 bilibili_cookies.txt 或开启浏览器直读；", C.GRAY)
        _h("cprint", cprint)("  2) 开了海外全局代理把 B 站流量代理出去了 -> 建议将 bilibili.com 设为直连，或检查代理设置 [P]。", C.GRAY)
    elif not _h("get_effective_proxy", get_effective_proxy)(state) and site != "Bilibili":
        _h("cprint", cprint)("提示：访问 YouTube / 海外站若遇连接重置 (Connection reset by peer) 或超时，请按 [P] 配置本地代理（如 Clash http://127.0.0.1:7890 / 7897 或 v2rayN http://127.0.0.1:10809）。", C.YELLOW)


class KeyCancelGuard:
    def __init__(self) -> None:
        self._old_settings = None
        self._old_sigint = None

    def __enter__(self) -> "KeyCancelGuard":
        _h("ENV", ENV).cancel_requested = False
        self._old_sigint = signal.getsignal(signal.SIGINT)
        signal.signal(signal.SIGINT, self._on_sigint)
        if HAS_TERMIOS and sys.stdin.isatty():
            try:
                self._old_settings = termios.tcgetattr(sys.stdin.fileno())
                tty.setcbreak(sys.stdin.fileno())
            except Exception:
                self._old_settings = None
        return self

    def _on_sigint(self, _signum: int, _frame: Any) -> None:
        _h("ENV", ENV).cancel_requested = True

    def poll_cancel(self) -> bool:
        if _h("ENV", ENV).cancel_requested:
            return True
        if HAS_TERMIOS and self._old_settings is not None and sys.stdin.isatty():
            try:
                while select.select([sys.stdin], [], [], 0)[0]:
                    ch = os.read(sys.stdin.fileno(), 1)
                    if ch in (b"\x1b", b"\x03"):  # Esc or Ctrl+C
                        _h("ENV", ENV).cancel_requested = True
                        return True
            except Exception:
                pass
        return False

    def __exit__(self, *_args: Any) -> None:
        if HAS_TERMIOS and self._old_settings is not None and sys.stdin.isatty():
            try:
                termios.tcsetattr(sys.stdin.fileno(), termios.TCSADRAIN, self._old_settings)
            except Exception:
                pass
        if self._old_sigint is not None:
            signal.signal(signal.SIGINT, self._old_sigint)


def kill_process_group(proc: subprocess.Popen) -> None:
    if proc.poll() is not None:
        return
    try:
        os.killpg(os.getpgid(proc.pid), signal.SIGKILL)
    except Exception:
        try:
            proc.kill()
        except Exception:
            pass
    try:
        proc.wait(timeout=2)
    except Exception:
        pass


def build_ytdlp_context(site: str, state: Dict[str, Any], url: str = "", override_sub: Optional[bool] = None, aria2_conn: int = 0) -> Dict[str, Any]:
    out_dir = _h("get_effective_download_dir", get_effective_download_dir)(site, state, url, override_sub)
    args = [
        "--config-location", str(_h("LOCAL_CONF", LOCAL_CONF)),
        "--encoding", "utf-8",
        "--embed-metadata",
        "--concurrent-fragments", "8",
        "--http-chunk-size", "10M",
        "--socket-timeout", "15",
        "--retries", "6",
        "--fragment-retries", "6",
        "-S", "res,fps,proto:https",
        "-P", str(out_dir),
    ]
    manual_proxy = state.get("Proxy", "").strip()
    sys_proxy = "" if manual_proxy else _h("get_system_proxy", get_system_proxy)()
    eff_proxy = manual_proxy or sys_proxy
    if eff_proxy:
        args += ["--proxy", eff_proxy]

    aria2_exe = _h("find_tool", find_tool)("aria2c")
    aria2_active = False
    aria2_note = "yt-dlp 原生 10M 分块"
    if site == "YouTube":
        aria2_note = "yt-dlp 原生 10M 分块（YouTube 自动规避 aria2c 限速）"
    elif state.get("UseAria2", True) and aria2_exe:
        if eff_proxy.lower().startswith("socks"):
            aria2_note = "yt-dlp 原生 10M 分块（SOCKS 代理自动回退）"
        elif eff_proxy and any(c.isspace() or c in "\"'`" or ord(c) < 32 or ord(c) == 127 for c in eff_proxy):
            aria2_note = "yt-dlp 原生 10M 分块（代理格式不兼容 aria2c，自动回退）"
        else:
            conn = aria2_conn if aria2_conn > 0 else (4 if site == "Bilibili" else 8)
            a_opts = f"-x {conn} -s {conn} -k 1M --min-split-size=1M --file-allocation=none --check-certificate=true --connect-timeout=10 --timeout=15 --lowest-speed-limit=80K --max-tries=5 --retry-wait=1 --console-log-level=warn --summary-interval=0 --show-console-readout=true --human-readable=true --enable-color=false"
            if not manual_proxy and sys_proxy:
                a_opts += f" --all-proxy={sys_proxy}"
            args += ["--downloader", "http:aria2c", "--downloader", "https:aria2c", "--downloader-args", f"aria2c:{a_opts}"]
            aria2_active = True
            aria2_note = f"aria2c 多线程加速 ({conn} 线程) + 10M 分块"

    cookie_label = "无"
    temp_cookie: Optional[Path] = None
    if state.get("CookieMode") == "browser":
        b = state.get("CookieBrowser", "firefox")
        args += ["--cookies-from-browser", b]
        cookie_label = f"浏览器直读 ({b})"
    else:
        cf = _h("resolve_cookie_file", resolve_cookie_file)(site)
        if cf:
            with tempfile.NamedTemporaryFile(prefix="vd_cookies_", suffix=".txt", delete=False) as f:
                temp_cookie = Path(f.name)
                try:
                    with cf.open("rb") as src:
                        shutil.copyfileobj(src, f)
                except BaseException:
                    temp_cookie.unlink(missing_ok=True)
                    raise
            args += ["--cookies", str(temp_cookie)]
            cookie_label = cf.name

    return {
        "args": args,
        "out_dir": out_dir,
        "temp_cookie": temp_cookie,
        "cookie_label": cookie_label,
        "aria2_active": aria2_active,
        "aria2_note": aria2_note,
    }


def dispose_context(ctx: Dict[str, Any]) -> None:
    tc = ctx.get("temp_cookie")
    if tc and isinstance(tc, Path):
        tc.unlink(missing_ok=True)


def run_ytdlp_with_progress(yt_args: List[str], bar_label: str = "下载") -> int:
    yt = _h("find_ytdlp", find_ytdlp)()
    if not yt:
        _h("cprint", cprint)("[失败] 未找到 yt-dlp。", C.RED)
        return 1
    cmd = [
        yt, "--newline", "--color", "never", "--progress-delta", "0.25",
        "--progress-template",
        "download:@@PROG@@|%(progress._percent_str)s|%(progress._total_bytes_str,progress._total_bytes_estimate_str)s|%(progress._speed_str)s|%(progress._eta_str)s|%(info.vcodec)s|%(info.acodec)s",
    ] + yt_args

    bar_active = False
    is_aria2 = False
    stream_tag = ""
    last_size = ""
    last_speed = ""
    last_eta = ""
    last_spd_ts = 0.0

    re_aria = re.compile(r"^\s*\[#[0-9a-fA-F]+\s+([0-9.]+[A-Za-z]+)/([0-9.]+[A-Za-z]+)(?:\((\d+)%\))?(?:\s+CN:(\d+))?(?:\s+DL:([0-9.]+[A-Za-z]+))?(?:\s+ETA:([^\s\]]+))?")
    re_aria_noise = re.compile(r"^\s*(\*\*\* Download Progress Summary|={10,}|-{10,}|FILE:|Download Results:|gid\s+\|stat\||Status Legend:|\(OK\):download completed\.)")
    re_done = re.compile(r"^\[download\]\s+100%\s+of\s+(\S+)\s+in\s+(\S+)\s+at\s+(\S+)")

    with _h("KeyCancelGuard", KeyCancelGuard)() as guard:
        proc = subprocess.Popen(
            cmd,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            start_new_session=True,
        )
        assert proc.stdout is not None
        fd = proc.stdout.fileno()
        buf = b""
        try:
            while True:
                if guard.poll_cancel():
                    if bar_active:
                        _h("clear_progress_line", clear_progress_line)()
                    _h("cprint", cprint)("[已急停] 收到急停指令，正在立即终止下载进程组...", C.YELLOW)
                    _h("kill_process_group", kill_process_group)(proc)
                    return -99

                ready, _, _ = select.select([fd], [], [], 0.1)
                if ready:
                    chunk = os.read(fd, 8192)
                    if not chunk:
                        break
                    buf += chunk
                    parts = re.split(rb"\r\n|\r|\n", buf)
                    if buf.endswith((b"\n", b"\r")):
                        lines_raw, buf = parts, b""
                    else:
                        lines_raw, buf = parts[:-1], parts[-1]
                    for raw_l in lines_raw:
                        line = raw_l.decode("utf-8", errors="replace").strip()
                        if not line:
                            continue
                        if line.startswith("@@PROG@@|"):
                            p = line.split("|")
                            if len(p) >= 5:
                                pct = float(re.sub(r"[^0-9.]", "", p[1]) or 0.0)
                                sz, spd, eta = p[2].strip(), p[3].strip(), p[4].strip()
                                vc = p[5].strip().lower() if len(p) >= 6 else ""
                                ac = p[6].strip().lower() if len(p) >= 7 else ""
                                if vc and vc not in ("none", "na") and ac in ("", "none", "na"):
                                    stream_tag = "·视频"
                                elif ac and ac not in ("none", "na") and vc in ("", "none", "na"):
                                    stream_tag = "·音轨"
                                is_aria2 = False
                                now = time.monotonic()
                                if spd and not re.search(r"unknown|na", spd, re.I):
                                    last_speed, last_spd_ts = spd, now
                                elif last_spd_ts and (now - last_spd_ts) > 3.0:
                                    last_speed = "缓冲中..."
                                if eta and not re.search(r"unknown|na", eta, re.I):
                                    last_eta = eta
                                if sz and not re.search(r"unknown|na", sz, re.I):
                                    last_size = sz
                                detail = f"{last_size or '计算中'} | {last_speed or '连接中...'} | {'完成' if pct >= 100 else '剩余 ' + (last_eta or '--:--')} | Esc急停"
                                _h("render_progress_bar", render_progress_bar)(f"{bar_label}{stream_tag}", pct, detail)
                                bar_active = True
                            continue
                        m_a = re_aria.match(line)
                        if m_a:
                            is_aria2 = True
                            tot_s, pct_s, cn_s, dl_s, eta_s = m_a.group(2), m_a.group(3), m_a.group(4), m_a.group(5), m_a.group(6)
                            pct = float(pct_s) if pct_s else 0.0
                            now = time.monotonic()
                            if dl_s and dl_s != "0B":
                                last_speed, last_spd_ts = f"{dl_s}/s", now
                            elif last_spd_ts and (now - last_spd_ts) > 3.0:
                                last_speed = "缓冲中..."
                            if eta_s:
                                last_eta = eta_s
                            elif pct >= 95:
                                last_eta = ""
                            if tot_s and tot_s != "0B":
                                last_size = tot_s
                            cn_tag = f" ({cn_s}连)" if cn_s and int(cn_s) > 1 else ""
                            eta_disp = "完成" if pct >= 100 else (f"剩余 {last_eta}" if last_eta else ("即将完成" if pct >= 95 else "剩余 --:--"))
                            detail = f"{last_size or '计算中'} | {(last_speed + cn_tag) if last_speed else '连接中...'} | {eta_disp} | Esc急停"
                            _h("render_progress_bar", render_progress_bar)(f"{bar_label}{stream_tag}", pct, detail)
                            bar_active = True
                            continue
                        if re_aria_noise.match(line):
                            continue
                        m_d = re_done.match(line)
                        if m_d:
                            _h("render_progress_bar", render_progress_bar)(f"{bar_label}{stream_tag}", 100.0, f"{m_d.group(1)} | 均速 {m_d.group(3)} | 用时 {m_d.group(2)}", completed=True)
                            bar_active = is_aria2 = False
                            last_size = last_speed = last_eta = ""
                            last_spd_ts = 0.0
                            continue
                        if bar_active:
                            if is_aria2 and re.match(r"^\[(Merger|ExtractAudio|Fixup|EmbedThumbnail|Metadata|download)\]", line):
                                _h("render_progress_bar", render_progress_bar)(f"{bar_label}{stream_tag}", 100.0, f"{last_size + ' | ' if last_size else ''}下载完成", completed=True)
                            elif sys.stdout.isatty():
                                sys.stdout.write("\n")
                            bar_active = is_aria2 = False
                            last_size = last_speed = last_eta = ""
                            last_spd_ts = 0.0
                        if line.startswith("[download] Destination:"):
                            dest_l = line.lower()
                            stream_tag = "·音轨" if re.search(r"\.(m4a|opus|mp3|flac|aac|wav|ogg)$", dest_l) else "·视频"
                            _h("cprint", cprint)(line, C.CYAN)
                        elif line.startswith("ERROR:"):
                            _h("cprint", cprint)(line, C.RED)
                        elif line.startswith("WARNING:"):
                            _h("cprint", cprint)(line, C.YELLOW)
                        elif re.match(r"^\[(Merger|ExtractAudio|EmbedThumbnail|Metadata)\]", line):
                            _h("cprint", cprint)(line, C.CYAN)
                        else:
                            _h("cprint", cprint)(line, C.GRAY)
                elif proc.poll() is not None:
                    break
            rc = proc.wait()
            if bar_active:
                if rc == 0 and is_aria2:
                    _h("render_progress_bar", render_progress_bar)(f"{bar_label}{stream_tag}", 100.0, f"{last_size + ' | ' if last_size else ''}下载完成", completed=True)
                elif sys.stdout.isatty():
                    sys.stdout.write("\n")
            return rc
        finally:
            proc.stdout.close()
            if proc.poll() is None:
                _h("kill_process_group", kill_process_group)(proc)


def clear_partial_files(dirs: List[Path], since_ts: float) -> None:
    # Only the user can distinguish another concurrent download's fragments.
    if not sys.stdin.isatty():
        return
    cutoff = since_ts
    found: List[Path] = []
    seen_dirs = set()
    pat = re.compile(r"(\.part(-Frag\d+)?|\.aria2|\.ytdl|\.temp\.[a-z0-9]+|\.f\d+\.(mp4|m4a|webm|mkv|mp3|opus|ts))$", re.I)
    for d in dirs:
        if not d.exists() or str(d) in seen_dirs:
            continue
        seen_dirs.add(str(d))
        for p in d.glob("*"):
            if pat.search(p.name) and not p.is_symlink() and p.is_file() and p.stat().st_mtime >= cutoff:
                found.append(p)
    if not found:
        return
    tot = sum(p.stat().st_size for p in found)
    _h("cprint", cprint)(f"\n检测到 {len(found)} 个未完成的半成品残留（共 {format_size(tot)}）：", C.YELLOW)
    for p in found:
        _h("cprint", cprint)(f"  - {p} ({format_size(p.stat().st_size)})", C.GRAY)
    if _h("read_yes_no", read_yes_no)("确认这些文件都属于本任务并删除？（默认保留断点续传）", False):
        for p in found:
            p.unlink(missing_ok=True)
        _h("cprint", cprint)(f"[已清理] 已删除 {len(found)} 个未完成半成品文件。", C.GREEN)
    else:
        _h("cprint", cprint)("[已保留] 已保留断点文件，下次粘贴相同链接将自动续传。", C.CYAN)


def fetch_ytdlp_json(ctx: Dict[str, Any], extra_args: List[str], url: str) -> Optional[Dict[str, Any]]:
    yt = _h("find_ytdlp", find_ytdlp)()
    if not yt:
        return None
    cmd = [yt] + ctx["args"] + extra_args + ["-J", url]
    with _h("KeyCancelGuard", KeyCancelGuard)() as guard:
        # communicate drains both pipes. Poll cancellation even when stderr fills up.
        with subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, start_new_session=True) as proc:
            while True:
                if guard.poll_cancel():
                    _h("kill_process_group", kill_process_group)(proc)
                    _h("cprint", cprint)("\n[已急停] 已取消链接解析。", C.YELLOW)
                    return None
                try:
                    out, _ = proc.communicate(timeout=0.1)
                    break
                except subprocess.TimeoutExpired:
                    continue
            if proc.returncode:
                _h("cprint", cprint)(f"[失败] yt-dlp 解析退出码 {proc.returncode}", C.RED)
                return None
            try:
                info = json.loads(out)
                return info if isinstance(info, dict) else None
            except (ValueError, UnicodeError):
                return None
